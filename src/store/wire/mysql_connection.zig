const Waker = @import("os").Waker;
const std = @import("std");
pub const metrics_enabled = !@import("builtin").is_test and @import("build_options").store_metrics_prefix.len != 0;
const is_test = @import("builtin").is_test;
const metered = metrics_enabled or is_test;
const socket_os = @import("os").socket;
pub const mysql = @import("mysql.zig");
pub const tls = @import("tls.zig");

// InnoDB: innodb_lock_wait_timeout defaults to 50 s.
const innodb_lock_wait_ms: u32 = 50_000;
const lock_wait_margin_ms: u32 = 10_000;
pub const round_deadline_ms: u32 = innodb_lock_wait_ms + lock_wait_margin_ms;

pub const batch_bytes = 4 * 1024 * 1024;
const max_answer_bytes = 32 * 1024 * 1024;

const prefix_len = 5;

pub const Trust = union(enum) { system, ca_file: []const u8, encrypted_only };

pub const Address = union(enum) {
    unix_socket: []const u8,
    tcp_tls: struct { host: []const u8, port: u16, trust: Trust },
    tcp: struct { host: []const u8, port: u16 },
};

pub const Options = struct {
    address: Address,
    user: []const u8,
    password: []const u8,
    password_to_wipe: ?[]u8 = null,
    database: []const u8,
    deadline_ms: u32 = round_deadline_ms,
    meter: if (metered) ?Meter else void = if (metered) null else {},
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
    ConnectionLimit,
    ConnectFailed,
    HostNotFound,
    InvalidHost,
    SystemResources,
};

const Answer = enum { deliver, settings_done, head_done, head_failed, lost };
const Due = enum { none, settings, head };

fn readAnswer(event: mysql.Event, due: Due) Answer {
    return switch (due) {
        .none => .deliver,
        .settings => if (event == .ok) .settings_done else .lost,
        .head => switch (event) {
            .ok => .head_done,
            .err => .head_failed,
            else => .lost,
        },
    };
}

test "an answer swallows the settings' and head's OKs, delivers a head error as the message's, and loses it on anything else first" {
    const status: mysql.Status = .{ .in_transaction = false, .autocommit = true, ._unused = false, .more_results = false, ._index_and_cursor = 0, .no_backslash_escapes = false, ._rest = 0 };
    const ok: mysql.Event = .{ .ok = .{ .affected_rows = 0, .status = status } };
    const err: mysql.Event = .{ .err = .{ .code = 1213, .sql_state = "40001".*, .message = "" } };
    const Case = struct { event: mysql.Event, due: Due, answer: Answer };
    const cases = [_]Case{
        .{ .event = ok, .due = .settings, .answer = .settings_done },
        .{ .event = ok, .due = .none, .answer = .deliver },
        .{ .event = .{ .rows_end = status }, .due = .none, .answer = .deliver },
        .{ .event = .{ .rows_end = status }, .due = .settings, .answer = .lost },
        .{ .event = err, .due = .none, .answer = .deliver },
        .{ .event = err, .due = .settings, .answer = .lost },
        .{ .event = .row, .due = .none, .answer = .deliver },
        .{ .event = .row, .due = .settings, .answer = .lost },
        .{ .event = ok, .due = .head, .answer = .head_done },
        .{ .event = err, .due = .head, .answer = .head_failed },
        .{ .event = .row, .due = .head, .answer = .lost },
        .{ .event = .{ .rows_end = status }, .due = .head, .answer = .lost },
    };
    for (cases) |case| try std.testing.expectEqual(case.answer, readAnswer(case.event, case.due));
}

pub const Meter = struct {
    round_trips: *u64,
    sql_bytes: *u64,
    query_ns: *u64,
    wait_ns: ?*u64 = null,
    io: std.Io,
    started: ?std.Io.Timestamp = null,

    pub fn begin(self: *Meter, bytes: usize) void {
        self.round_trips.* += 1;
        self.sql_bytes.* += bytes;
        self.started = std.Io.Clock.awake.now(self.io);
    }

    pub fn finish(self: *Meter) void {
        const start = self.started orelse return;
        self.query_ns.* += @intCast(start.durationTo(std.Io.Clock.awake.now(self.io)).toNanoseconds());
        self.started = null;
    }
};

pub const Connection = struct {
    fd: std.c.fd_t,
    deadline_ms: u32,
    client: mysql.Client,
    lost: bool,
    login_phase: LoginPhase,
    next_address: ?*std.c.addrinfo,
    testing_hold_connect: if (is_test) ?*const bool else void,
    write_error: ?Error,
    queries: u64,
    meter: if (metered) ?Meter else void,
    inbox: [mysql.receive_buffer_min]u8,
    overflow: ?[]u8,
    probe: ?struct { client: mysql.Client, consumed: usize, deadline_ns: ?u64 },
    in_start: usize,
    in_end: usize,
    send_buffer: [prefix_len + batch_bytes]u8,
    writer: std.Io.Writer,
    large_batch: ?[]u8,
    commit_mark: usize = 0,
    tail_mark: usize = 0,
    sent_mark: usize = 0,
    stream_left: ?usize,
    batch_limit: usize,
    settings: []const u8,
    settings_applied: bool,
    head: usize,
    settings_due: bool,
    quiet: u16,
    quiet_due: u16,
    assign_end: usize,
    assign_start: usize,
    assign_last: usize,
    assigned: u16,
    context: ?tls.Context,
    session: ?tls.Session,
    cipher_in: [tls.max_record_bytes]u8,
    cipher_len: usize,
    cipher_out: [tls.max_record_bytes]u8,
    plaintext: []const u8,
    ciphertext: []const u8,

    const LoginPhase = enum {
        idle,
        connecting,
        greeting,
        handshake,
        auth,

        const Event = enum { begin, connected, upgrade, secured, response, finish, cancel };

        fn on(phase: *LoginPhase, event: Event) void {
            phase.* = switch (event) {
                .begin => if (phase.* == .idle) .connecting else unreachable,
                .connected => if (phase.* == .connecting) .greeting else unreachable,
                .upgrade => if (phase.* == .greeting) .handshake else unreachable,
                .secured => if (phase.* == .handshake) .auth else unreachable,
                .response => if (phase.* == .greeting or phase.* == .auth) .auth else unreachable,
                .finish => if (phase.* == .auth) .idle else unreachable,
                .cancel => .idle,
            };
        }
    };

    fn tlsActive(self: *const Connection) bool {
        return self.session != null and (self.login_phase == .auth or self.login_phase == .idle);
    }

    pub const Progress = enum {
        done,
        readable,
        writable,

        pub fn events(self: Progress) i16 {
            return switch (self) {
                .done => unreachable,
                .readable => std.c.POLL.IN,
                .writable => std.c.POLL.OUT,
            };
        }
    };

    pub fn open(self: *Connection, options: Options, refusal: *std.Io.Writer) OpenError!void {
        defer if (options.password_to_wipe) |bytes| std.crypto.secureZero(u8, bytes);
        try self.prepare(options);
        errdefer self.forgetContext();
        try self.reopen(options, refusal);
    }

    pub fn prepare(self: *Connection, options: Options) OpenError!void {
        self.fd = -1;
        self.lost = true;
        self.login_phase = .idle;
        self.session = null;
        self.overflow = null;
        self.large_batch = null;
        if (metered) self.meter = options.meter;
        self.context = null;
        if (options.address == .tcp_tls) self.context = switch (options.address.tcp_tls.trust) {
            .system => try .init(.system),
            .ca_file => |path| try .init(.{ .ca_file = path }),
            .encrypted_only => try .initMysqlEncryptedOnly(),
        };
    }

    pub const Login = struct {
        address: Address,
        deadline_ms: u32,
        client: mysql.Client,
        addresses: ?*std.c.addrinfo,
        testing_hold_connect: if (is_test) ?*const bool else void = if (is_test) null else {},

        pub fn resolve(options: Options) OpenError!Login {
            const client = try mysql.Client.init(.{
                .user = options.user,
                .password = options.password,
                .database = options.database,
                .transport = switch (options.address) {
                    .unix_socket => .unix_socket,
                    .tcp_tls => .tcp_tls,
                    .tcp => .tcp,
                },
            });
            const addresses = switch (options.address) {
                .unix_socket => null,
                .tcp => |tcp| try resolveTcp(tcp.host, tcp.port),
                .tcp_tls => |tcp| try resolveTcp(tcp.host, tcp.port),
            };
            return .{ .client = client, .deadline_ms = options.deadline_ms, .address = options.address, .addresses = addresses };
        }

        pub fn deinit(self: Login) void {
            if (self.addresses) |list| std.c.freeaddrinfo(list);
        }

        fn resolveTcp(host: []const u8, port: u16) OpenError!*std.c.addrinfo {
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
            return found orelse error.ConnectFailed;
        }
    };

    pub fn reopen(self: *Connection, options: Options, refusal: *std.Io.Writer) OpenError!void {
        try self.checkContext(options.address);
        const target = Login.resolve(options) catch |err| {
            std.crypto.secureZero(u8, self.send_buffer[0..mysql.send_buffer_min]);
            return err;
        };
        defer target.deinit();
        try self.driveLogin(&target, refusal);
    }

    pub fn openRetained(self: *Connection, options: Options, owned: Options, refusal: *std.Io.Writer) OpenError!Login {
        defer if (options.password_to_wipe) |bytes| std.crypto.secureZero(u8, bytes);
        try self.prepare(options);
        errdefer self.forgetContext();
        const target = try Login.resolve(owned);
        errdefer target.deinit();
        try self.driveLogin(&target, refusal);
        return target;
    }

    fn driveLogin(self: *Connection, target: *const Login, refusal: *std.Io.Writer) OpenError!void {
        try self.startLogin(target);
        while (true) switch (try self.stepLogin(refusal)) {
            .done => return,
            else => |interest| self.wait(interest.events()) catch |err| try self.loginWaitFailed(err),
        };
    }

    pub fn loginWaitFailed(self: *Connection, failure: Error) OpenError!void {
        errdefer self.disconnect();
        if (self.login_phase != .connecting) return failure;
        if (self.client.options.transport == .unix_socket) {
            return if (failure == error.DeadlineExceeded) failure else error.ConnectFailed;
        }
        try self.nextTcp();
    }

    fn checkContext(self: *const Connection, address: Address) error{TlsRefused}!void {
        if ((address == .tcp_tls) != (self.context != null)) return error.TlsRefused;
        if (self.context) |*context| {
            const verify = address.tcp_tls.trust != .encrypted_only;
            if (verify != context.verifiesPeer()) return error.TlsRefused;
        }
    }

    pub fn startLogin(self: *Connection, target: *const Login) OpenError!void {
        try self.checkContext(target.address);
        self.login_phase.on(.begin);
        self.next_address = target.addresses;
        if (is_test) self.testing_hold_connect = target.testing_hold_connect;
        self.fd = -1;
        self.deadline_ms = target.deadline_ms;
        self.lost = false;
        self.write_error = null;
        self.queries = 0;
        self.overflow = null;
        self.large_batch = null;
        self.probe = null;
        self.in_start = 0;
        self.in_end = 0;
        self.writer = .{ .vtable = &.{ .drain = drain }, .buffer = &self.send_buffer };
        self.stream_left = null;
        self.batch_limit = batch_bytes;
        self.settings = "";
        self.settings_due = false;
        self.settings_applied = false;
        self.head = prefix_len;
        self.quiet = 0;
        self.quiet_due = 0;
        self.assign_start = 0;
        self.assign_end = 0;
        self.assign_last = 0;
        self.assigned = 0;
        self.session = null;
        self.cipher_len = 0;
        self.plaintext = &.{};
        self.ciphertext = &.{};
        errdefer self.disconnect();
        self.client = target.client;
        switch (target.address) {
            .unix_socket => |path| try self.connectUnix(path),
            .tcp => try self.nextTcp(),
            .tcp_tls => |tcp| {
                const kind: tls.HostKind = if (std.Io.net.IpAddress.parseLiteral(tcp.host)) |_| .ip_literal else |_| .dns_name;
                self.session = try .init(&self.context.?, tcp.host, kind);
                try self.nextTcp();
            },
        }
    }

    fn endLogin(self: *Connection, event: LoginPhase.Event) void {
        self.login_phase.on(event);
        std.crypto.secureZero(u8, self.send_buffer[0..mysql.send_buffer_min]);
        self.next_address = null;
    }

    pub fn stepLogin(self: *Connection, refusal: *std.Io.Writer) OpenError!Progress {
        errdefer self.disconnect();
        while (true) {
            switch (self.login_phase) {
                .idle => unreachable,
                .connecting => {
                    if (try self.checkConnect() == .writable) return .writable;
                    continue;
                },
                .greeting, .auth, .handshake => {},
            }
            const sent = try self.stepSend();
            if (sent != .done) return sent;
            if (self.login_phase == .handshake) {
                var wire = self.tlsWire();
                const progress = self.session.?.handshake(&wire);
                self.settle(&wire);
                switch (progress) {
                    .done => self.login_phase.on(.secured),
                    .want_read => if (self.ciphertext.len == 0 and !try self.receiveCipher()) return .readable,
                    .want_write => {},
                    .untrusted_peer => return error.UntrustedPeer,
                    .failed => return error.TlsFailed,
                }
                continue;
            }
            const step = try self.readPacket();
            if (step.event) |event| switch (event) {
                .send => |n| {
                    self.plaintext = self.send_buffer[0..n];
                    self.login_phase.on(.response);
                },
                .start_tls => |n| {
                    if (self.in_start != self.in_end) return error.ProtocolViolation;
                    self.plaintext = self.send_buffer[0..n];
                    self.login_phase.on(.upgrade);
                },
                .ready => {
                    self.endLogin(.finish);
                    return .done;
                },
                .err => |failure| {
                    refusal.print("{f}", .{event}) catch {};
                    return loginError(failure.code, self.login_phase == .auth);
                },
                else => unreachable,
            } else if (step.consumed == 0) {
                const filled = try self.fill();
                if (filled != .done) return filled;
            }
        }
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

    pub fn inRow(self: *const Connection) bool {
        return !self.lost and self.client.state == .row;
    }

    pub fn isReady(self: *const Connection) bool {
        return !self.lost and self.client.isReady();
    }

    fn readPacket(self: *Connection) Error!mysql.Step {
        const step = try self.client.read(self.receiveBuffer()[self.in_start..self.in_end], self.send_buffer[0..mysql.send_buffer_min]);
        self.in_start += step.consumed;
        return step;
    }

    pub fn next(self: *Connection) Error!mysql.Event {
        if (self.lost) return error.ConnectionLost;
        errdefer self.lost = true;
        while (true) {
            self.probe = null;
            if (self.ciphertext.len != 0) try self.finishSend();
            const step = try self.readPacket();
            if (step.event) |event| switch (event) {
                .send, .start_tls => unreachable,
                else => {
                    if (metered) {
                        if (self.client.isReady()) if (self.meter) |*meter| meter.finish();
                    }
                    const due: Due = if (self.settings_due) .settings else if (self.quiet_due != 0) .head else .none;
                    switch (readAnswer(event, due)) {
                        .deliver => return event,
                        .settings_done => {
                            self.settings_due = false;
                            self.settings_applied = true;
                        },
                        .head_done => self.quiet_due -= 1,
                        .head_failed => {
                            self.quiet_due = 0;
                            return event;
                        },
                        .lost => return error.ConnectionLost,
                    }
                },
            } else if (step.consumed == 0) {
                const filled = try self.fill();
                if (filled != .done) try self.wait(filled.events());
            }
        }
    }

    pub fn arrived(self: *Connection) Error!bool {
        return self.arrivedAt(Waker.nowNs());
    }

    fn arrivedAt(self: *Connection, now_ns: u64) Error!bool {
        if (self.lost) return error.ConnectionLost;
        errdefer self.lost = true;
        if (self.probe == null) self.probe = .{ .client = self.client, .consumed = 0, .deadline_ns = now_ns + @as(u64, self.deadline_ms) * std.time.ns_per_ms };
        const probe = &self.probe.?;
        while (try self.flushPending(&self.ciphertext) == .done) {
            var rest: []const u8 = self.receiveBuffer()[self.in_start + probe.consumed .. self.in_end];
            if (try probe.client.scanAnswer(&rest)) return true;
            probe.consumed = self.in_end - self.in_start - rest.len;
            if (try self.fill() != .done) break;
        }
        if (probe.deadline_ns) |deadline| if (now_ns >= deadline) return error.DeadlineExceeded;
        return false;
    }

    pub fn awaitReadable(self: *Connection) Error!void {
        if (self.lost) return error.ConnectionLost;
        errdefer self.lost = true;
        try self.wait(self.receiveInterest().events());
        if (self.probe) |*probe| probe.deadline_ns = null;
    }

    pub const max_awaited = Waker.max_sockets;

    pub fn awaitAnyReadable(connections: []const *Connection, dispatch: ?Waker.Wait) Error!void {
        std.debug.assert(connections.len <= max_awaited);
        var interest: Waker.Wait = dispatch orelse .{};
        for (connections) |connection| {
            std.debug.assert(!connection.lost);
            const probe = &connection.probe.?;
            if (dispatch == null) probe.deadline_ns = null;
            interest.add(connection.fd, connection.receiveInterest().events(), probe.deadline_ns orelse Waker.afterMs(connection.deadline_ms));
        }
        errdefer for (connections) |connection| {
            connection.lost = true;
        };
        const ready = try pollAnswers(&interest, connections);
        if (dispatch == null and !ready) return error.DeadlineExceeded;
    }

    fn pollAnswers(interest: *Waker.Wait, connections: []const *Connection) Error!bool {
        if (comptime metered) {
            for (connections) |connection| {
                if (connection.meter) |*meter| {
                    if (meter.wait_ns) |wait_ns| {
                        const started = std.Io.Clock.awake.now(meter.io);
                        defer wait_ns.* += @intCast(started.durationTo(std.Io.Clock.awake.now(meter.io)).toNanoseconds());
                        return interest.poll();
                    }
                }
            }
        }
        return interest.poll();
    }

    pub fn batchRoom(self: *const Connection) usize {
        return (prefix_len + self.batch_limit) -| @max(self.writer.end, self.headLen());
    }

    pub fn useSettings(self: *Connection, settings: []const u8) void {
        std.debug.assert(self.writer.end == 0 and settings.len < self.batch_limit);
        self.settings = settings;
        self.settings_applied = false;
    }

    fn messageSettings(self: *const Connection) []const u8 {
        return if (self.settings_applied) "" else self.settings;
    }

    fn headLen(self: *const Connection) usize {
        return if (self.writer.end == 0) prefix_len + self.messageSettings().len else self.head;
    }

    fn startMessage(self: *Connection) void {
        const settings = self.messageSettings();
        @memcpy(self.send_buffer[prefix_len..][0..settings.len], settings);
        self.head = prefix_len + settings.len;
        self.writer.end = self.head;
        self.quiet = 0;
        self.assign_end = 0;
        self.assigned = 0;
    }

    pub fn quietStatement(self: *Connection, len: usize) []u8 {
        if (self.writer.end == 0) self.startMessage();
        const gap = self.openGap(self.head, len);
        self.quiet += 1;
        return gap;
    }

    pub fn assignment(self: *Connection, len: usize) struct { number: u16, into: []u8 } {
        if (self.writer.end == 0) self.startMessage();
        const number = self.assigned + 1;
        if (self.assign_end == 0) {
            const gap = self.quietStatement("SET ".len + len + 1);
            @memcpy(gap[0..4], "SET ");
            gap[gap.len - 1] = ';';
            self.assign_start = self.head - gap.len;
            self.assign_end = self.head - 1;
            self.assigned = number;
            return .{ .number = number, .into = gap[4 .. gap.len - 1] };
        }
        const gap = self.openGap(self.assign_end, len + 1);
        gap[0] = ',';
        self.assign_end += gap.len;
        self.assigned = number;
        return .{ .number = number, .into = gap[1..] };
    }

    pub fn assignmentLength(self: *const Connection, len: usize) usize {
        return if (self.writer.end == 0 or self.assign_end == 0) "SET ".len + len + 1 else len + 1;
    }

    pub fn nextAssignment(self: *const Connection) u16 {
        return if (self.writer.end == 0) 1 else self.assigned + 1;
    }

    fn openGap(self: *Connection, at: usize, len: usize) []u8 {
        std.debug.assert(self.stream_left == null and at >= prefix_len and at <= self.writer.end and len <= self.batchRoom());
        const end = self.writer.end;
        std.mem.copyBackwards(u8, self.send_buffer[at + len .. end + len], self.send_buffer[at..end]);
        self.writer.end = end + len;
        if (self.head >= at) self.head += len;
        inline for (.{ &self.commit_mark, &self.tail_mark }) |mark| {
            if (mark.* >= at and mark.* <= end) mark.* += len;
        }
        return self.send_buffer[at..][0..len];
    }

    pub fn sentAssignments(self: *const Connection) []const u8 {
        return if (self.assign_last == 0) "" else self.send_buffer[self.assign_start .. self.assign_last + 1];
    }

    pub fn limitBatch(self: *Connection, max_allowed_packet: u64) void {
        std.debug.assert(self.writer.end == 0);
        self.batch_limit = @intCast(@min(batch_bytes, max_allowed_packet -| 1024));
    }

    pub fn batchLen(self: *const Connection) usize {
        return self.writer.end -| self.headLen();
    }

    pub fn discardBatch(self: *Connection) void {
        self.releaseBatch();
        self.writer.end = 0;
    }

    pub fn writeCommit(self: *Connection) std.Io.Writer.Error!void {
        try self.batch().writeAll("COMMIT;");
        self.commit_mark = self.writer.end;
    }

    pub fn markSentAtCommit(self: *Connection) void {
        self.sent_mark = self.commit_mark;
    }

    pub fn dropCommitTail(self: *Connection) void {
        self.writer.end = self.commit_mark;
    }

    pub fn markTail(self: *Connection) void {
        self.tail_mark = self.writer.end;
    }

    pub fn dropTail(self: *Connection) void {
        std.debug.assert(self.tail_mark <= self.writer.end);
        self.writer.end = self.tail_mark;
    }

    pub fn copyCommitTail(self: *const Connection, allocator: std.mem.Allocator) ?[]u8 {
        return allocator.dupe(u8, self.send_buffer[self.commit_mark..self.sent_mark]) catch null;
    }

    pub fn batch(self: *Connection) *std.Io.Writer {
        std.debug.assert(self.isReady() and self.stream_left == null);
        if (self.writer.end == 0) self.startMessage();
        return &self.writer;
    }

    fn recordQuery(self: *Connection, sql_bytes: usize) void {
        if (self.in_start == self.in_end) {
            self.releaseOverflow();
            self.in_start = 0;
            self.in_end = 0;
        }
        self.queries += 1;
        if (metered) {
            if (self.meter) |*meter| meter.begin(sql_bytes);
        }
    }

    pub fn reserveBatch(self: *Connection, additional: usize) !void {
        const end = self.batch().end;
        const needed = end + additional;
        if (needed <= self.writer.buffer.len) return;
        var check = self.client;
        _ = try check.query(needed - prefix_len);
        const bytes = try std.heap.page_allocator.alloc(u8, needed);
        @memcpy(bytes[0..end], self.writer.buffer[0..end]);
        self.releaseBatch();
        self.large_batch = bytes;
        self.writer.buffer = bytes;
    }

    fn releaseBatch(self: *Connection) void {
        const bytes = self.large_batch orelse return;
        std.heap.page_allocator.free(bytes);
        self.large_batch = null;
        self.writer.buffer = &self.send_buffer;
    }

    pub fn sendBatch(self: *Connection) Error!void {
        try self.startBatch();
        try self.finishSend();
    }

    pub fn startBatch(self: *Connection) Error!void {
        self.sent_mark = self.writer.end;
        if (self.lost) return error.ConnectionLost;
        std.debug.assert(self.isReady() and self.stream_left == null and self.batchLen() > 0);
        const end = self.writer.end;
        self.writer.end = 0;
        self.writer.buffer[0..prefix_len].* = self.client.query(end - prefix_len) catch unreachable;
        self.recordQuery(end - prefix_len);
        self.settings_due = self.messageSettings().len != 0;
        self.quiet_due = self.quiet;
        self.assign_last = self.assign_end;
        self.plaintext = self.writer.buffer[0..end];
    }

    pub fn beginQuery(self: *Connection, text_len: usize) (Error || mysql.QueryError)!*std.Io.Writer {
        if (self.lost) return error.ConnectionLost;
        std.debug.assert(self.isReady() and self.writer.end == 0);
        const len = self.messageSettings().len + text_len;
        self.send_buffer[0..prefix_len].* = try self.client.query(len);
        self.recordQuery(len);
        self.startMessage();
        self.settings_due = self.head != prefix_len;
        self.quiet_due = 0;
        self.stream_left = prefix_len + len;
        return &self.writer;
    }

    pub fn endQuery(self: *Connection) Error!void {
        if (self.write_error) |err| return err;
        if (self.lost) return error.ConnectionLost;
        if (self.writer.end != 0) self.startChunk();
        try self.finishSend();
        std.debug.assert(self.stream_left == null);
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
        self.startChunk();
        try self.finishSend();
    }

    pub fn startChunk(self: *Connection) void {
        std.debug.assert(self.plaintext.len == 0 and self.ciphertext.len == 0);
        std.debug.assert(self.writer.end <= self.stream_left.?);
        self.plaintext = self.send_buffer[0..self.writer.end];
        self.stream_left.? -= self.writer.end;
        if (self.stream_left.? == 0) self.stream_left = null;
        self.writer.end = 0;
    }

    pub fn disconnect(self: *Connection) void {
        if (self.login_phase != .idle) self.endLogin(.cancel);
        self.releaseOverflow();
        self.releaseBatch();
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

    fn nextTcp(self: *Connection) OpenError!void {
        if (self.fd >= 0) _ = std.c.close(self.fd);
        self.fd = -1;
        while (self.next_address) |info| {
            self.next_address = info.next;
            const address = info.addr orelse continue;
            self.connectTo(@intCast(info.family), address, info.addrlen) catch |err| switch (err) {
                error.ConnectFailed => continue,
                else => return err,
            };
            return;
        }
        return error.ConnectFailed;
    }

    fn connectHeld(self: *const Connection) bool {
        return is_test and if (self.testing_hold_connect) |hold| hold.* else false;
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
        while (true) switch (if (self.connectHeld()) .INPROGRESS else std.posix.errno(std.c.connect(fd, address, len))) {
            .SUCCESS => {
                self.login_phase.on(.connected);
                return;
            },
            .INTR => continue,
            .INPROGRESS, .AGAIN => return,
            .NOBUFS, .NOMEM, .MFILE, .NFILE => return error.SystemResources,
            else => return error.ConnectFailed,
        };
    }

    fn checkConnect(self: *Connection) OpenError!Progress {
        var fd = std.c.pollfd{ .fd = self.fd, .events = std.c.POLL.OUT, .revents = 0 };
        const ready = if (self.connectHeld()) 0 else std.c.poll(@ptrCast(&fd), 1, 0);
        if (ready == 0 or std.posix.errno(ready) == .INTR) return .writable;
        var result: c_int = 0;
        var result_len: std.c.socklen_t = @sizeOf(c_int);
        if (ready < 0 or std.c.getsockopt(self.fd, std.c.SOL.SOCKET, std.c.SO.ERROR, @ptrCast(&result), &result_len) != 0 or result != 0) {
            try self.nextTcp();
        } else self.login_phase.on(.connected);
        return .done;
    }

    fn wait(self: *Connection, events: i16) Error!void {
        if (comptime metered) {
            if (self.meter) |*meter| {
                if (meter.wait_ns) |wait_ns| {
                    const started = std.Io.Clock.awake.now(meter.io);
                    defer wait_ns.* += @intCast(started.durationTo(std.Io.Clock.awake.now(meter.io)).toNanoseconds());
                    return self.pollReady(events);
                }
            }
        }
        return self.pollReady(events);
    }

    fn pollReady(self: *Connection, events: i16) Error!void {
        var interest: Waker.Wait = .{};
        interest.add(self.fd, events, Waker.afterMs(self.deadline_ms));
        if (!try interest.poll()) return error.DeadlineExceeded;
    }

    fn flushPending(self: *Connection, pending: *[]const u8) Error!Progress {
        while (pending.len != 0) {
            const count = std.c.send(self.fd, pending.ptr, pending.len, socket_os.send_flags);
            switch (std.posix.errno(count)) {
                .SUCCESS => if (count == 0) return error.ConnectionLost else {
                    pending.* = pending.*[@intCast(count)..];
                },
                .INTR => {},
                .AGAIN => return .writable,
                else => return error.ConnectionLost,
            }
        }
        return .done;
    }

    fn receiveRaw(self: *Connection, buffer: []u8) Error!usize {
        std.debug.assert(buffer.len > 0);
        while (true) {
            const count = std.c.recv(self.fd, buffer.ptr, buffer.len, 0);
            switch (std.posix.errno(count)) {
                .SUCCESS => return if (count == 0) error.ConnectionLost else @intCast(count),
                .INTR => {},
                .AGAIN => return 0,
                else => return error.ConnectionLost,
            }
        }
    }

    fn transmit(self: *Connection, plain: []const u8) Error!void {
        self.plaintext = plain;
        try self.finishSend();
    }

    fn finishSend(self: *Connection) Error!void {
        errdefer self.lost = true;
        while (true) switch (try self.stepSend()) {
            .done => return,
            else => |interest| try self.wait(interest.events()),
        };
    }

    pub fn stepSendUntil(self: *Connection, deadline: u64) Error!Progress {
        if (Waker.nowNs() >= deadline) {
            self.disconnect();
            return error.DeadlineExceeded;
        }
        return self.stepSend();
    }

    pub fn stepSend(self: *Connection) Error!Progress {
        const progress = try self.flushSend();
        if (progress == .done) self.releaseBatch();
        return progress;
    }

    fn flushSend(self: *Connection) Error!Progress {
        if (self.lost) return error.ConnectionLost;
        errdefer self.lost = true;
        while (true) {
            if (try self.flushPending(&self.ciphertext) != .done) return .writable;
            if (!self.tlsActive()) return self.flushPending(&self.plaintext);
            if (self.plaintext.len == 0) return .done;
            var wire = self.tlsWire();
            // OpenSSL: a write retried after SSL_ERROR_WANT_WRITE must pass the same bytes.
            const transfer = self.session.?.write(&wire, self.plaintext);
            self.settle(&wire);
            switch (transfer) {
                .bytes => |count| self.plaintext = self.plaintext[count..],
                .want_write => {},
                .want_read => if (self.ciphertext.len == 0 and !try self.receiveCipher()) return .readable,
                .closed => return error.ConnectionLost,
            }
        }
    }

    fn receiveBuffer(self: *Connection) []u8 {
        return self.overflow orelse &self.inbox;
    }

    fn releaseOverflow(self: *Connection) void {
        if (self.overflow) |bytes| std.heap.page_allocator.free(bytes);
        self.overflow = null;
    }

    pub fn receiveInterest(self: *const Connection) Progress {
        return if (self.ciphertext.len != 0) .writable else .readable;
    }

    fn fill(self: *Connection) Error!Progress {
        if (self.in_start > 0) {
            std.mem.copyForwards(u8, self.receiveBuffer(), self.receiveBuffer()[self.in_start..self.in_end]);
            self.in_end -= self.in_start;
            self.in_start = 0;
        }
        if (self.in_end == self.receiveBuffer().len) {
            if (self.in_end == max_answer_bytes) return error.ConnectionLost;
            const larger = std.heap.page_allocator.alloc(u8, self.in_end * 2) catch return error.ConnectionLost;
            @memcpy(larger[0..self.in_end], self.receiveBuffer());
            self.releaseOverflow();
            self.overflow = larger;
        }
        if (!self.tlsActive()) {
            const count = try self.receiveRaw(self.receiveBuffer()[self.in_end..]);
            self.in_end += count;
            return if (count != 0) .done else .readable;
        }
        while (true) {
            if (try self.flushPending(&self.ciphertext) != .done) return .writable;
            var wire = self.tlsWire();
            const transfer = self.session.?.read(&wire, self.receiveBuffer()[self.in_end..]);
            self.settle(&wire);
            switch (transfer) {
                .bytes => |count| {
                    self.in_end += count;
                    return self.flushPending(&self.ciphertext);
                },
                .want_read => if (self.ciphertext.len == 0 and !try self.receiveCipher()) return .readable,
                .want_write => {},
                .closed => return error.ConnectionLost,
            }
        }
    }

    fn receiveCipher(self: *Connection) Error!bool {
        if (self.cipher_len == self.cipher_in.len) return error.ConnectionLost;
        const count = try self.receiveRaw(self.cipher_in[self.cipher_len..]);
        self.cipher_len += count;
        return count != 0;
    }

    fn tlsWire(self: *Connection) tls.Wire {
        return .{ .in = self.cipher_in[0..self.cipher_len], .out = &self.cipher_out };
    }

    fn settle(self: *Connection, wire: *const tls.Wire) void {
        self.ciphertext = wire.out[0..wire.out_used];
        if (wire.in_used == 0) return;
        std.mem.copyForwards(u8, &self.cipher_in, self.cipher_in[wire.in_used..self.cipher_len]);
        self.cipher_len -= wire.in_used;
    }
};

pub fn accessDenied(code: u16) bool {
    return switch (code) {
        1044, 1045, 1130, 1698, 1142, 1143 => true,
        else => false,
    };
}

fn loginError(code: u16, login_sent: bool) error{ LoginRefused, ServerRefused, ConnectionLimit } {
    switch (code) {
        1040, 1203, 1226 => return error.ConnectionLimit,
        else => {},
    }
    if (!login_sent) return error.ServerRefused;
    if (accessDenied(code)) return error.LoginRefused;
    return switch (code) {
        1251, 1524 => error.LoginRefused,
        else => error.ServerRefused,
    };
}

const Peer = struct {
    const ssl = @import("tls_client").c;
    listener: std.c.fd_t,
    steps: []const Step,
    thread: std.Thread = undefined,
    failure: ?[]const u8 = null,
    failed_step: usize = 0,

    const Step = union(enum) {
        send: []const u8,
        expect: []const u8,
        hold: *std.Io.Event,
        upgrade: *ssl.SSL_CTX,
        close,
    };

    // Darwin: a connect beyond a full listen backlog is refused, where Linux queues it.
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
        var secure: ?*ssl.SSL = null;
        defer if (secure) |session| ssl.SSL_free(session);
        for (self.steps, 0..) |step, index| {
            self.failed_step = index;
            switch (step) {
                .upgrade => |context| {
                    const session = ssl.SSL_new(context) orelse return "TLS setup failed";
                    secure = session;
                    if (ssl.SSL_set_fd(session, fd) != 1 or ssl.SSL_accept(session) != 1) return "TLS handshake failed";
                },
                .send => |bytes| {
                    var sent: usize = 0;
                    while (sent < bytes.len) {
                        const count = if (secure) |session|
                            ssl.SSL_write(session, bytes[sent..].ptr, @intCast(bytes.len - sent))
                        else
                            std.c.send(fd, bytes[sent..].ptr, bytes.len - sent, socket_os.send_flags);
                        if (count <= 0) return "send failed";
                        sent += @intCast(count);
                    }
                },
                .expect => |bytes| {
                    var seen: usize = 0;
                    var buffer: [4096]u8 = undefined;
                    while (seen < bytes.len) {
                        const len = @min(buffer.len, bytes.len - seen);
                        const count = if (secure) |session| ssl.SSL_read(session, &buffer, @intCast(len)) else std.c.recv(fd, &buffer, len, 0);
                        if (count <= 0) return "the client stopped before sending what the capture holds";
                        const got = buffer[0..@intCast(count)];
                        if (!std.mem.eql(u8, got, bytes[seen..][0..got.len])) return "the client sent other bytes than the capture";
                        seen += got.len;
                    }
                },
                .hold => |event| event.wait(std.testing.io) catch return "the hold was canceled",
                .close => return null,
            }
        }
        self.failed_step = self.steps.len;
        var extra: [1]u8 = undefined;
        if (secure) |session| {
            if (ssl.SSL_pending(session) != 0) return "unexpected TLS data after QUIT";
        }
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

test "mysql encrypted-only closes without sending login bytes when TLS is unavailable" {
    const greeting = mysql.greetingWithoutTls();
    var port: u16 = 0;
    var peer: Peer = try .tcp(&port, &.{.{ .send = &greeting }});
    try peer.start();
    var transcript: Transcript = .init();
    defer transcript.deinit();
    const result = replay(mysql.cached_tcp, .{ .tcp_tls = .{ .host = "127.0.0.1", .port = port, .trust = .encrypted_only } }, &transcript);
    try peer.join();
    try std.testing.expectError(error.TlsRefused, result);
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
        .{ .code = 1040, .login_sent = false, .expected = error.ConnectionLimit },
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
        .{ .code = 1040, .login_sent = true, .expected = error.ConnectionLimit },
        .{ .code = 1203, .login_sent = true, .expected = error.ConnectionLimit },
        .{ .code = 1226, .login_sent = true, .expected = error.ConnectionLimit },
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
        var rounds: u64 = 0;
        var bytes: u64 = 0;
        var ns: u64 = 0;
        connection.meter = .{ .round_trips = &rounds, .sql_bytes = &bytes, .query_ns = &ns, .io = std.testing.io };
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
        std.testing.expect(connection.meter.?.started == null) catch |err| break :drive err;
        std.testing.expectEqual(2, rounds) catch |err| break :drive err;
        std.testing.expectEqual(long_len + batch_text.len, bytes) catch |err| break :drive err;
        break :drive {};
    };
    try peer.join();
    try driven;
    try std.testing.expectEqualStrings("ok 0\nok 0 more\nok 0 more\nok 0", transcript.text.written());
}

fn statusOk(sequence: u8, status: u8) [11]u8 {
    return .{ 7, 0, 0, sequence, 0, 0, 0, status, 0, 0, 0 };
}

test "only the first message after the settings are set carries them, even after an error" {
    const settings = "SET @s=1;";
    const in_trans = 0x01;
    const more = 0x08;
    const Message = struct { text: []const u8, sent: []const u8, replies: []const u8 };
    const err_packet = [_]u8{ 9, 0, 0, 1, 0xff, 0x48, 0x04, '#', '4', '2', '0', '0', '0' };
    const messages = [_]Message{
        .{ .text = "START TRANSACTION", .sent = settings ++ "START TRANSACTION", .replies = &(statusOk(1, more) ++ statusOk(2, in_trans)) },
        .{ .text = "DO 1", .sent = "DO 1", .replies = &statusOk(1, in_trans) },
        .{ .text = "COMMIT", .sent = "COMMIT", .replies = &statusOk(1, 0) },
        .{ .text = "DO 2", .sent = "DO 2", .replies = &err_packet },
        .{ .text = "DO 3", .sent = "DO 3", .replies = &statusOk(1, 0) },
        .{ .text = "DO 4", .sent = settings ++ "DO 4", .replies = &(statusOk(1, more) ++ statusOk(2, 0)) },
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
        for (messages, 0..) |message, i| {
            if (i == messages.len - 1) connection.useSettings(settings);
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

test "an answer on one of two connections wakes the wait, and the other keeps waiting" {
    const query = mysql.cached_tcp.chunks[3][1];
    const sample = mysql.cached_tcp.chunks[4][1];
    var release: std.Io.Event = .unset;
    const quiet_steps = cached_login ++ [_]Peer.Step{ .{ .expect = query }, .{ .hold = &release }, .close };
    const answering_steps = cached_login ++ [_]Peer.Step{ .{ .expect = query }, .{ .send = sample } };
    var quiet_tmp = std.testing.tmpDir(.{});
    defer quiet_tmp.cleanup();
    var quiet_path_buffer: [128]u8 = undefined;
    const quiet_path = try tmpSocket(&quiet_tmp, &quiet_path_buffer);
    var answering_tmp = std.testing.tmpDir(.{});
    defer answering_tmp.cleanup();
    var answering_path_buffer: [128]u8 = undefined;
    const answering_path = try tmpSocket(&answering_tmp, &answering_path_buffer);
    var quiet_peer: Peer = try .unix(quiet_path, &quiet_steps);
    try quiet_peer.start();
    var answering_peer: Peer = try .unix(answering_path, &answering_steps);
    try answering_peer.start();
    const quiet = try std.testing.allocator.create(Connection);
    defer std.testing.allocator.destroy(quiet);
    const answering = try std.testing.allocator.create(Connection);
    defer std.testing.allocator.destroy(answering);
    const driven: anyerror!void = drive: {
        defer release.set(std.testing.io);
        openCached(quiet, quiet_path, 10_000) catch |err| break :drive err;
        defer quiet.close();
        openCached(answering, answering_path, 10_000) catch |err| break :drive err;
        defer answering.close();
        quiet.query(query[5..]) catch |err| break :drive err;
        answering.query(query[5..]) catch |err| break :drive err;
        var lanes = [_]*Connection{ quiet, answering };
        std.testing.expect(!(quiet.arrived() catch |err| break :drive err)) catch |err| break :drive err;
        while (!(answering.arrived() catch |err| break :drive err)) {
            Connection.awaitAnyReadable(&lanes, null) catch |err| break :drive err;
        }
        std.testing.expect(!(quiet.arrived() catch |err| break :drive err)) catch |err| break :drive err;
        break :drive {};
    };
    try quiet_peer.join();
    try answering_peer.join();
    try driven;
}

test "a lost connection fails only its lane in the wait" {
    const query = mysql.cached_tcp.chunks[3][1];
    var release: std.Io.Event = .unset;
    var close_now: std.Io.Event = .unset;
    const closing_steps = cached_login ++ [_]Peer.Step{ .{ .expect = query }, .{ .hold = &close_now }, .close };
    const holding_steps = cached_login ++ [_]Peer.Step{ .{ .expect = query }, .{ .hold = &release }, .close };
    var closing_tmp = std.testing.tmpDir(.{});
    defer closing_tmp.cleanup();
    var closing_path_buffer: [128]u8 = undefined;
    const closing_path = try tmpSocket(&closing_tmp, &closing_path_buffer);
    var holding_tmp = std.testing.tmpDir(.{});
    defer holding_tmp.cleanup();
    var holding_path_buffer: [128]u8 = undefined;
    const holding_path = try tmpSocket(&holding_tmp, &holding_path_buffer);
    var closing_peer: Peer = try .unix(closing_path, &closing_steps);
    try closing_peer.start();
    var holding_peer: Peer = try .unix(holding_path, &holding_steps);
    try holding_peer.start();
    const closing = try std.testing.allocator.create(Connection);
    defer std.testing.allocator.destroy(closing);
    const holding = try std.testing.allocator.create(Connection);
    defer std.testing.allocator.destroy(holding);
    const driven: anyerror!void = drive: {
        defer release.set(std.testing.io);
        defer close_now.set(std.testing.io);
        openCached(closing, closing_path, 10_000) catch |err| break :drive err;
        defer closing.close();
        openCached(holding, holding_path, 10_000) catch |err| break :drive err;
        defer holding.close();
        closing.query(query[5..]) catch |err| break :drive err;
        holding.query(query[5..]) catch |err| break :drive err;
        var lanes = [_]*Connection{ closing, holding };
        std.testing.expect(!(closing.arrived() catch |err| break :drive err)) catch |err| break :drive err;
        std.testing.expect(!(holding.arrived() catch |err| break :drive err)) catch |err| break :drive err;
        close_now.set(std.testing.io);
        Connection.awaitAnyReadable(&lanes, null) catch |err| break :drive err;
        std.testing.expectError(error.ConnectionLost, closing.arrived()) catch |err| break :drive err;
        std.testing.expect(!(holding.arrived() catch |err| break :drive err)) catch |err| break :drive err;
        std.testing.expect(!holding.lost) catch |err| break :drive err;
        break :drive {};
    };
    try closing_peer.join();
    try holding_peer.join();
    try driven;
}

test "a silent deadline loses the synchronous participants or only the expired dispatch lane" {
    const query = mysql.cached_tcp.chunks[3][1];
    for ([_]enum { single, set, dispatch }{ .single, .set, .dispatch }) |mode| {
        var release: std.Io.Event = .unset;
        const steps = cached_login ++ [_]Peer.Step{ .{ .expect = query }, .{ .hold = &release }, .close };
        var first_tmp = std.testing.tmpDir(.{});
        defer first_tmp.cleanup();
        var first_path_buffer: [128]u8 = undefined;
        const first_path = try tmpSocket(&first_tmp, &first_path_buffer);
        var second_tmp = std.testing.tmpDir(.{});
        defer second_tmp.cleanup();
        var second_path_buffer: [128]u8 = undefined;
        const second_path = try tmpSocket(&second_tmp, &second_path_buffer);
        var first_peer: Peer = try .unix(first_path, &steps);
        try first_peer.start();
        const write_steps = cached_login ++ [_]Peer.Step{
            .{ .expect = query }, .{ .expect = "pending" }, .{ .hold = &release }, .close,
        };
        var second_peer: Peer = try .unix(second_path, if (mode == .dispatch) &write_steps else &steps);
        try second_peer.start();
        const first = try std.testing.allocator.create(Connection);
        defer std.testing.allocator.destroy(first);
        const second = try std.testing.allocator.create(Connection);
        defer std.testing.allocator.destroy(second);
        const driven: anyerror!void = drive: {
            defer release.set(std.testing.io);
            openCached(first, first_path, 10_000) catch |err| break :drive err;
            defer first.close();
            openCached(second, second_path, 10_000) catch |err| break :drive err;
            defer second.close();
            first.deadline_ms = std.math.maxInt(u32);
            second.deadline_ms = std.math.maxInt(u32);
            first.query(query[5..]) catch |err| break :drive err;
            second.query(query[5..]) catch |err| break :drive err;
            var lanes = [_]*Connection{ first, second };
            std.testing.expect(!(first.arrived() catch |err| break :drive err)) catch |err| break :drive err;
            std.testing.expect(!(second.arrived() catch |err| break :drive err)) catch |err| break :drive err;
            if (mode != .dispatch) {
                first.deadline_ms = 0;
                const result = if (mode == .single) first.awaitReadable() else Connection.awaitAnyReadable(&lanes, null);
                std.testing.expectError(error.DeadlineExceeded, result) catch |err| break :drive err;
                std.testing.expect(first.lost) catch |err| break :drive err;
                std.testing.expectEqual(mode == .set, second.lost) catch |err| break :drive err;
                break :drive {};
            }
            var wake = Waker.init() catch |err| break :drive err;
            defer wake.deinit();
            const deadline = first.probe.?.deadline_ns;
            for (1..3) |count| {
                wake.drain();
                const pending = wake.waitUntil(Waker.afterMs(10_000));
                wake.wake();
                Connection.awaitAnyReadable(lanes[0..count], pending) catch |err| break :drive err;
                std.testing.expect(!(first.arrived() catch |err| break :drive err)) catch |err| break :drive err;
                std.testing.expectEqual(deadline, first.probe.?.deadline_ns) catch |err| break :drive err;
            }
            wake.drain();
            Connection.awaitAnyReadable(&lanes, wake.waitUntil(Waker.nowNs())) catch |err| break :drive err;
            std.testing.expect(!first.lost and !second.lost) catch |err| break :drive err;
            second.ciphertext = "pending";
            std.testing.expectEqual(Connection.Progress.readable, first.receiveInterest()) catch |err| break :drive err;
            std.testing.expectEqual(Connection.Progress.writable, second.receiveInterest()) catch |err| break :drive err;
            Connection.awaitAnyReadable(&lanes, wake.waitUntil(Waker.afterMs(10_000))) catch |err| break :drive err;
            std.testing.expect(!(second.arrived() catch |err| break :drive err)) catch |err| break :drive err;
            std.testing.expectEqual(Connection.Progress.readable, second.receiveInterest()) catch |err| break :drive err;
            first.probe.?.deadline_ns = 0;
            Connection.awaitAnyReadable(&lanes, wake.waitUntil(Waker.afterMs(10_000))) catch |err| break :drive err;
            std.testing.expect(!first.lost) catch |err| break :drive err;
            std.testing.expectError(error.DeadlineExceeded, first.arrived()) catch |err| break :drive err;
            std.testing.expect(!(second.arrived() catch |err| break :drive err)) catch |err| break :drive err;
            std.testing.expect(first.lost and !second.lost) catch |err| break :drive err;
            second.probe.?.deadline_ns = 0;
            wake.wake();
            Connection.awaitAnyReadable(lanes[1..], wake.waitUntil(Waker.afterMs(10_000))) catch |err| break :drive err;
            std.testing.expect(!second.lost) catch |err| break :drive err;
            std.testing.expectError(error.DeadlineExceeded, second.arrived()) catch |err| break :drive err;
            std.testing.expect(second.lost) catch |err| break :drive err;
            var still_pending = wake.waitUntil(0);
            std.testing.expect(still_pending.poll() catch |err| break :drive err) catch |err| break :drive err;
            break :drive {};
        };
        try first_peer.join();
        try second_peer.join();
        try driven;
    }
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

test "a fragmented answer renews each synchronous wait and a dispatch rescan reads before expiry" {
    const query = mysql.cached_tcp.chunks[3][1];
    const answer = mysql.cached_tcp.chunks[4][1];
    for ([_]enum { single, set, dispatch }{ .single, .set, .dispatch }) |driver| {
        var parts: [3]std.Io.Event = @splat(.unset);
        const steps = cached_login ++ [_]Peer.Step{
            .{ .expect = query },
            .{ .hold = &parts[0] },
            .{ .send = answer[0..1] },
            .{ .hold = &parts[1] },
            .{ .send = answer[1 .. answer.len - 1] },
            .{ .hold = &parts[2] },
            .{ .send = answer[answer.len - 1 ..] },
            .{ .expect = &quit },
        };
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [128]u8 = undefined;
        const path = try tmpSocket(&tmp, &buffer);
        var peer = try Peer.unix(path, &steps);
        const connection = try std.testing.allocator.create(Connection);
        defer std.testing.allocator.destroy(connection);
        try peer.start();
        const driven: anyerror!void = drive: {
            defer for (&parts) |*part| part.set(std.testing.io);
            openCached(connection, path, 10_000) catch |err| break :drive err;
            defer connection.close();
            connection.query(query[5..]) catch |err| break :drive err;
            std.testing.expect(!(connection.arrivedAt(0) catch |err| break :drive err)) catch |err| break :drive err;
            var fds = [_]std.c.pollfd{.{ .fd = connection.fd, .events = std.c.POLL.IN, .revents = 0 }};
            for ([_]usize{ 1, answer.len - 1 }, 1..) |end, index| {
                parts[index - 1].set(std.testing.io);
                while (connection.in_end - connection.in_start < end) {
                    switch (driver) {
                        .single => connection.awaitReadable() catch |err| break :drive err,
                        .set => Connection.awaitAnyReadable(&.{connection}, null) catch |err| break :drive err,
                        .dispatch => if (std.c.poll(&fds, 1, 10_000) != 1) break :drive error.NoAnswer,
                    }
                    const seconds: u64 = if (driver == .dispatch) 3 else 6;
                    std.testing.expect(!(connection.arrivedAt(index * seconds * std.time.ns_per_s) catch |err| break :drive err)) catch |err| break :drive err;
                }
            }
            if (driver == .dispatch) {
                var wake = Waker.init() catch |err| break :drive err;
                defer wake.deinit();
                wake.wake();
                Connection.awaitAnyReadable(&.{connection}, wake.waitUntil(0)) catch |err| break :drive err;
                std.testing.expect(!connection.lost) catch |err| break :drive err;
            }
            parts[2].set(std.testing.io);
            if (std.c.poll(&fds, 1, 10_000) != 1) break :drive error.NoAnswer;
            std.testing.expect(connection.arrivedAt(18 * std.time.ns_per_s) catch |err| break :drive err) catch |err| break :drive err;
            while (!connection.isReady()) _ = connection.next() catch |err| break :drive err;
            break :drive {};
        };
        try peer.join();
        try driven;
    }
}

test "an answer has arrived only once its last packet is buffered, read without waiting" {
    const query = mysql.cached_tcp.chunks[3][1];
    const sample = mysql.cached_tcp.chunks[4][1];
    const answer = sample[0..45] ++ "\x03\x40\x00\x03\xfc\x00\x40" ++ @as([mysql.receive_buffer_min]u8, @splat('x')) ++ sample[55..];
    var rest_due: std.Io.Event = .unset;
    const steps = cached_login ++ [_]Peer.Step{
        .{ .expect = query },
        .{ .send = answer[0 .. answer.len - 1] },
        .{ .hold = &rest_due },
        .{ .send = answer[answer.len - 1 ..] },
        .{ .expect = &quit },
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
        defer rest_due.set(std.testing.io);
        openCached(connection, path, 10_000) catch |err| break :drive err;
        defer connection.close();
        connection.query(query[5..]) catch |err| break :drive err;
        var fds = [_]std.c.pollfd{.{ .fd = connection.fd, .events = std.c.POLL.IN, .revents = 0 }};
        while (connection.in_end - connection.in_start < answer.len - 1) {
            if (std.c.poll(&fds, 1, 10_000) != 1) break :drive error.NoAnswer;
            std.testing.expect(!(connection.arrived() catch |err| break :drive err)) catch |err| break :drive err;
        }
        rest_due.set(std.testing.io);
        while (!(connection.arrived() catch |err| break :drive err))
            if (std.c.poll(&fds, 1, 10_000) != 1) break :drive error.NoAnswer;
        while (!connection.isReady()) _ = connection.next() catch |err| break :drive err;
        std.testing.expectEqual(connection.in_end, connection.in_start) catch |err| break :drive err;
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
    for (connection.send_buffer[0..mysql.send_buffer_min]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "a COMMIT tail is copied after a sent, lost or dropped batch" {
    const allocator = std.testing.allocator;
    const Loss = enum { none, disconnected, peer_closed };
    const Case = struct {
        tail: []const u8,
        loss: Loss,
        drop_tail: bool = false,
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
        if (case.loss != .peer_closed) try peer.join();
        try driven;
    }
}

test "head statements run after the settings and before the body, and only the body's answers are delivered" {
    const allocator = std.testing.allocator;
    const settings = "SET @s=1;";
    const prepare = "PREPARE p FROM 'SELECT ?';";
    const more = 0x08;
    const sent = settings ++ "SET @r1=7,@r2=8;" ++ prepare ++ "DO 1;COMMIT;EXECUTE p USING @r1";
    const packet = [_]u8{ sent.len + 1, 0, 0, 0, 3 } ++ sent.*;
    const replies = statusOk(1, more) ++ statusOk(2, more) ++ statusOk(3, more) ++ okPacket(4, 1, true) ++
        okPacket(5, 0, true) ++ okPacket(6, 2, false);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try tmpSocket(&tmp, &path_buffer);
    var peer: Peer = try .unix(path, &(cached_login ++ [_]Peer.Step{ .{ .expect = &packet }, .{ .send = &replies }, .{ .expect = &quit } }));
    try peer.start();
    const connection = try allocator.create(Connection);
    defer allocator.destroy(connection);
    var transcript: Transcript = .init();
    defer transcript.deinit();
    const driven: anyerror!void = drive: {
        openCached(connection, path, 10_000) catch |err| break :drive err;
        defer connection.close();
        connection.useSettings(settings);
        const first = connection.assignment("@r1=7".len);
        @memcpy(first.into, "@r1=7");
        const w = connection.batch();
        w.writeAll("DO 1;") catch |err| break :drive err;
        connection.writeCommit() catch |err| break :drive err;
        @memcpy(connection.quietStatement(prepare.len), prepare);
        std.testing.expectEqual(2, connection.nextAssignment()) catch |err| break :drive err;
        const second = connection.assignment("@r2=8".len);
        @memcpy(second.into, "@r2=8");
        w.writeAll("EXECUTE p USING @r1") catch |err| break :drive err;
        std.testing.expectEqual(1, first.number) catch |err| break :drive err;
        std.testing.expectEqual(2, second.number) catch |err| break :drive err;
        std.testing.expectEqual("DO 1;COMMIT;EXECUTE p USING @r1".len, connection.batchLen()) catch |err| break :drive err;
        connection.sendBatch() catch |err| break :drive err;
        const tail = connection.copyCommitTail(allocator) orelse break :drive error.OutOfMemory;
        defer allocator.free(tail);
        std.testing.expectEqualStrings("EXECUTE p USING @r1", tail) catch |err| break :drive err;
        std.testing.expectEqualStrings("SET @r1=7,@r2=8;", connection.sentAssignments()) catch |err| break :drive err;
        transcript.untilReady(connection) catch |err| break :drive err;
        std.testing.expectEqualStrings("ok 1 more\nok 0 more\nok 2", transcript.text.written()) catch |err| break :drive err;
        std.testing.expectEqual(1, connection.nextAssignment()) catch |err| break :drive err;
        break :drive {};
    };
    try peer.join();
    try driven;
}

test "a head statement's error is the message's answer and ends it" {
    const allocator = std.testing.allocator;
    const settings = "SET @s=1;";
    const prepare = "PREPARE p FROM 'SELECT ?';";
    const sent = settings ++ prepare ++ "EXECUTE p";
    const packet = [_]u8{ sent.len + 1, 0, 0, 0, 3 } ++ sent.*;
    const replies = statusOk(1, 0x08) ++ [_]u8{ 9, 0, 0, 2, 0xff, 0x48, 0x04, '#', '4', '2', '0', '0', '0' };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try tmpSocket(&tmp, &path_buffer);
    var peer: Peer = try .unix(path, &(cached_login ++ [_]Peer.Step{ .{ .expect = &packet }, .{ .send = &replies }, .{ .expect = &quit } }));
    try peer.start();
    const connection = try allocator.create(Connection);
    defer allocator.destroy(connection);
    var transcript: Transcript = .init();
    defer transcript.deinit();
    const driven: anyerror!void = drive: {
        openCached(connection, path, 10_000) catch |err| break :drive err;
        defer connection.close();
        connection.useSettings(settings);
        @memcpy(connection.quietStatement(prepare.len), prepare);
        connection.batch().writeAll("EXECUTE p") catch |err| break :drive err;
        connection.sendBatch() catch |err| break :drive err;
        transcript.untilReady(connection) catch |err| break :drive err;
        std.testing.expectEqualStrings("err 1096 42000 ", transcript.text.written()) catch |err| break :drive err;
        break :drive {};
    };
    try peer.join();
    try driven;
}

test "a paused batch resumes byte for byte while another connection answers" {
    for ([_]usize{ batch_bytes, batch_bytes + 1 }) |size| try pausedBatch(size, false);
}

test "an expired batch closes without draining while the sibling answer is ready" {
    try pausedBatch(batch_bytes + 1, true);
}

fn pausedBatch(size: usize, expire: bool) !void {
    const allocator = std.testing.allocator;
    const packet = try allocator.alloc(u8, size + prefix_len);
    defer allocator.free(packet);
    std.mem.writeInt(u24, packet[0..3], @intCast(size + 1), .little);
    packet[3] = 0;
    packet[4] = 3;
    for (packet[prefix_len..], 0..) |*byte, i| byte.* = 'a' + @as(u8, @intCast(i % 23));
    var release: std.Io.Event = .unset;
    const steps = cached_login ++ [_]Peer.Step{
        .{ .hold = &release }, .{ .expect = packet }, .{ .send = &okPacket(1, 0, false) }, .{ .expect = &quit },
    };
    const short_steps = cached_login ++ [_]Peer.Step{
        .{ .expect = mysql.cached_tcp.chunks[3][1] }, .{ .send = &okPacket(1, 0, false) }, .{ .expect = &quit },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try tmpSocket(&tmp, &path_buffer);
    const abandon = cached_login ++ [_]Peer.Step{ .{ .hold = &release }, .close };
    var peer = try Peer.unix(path, if (expire) &abandon else &steps);
    try peer.start();
    defer peer.join() catch @panic("batch peer failed");
    defer release.set(std.testing.io);
    const stalled = try allocator.create(Connection);
    defer allocator.destroy(stalled);
    try openCached(stalled, path, 10_000);
    defer stalled.close();
    const capacity: c_int = 8192;
    try std.testing.expectEqual(0, std.c.setsockopt(stalled.fd, std.c.SOL.SOCKET, std.c.SO.SNDBUF, @ptrCast(&capacity), @sizeOf(c_int)));
    try stalled.batch().writeAll(packet[prefix_len..][0..16]);
    try stalled.reserveBatch(size - 16);
    try stalled.batch().writeAll(packet[prefix_len + 16 ..]);
    try stalled.startBatch();
    try std.testing.expectEqual(Connection.Progress.writable, try stalled.stepSend());

    var other_tmp = std.testing.tmpDir(.{});
    defer other_tmp.cleanup();
    var other_buffer: [128]u8 = undefined;
    const other_path = try tmpSocket(&other_tmp, &other_buffer);
    var other_peer = try Peer.unix(other_path, &short_steps);
    try other_peer.start();
    defer other_peer.join() catch @panic("query peer failed");
    const other = try allocator.create(Connection);
    defer allocator.destroy(other);
    try openCached(other, other_path, 10_000);
    defer other.close();
    const text = mysql.cached_tcp.chunks[3][1][prefix_len..];
    const writer = try other.beginQuery(text.len);
    try writer.writeAll(text);
    try writer.flush();
    try other.endQuery();
    if (expire) {
        while (!try other.arrived()) try other.awaitReadable();
        try std.testing.expectError(error.DeadlineExceeded, stalled.stepSendUntil(Waker.nowNs()));
        try std.testing.expect(try other.next() == .ok);
        try std.testing.expect(stalled.lost and stalled.fd < 0 and stalled.large_batch == null);
        try std.testing.expectError(error.ConnectionLost, stalled.next());
        return;
    }
    try std.testing.expect(try other.next() == .ok);
    try std.testing.expectEqual(Connection.Progress.writable, try stalled.stepSend());
    release.set(std.testing.io);
    try stalled.finishSend();
    try std.testing.expect(stalled.large_batch == null);
    try std.testing.expect(try stalled.next() == .ok);
}

test "login waits for greeting and authentication separately and disconnect cancels either wait" {
    const allocator = std.testing.allocator;
    const connection = try allocator.create(Connection);
    defer allocator.destroy(connection);
    for ([_]bool{ false, true }) |after_response| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buffer: [128]u8 = undefined;
        const path = try tmpSocket(&tmp, &path_buffer);
        var peer = try Peer.unix(path, if (after_response) cached_login[0..2] else &.{});
        try peer.start();
        defer peer.join() catch @panic("login peer failed");
        const options: Options = .{
            .address = .{ .unix_socket = path },
            .user = "rui",
            .password = mysql.cached_tcp.password,
            .database = "rui",
            .deadline_ms = 10_000,
        };
        try connection.prepare(options);
        const target = try Connection.Login.resolve(options);
        defer target.deinit();
        try connection.startLogin(&target);
        errdefer connection.disconnect();
        var refusal: std.Io.Writer.Discarding = .init(&.{});
        if (after_response) try connection.awaitReadable();
        try std.testing.expectEqual(Connection.Progress.readable, try connection.stepLogin(&refusal.writer));
        try std.testing.expectEqual(Connection.Progress.readable, try connection.stepLogin(&refusal.writer));
        connection.disconnect();
        for (connection.send_buffer[0..mysql.send_buffer_min]) |byte| try std.testing.expectEqual(0, byte);
    }
}

test "login timeout advances only a pending TCP connect and stops at the last address" {
    const allocator = std.testing.allocator;
    const connection = try allocator.create(Connection);
    defer allocator.destroy(connection);
    var port: u16 = undefined;
    const silent = try Peer.tcp(&port, &.{});
    defer _ = std.c.close(silent.listener);
    var fallback_port: u16 = undefined;
    var fallback = try Peer.tcp(&fallback_port, &(cached_login ++ [_]Peer.Step{.{ .expect = &quit }}));
    try fallback.start();
    defer fallback.join() catch @panic("fallback peer failed");
    var options: Options = .{
        .address = .{ .tcp = .{ .host = "127.0.0.1", .port = port } },
        .user = "rui",
        .password = mysql.cached_tcp.password,
        .database = "rui",
        .deadline_ms = 10_000,
    };
    const first = try Connection.Login.resolve(options);
    defer first.deinit();
    options.address.tcp.port = fallback_port;
    const second = try Connection.Login.resolve(options);
    defer second.deinit();
    var refusal: std.Io.Writer.Discarding = .init(&.{});
    const Case = enum { fallback, exhausted, greeting };
    for ([_]Case{ .fallback, .exhausted, .greeting }) |case| {
        var target = first;
        var address = first.addresses.?.*;
        address.next = if (case == .exhausted) null else second.addresses;
        target.addresses = &address;
        var hold = case != .greeting;
        target.testing_hold_connect = &hold;
        try connection.prepare(options);
        defer connection.close();
        try connection.startLogin(&target);
        if (case == .greeting) {
            while (try connection.stepLogin(&refusal.writer) == .writable) try connection.wait(std.c.POLL.OUT);
            try std.testing.expectEqual(Connection.Progress.readable, try connection.stepLogin(&refusal.writer));
        } else {
            try std.testing.expectEqual(Connection.Progress.writable, try connection.stepLogin(&refusal.writer));
            hold = false;
        }
        switch (case) {
            .fallback => {
                try connection.loginWaitFailed(error.DeadlineExceeded);
                while (true) switch (try connection.stepLogin(&refusal.writer)) {
                    .done => break,
                    else => |interest| try connection.wait(interest.events()),
                };
                try std.testing.expect(connection.isReady());
            },
            .exhausted => try std.testing.expectError(error.ConnectFailed, connection.loginWaitFailed(error.DeadlineExceeded)),
            .greeting => try std.testing.expectError(error.DeadlineExceeded, connection.loginWaitFailed(error.DeadlineExceeded)),
        }
        if (case != .fallback) try std.testing.expectEqual(-1, connection.fd);
    }
}

fn peerTlsContext() !*Peer.ssl.SSL_CTX {
    const c = Peer.ssl;
    const generator = c.EVP_PKEY_CTX_new_from_name(null, "EC", null) orelse return error.TlsSetupFailed;
    defer c.EVP_PKEY_CTX_free(generator);
    if (c.EVP_PKEY_keygen_init(generator) != 1 or c.EVP_PKEY_CTX_set_group_name(generator, "P-256") != 1) return error.TlsSetupFailed;
    var key: ?*c.EVP_PKEY = null;
    if (c.EVP_PKEY_generate(generator, &key) != 1) return error.TlsSetupFailed;
    defer c.EVP_PKEY_free(key);
    const cert = c.X509_new() orelse return error.TlsSetupFailed;
    defer c.X509_free(cert);
    if (c.X509_set_pubkey(cert, key) != 1 or
        c.X509_time_adj_ex(c.X509_getm_notBefore(cert), -1, 0, null) == null or
        c.X509_time_adj_ex(c.X509_getm_notAfter(cert), 1, 0, null) == null or
        c.X509_sign(cert, key, c.EVP_sha256()) <= 0) return error.TlsSetupFailed;
    const context = c.SSL_CTX_new(c.TLS_server_method()) orelse return error.TlsSetupFailed;
    errdefer c.SSL_CTX_free(context);
    if (c.SSL_CTX_use_certificate(context, cert) != 1 or c.SSL_CTX_use_PrivateKey(context, key) != 1) return error.TlsSetupFailed;
    return context;
}

test "TLS backpressure resumes a batch and a streamed query without skipping or repeating bytes" {
    const allocator = std.testing.allocator;
    const context = try peerTlsContext();
    defer Peer.ssl.SSL_CTX_free(context);
    const greeting = mysql.cached_tcp.chunks[0][1];
    var client = try mysql.Client.init(.{ .transport = .tcp_tls, .user = "rui", .password = mysql.cached_tcp.password, .database = "rui" });
    var request: [mysql.send_buffer_min]u8 = undefined;
    const request_len = (try client.read(greeting, &request)).event.?.start_tls;
    var response: [mysql.send_buffer_min]u8 = undefined;
    const response_len = (try client.read("", &response)).event.?.send;
    const connection = try allocator.create(Connection);
    defer allocator.destroy(connection);
    for ([_]bool{ false, true }) |streamed| {
        const len: usize = if (streamed) batch_bytes + 73123 else batch_bytes;
        const packet = try allocator.alloc(u8, prefix_len + len);
        defer allocator.free(packet);
        std.mem.writeInt(u24, packet[0..3], @intCast(len + 1), .little);
        packet[3] = 0;
        packet[4] = 3;
        const text = packet[prefix_len..];
        for (text, 0..) |*byte, i| byte.* = @truncate(i ^ (i >> 8) ^ (i >> 16));
        var release: std.Io.Event = .unset;
        const steps = [_]Peer.Step{
            .{ .send = greeting },                    .{ .expect = request[0..request_len] }, .{ .upgrade = context },
            .{ .expect = response[0..response_len] }, .{ .send = &okPacket(3, 0, false) },    .{ .hold = &release },
            .{ .expect = packet },                    .{ .send = &okPacket(1, 0, false) },    .{ .expect = &quit },
        };
        var port: u16 = undefined;
        var peer = try Peer.tcp(&port, &steps);
        const receive_window: c_int = 32768;
        try std.testing.expectEqual(0, std.c.setsockopt(peer.listener, std.c.SOL.SOCKET, std.c.SO.RCVBUF, @ptrCast(&receive_window), @sizeOf(c_int)));
        try peer.start();
        defer peer.join() catch @panic("TLS peer failed");
        defer release.set(std.testing.io);
        var refusal: std.Io.Writer.Discarding = .init(&.{});
        try connection.open(.{
            .address = .{ .tcp_tls = .{ .host = "127.0.0.1", .port = port, .trust = .encrypted_only } },
            .user = "rui",
            .password = mysql.cached_tcp.password,
            .database = "rui",
            .deadline_ms = 10_000,
        }, &refusal.writer);
        defer connection.close();
        const capacity: c_int = 8192;
        try std.testing.expectEqual(0, std.c.setsockopt(connection.fd, std.c.SOL.SOCKET, std.c.SO.SNDBUF, @ptrCast(&capacity), @sizeOf(c_int)));
        const writer = if (streamed) try connection.beginQuery(len) else connection.batch();
        try writer.writeAll(text[0..batch_bytes]);
        if (streamed) connection.startChunk() else try connection.startBatch();
        try std.testing.expectEqual(Connection.Progress.writable, try connection.stepSend());
        release.set(std.testing.io);
        try connection.finishSend();
        if (streamed) {
            try writer.writeAll(text[batch_bytes..]);
            connection.startChunk();
            try connection.finishSend();
        }
        try std.testing.expect(try connection.next() == .ok);
        try std.testing.expect(connection.isReady());
    }
}

test "reopen refuses incompatible TLS transport and verification before invalid credentials or failed resolution" {
    const allocator = std.testing.allocator;
    const connection = try allocator.create(Connection);
    defer allocator.destroy(connection);
    var refusal: std.Io.Writer.Discarding = .init(&.{});
    const encrypted: Address = .{ .tcp_tls = .{ .host = "127.0.0.1", .port = 3306, .trust = .encrypted_only } };
    const plain: Address = .{ .tcp = .{ .host = "127.0.0.1", .port = 3306 } };
    const verified: Address = .{ .tcp_tls = .{ .host = "127.0.0.1", .port = 3306, .trust = .system } };
    const Case = struct { original: Address, replacement: Address };
    for ([_]Case{
        .{ .original = plain, .replacement = encrypted },
        .{ .original = encrypted, .replacement = plain },
        .{ .original = encrypted, .replacement = verified },
    }) |case| {
        var options: Options = .{ .address = case.original, .user = "rui", .password = "", .database = "rui" };
        try connection.prepare(options);
        defer connection.close();
        options.address = case.replacement;
        const target = try Connection.Login.resolve(options);
        defer target.deinit();
        try std.testing.expectError(error.TlsRefused, connection.startLogin(&target));
        options.user = "";
        try std.testing.expectError(error.InvalidOptions, Connection.Login.resolve(options));
        try std.testing.expectError(error.TlsRefused, connection.reopen(options, &refusal.writer));
        options.user = "rui";
        const bad_host = "invalid::address::literal";
        switch (options.address) {
            .tcp => |*tcp| tcp.host = bad_host,
            .tcp_tls => |*tcp| tcp.host = bad_host,
            .unix_socket => unreachable,
        }
        try std.testing.expectError(error.HostNotFound, Connection.Login.resolve(options));
        try std.testing.expectError(error.TlsRefused, connection.reopen(options, &refusal.writer));
    }
}
