const std = @import("std");
const openssl = @import("tls_client").c;
const policy = @import("policy.zig");
const H2Session = @import("H2Session.zig");
const H1Session = @import("H1Session.zig");
const dial_policy = @import("dial_policy.zig");
const Record = @import("Stream.zig");
const Origin = @import("Origin.zig");
const Resolver = @import("Resolver.zig");
const tls = @import("tls.zig");
const proxy = @import("proxy.zig");

const Session = union(policy.Protocol) { h2: H2Session, http1: H1Session };
const sec_trust = @import("sec_trust.zig");
const socket_os = @import("os").socket;
const Env = @import("Env.zig");
const Wire = @import("Wire.zig");
const Connection = @This();

const lifecycle = @import("connection_state.zig");
pub const State = lifecycle.State;

env: *const Env,
index: u32,
state: State,
origin: u8,
carried_any: bool,
read_capped: bool,
poll_slot: u32,
revents: i16,
wire: Wire,
earlier: std.posix.fd_t,
earlier_revents: i16,
next_attempt_ns: u64,
tunnel_sent: u16,
tunnel_request_len: u16,
tunnel_answer: proxy.Answer,
uses_lookup: bool,
address_index: u8,
verification: if (sec_trust.enabled) ?*sec_trust.Job else void,
session: ?Session,
setup_deadline_ns: u64,
last_inbound_ns: u64,
ping_sent_ns: ?u64,
idle_since_ns: ?u64,

pub const Lost = policy.Lost;
pub const Failure = union(enum) { setup: policy.Cause, lost: Lost, redial };

pub fn vacant(env: *const Env, index: u32) Connection {
    return .{
        .env = env,
        .index = index,
        .state = .free,
        .origin = 0,
        .carried_any = false,
        .read_capped = false,
        .poll_slot = 0,
        .revents = 0,
        .wire = Wire.closed_wire,
        .earlier = -1,
        .earlier_revents = 0,
        .next_attempt_ns = 0,
        .tunnel_sent = 0,
        .tunnel_request_len = 0,
        .tunnel_answer = .{},
        .uses_lookup = false,
        .address_index = 0,
        .verification = if (sec_trust.enabled) null else {},
        .session = null,
        .setup_deadline_ns = 0,
        .last_inbound_ns = 0,
        .ping_sent_ns = null,
        .idle_since_ns = null,
    };
}

pub fn hasSession(self: *const Connection) bool {
    return self.session != null;
}

pub fn pings(self: *const Connection) bool {
    return if (self.session) |session| std.meta.activeTag(session) == .h2 else false;
}

pub fn inFlight(self: *const Connection) u32 {
    return if (self.session) |*session| switch (session.*) {
        inline else => |*s| s.inFlight(),
    } else 0;
}

pub fn maxStreams(self: *const Connection) u32 {
    return if (self.session) |*session| switch (session.*) {
        inline else => |*s| s.maxStreams(),
    } else 0;
}

pub fn settingUp(self: *const Connection) bool {
    return switch (self.state) {
        .resolving, .connecting, .tunneling, .handshaking, .verifying, .awaiting_settings => true,
        .free, .ready, .draining => false,
    };
}

/// OpenSSL holds decrypted bytes not yet read, which poll cannot see. A
/// partial record does not count: it waits for the socket like any read.
pub fn tlsPending(self: *const Connection) bool {
    return self.session != null and self.wire.pending();
}

pub fn hasRoom(self: *const Connection) bool {
    return self.state == .ready and self.inFlight() < self.maxStreams();
}

pub fn view(self: *const Connection) policy.ConnectionView {
    return .{
        .ready = self.state == .ready or self.state == .draining,
        .draining = self.state == .draining,
        .streams = self.inFlight(),
        .peer_max_streams = self.maxStreams(),
    };
}

pub fn register(self: *Connection, pollfds: []std.c.pollfd, used: usize) usize {
    self.revents = 0;
    self.earlier_revents = 0;
    self.poll_slot = 0;
    var count = used;
    const events = self.pollEvents() orelse return count;
    count += 1;
    pollfds[count] = .{ .fd = self.wire.socket, .events = events, .revents = 0 };
    self.poll_slot = @intCast(count);
    const earlier = self.earlierAttempt() orelse return count;
    count += 1;
    pollfds[count] = .{ .fd = earlier, .events = std.c.POLL.OUT, .revents = 0 };
    return count;
}

pub fn collect(self: *Connection, pollfds: []const std.c.pollfd) void {
    if (self.poll_slot == 0) return;
    self.revents = pollfds[self.poll_slot].revents;
    if (self.earlierAttempt() != null) self.earlier_revents = pollfds[self.poll_slot + 1].revents;
}

fn pollEvents(self: *const Connection) ?i16 {
    return switch (self.state) {
        .free, .resolving, .verifying => null,
        .connecting => std.c.POLL.OUT,
        .tunneling => if (self.tunnel_sent < self.tunnel_request_len) std.c.POLL.OUT else std.c.POLL.IN,
        .handshaking => if (self.wire.wants_write) std.c.POLL.OUT else std.c.POLL.IN,
        .awaiting_settings, .ready, .draining => blk: {
            const write = self.wire.wants_write or switch ((&self.session.?).*) {
                inline else => |*s| s.wantsWrite(),
            };
            break :blk if (write) std.c.POLL.IN | std.c.POLL.OUT else std.c.POLL.IN;
        },
    };
}

fn originOf(self: *const Connection) *Origin {
    return &self.env.origins[self.origin];
}

pub fn open(self: *Connection, origin_index: u8, serial: u64) ?Failure {
    std.debug.assert(self.state == .free);
    self.origin = origin_index;
    self.wire.serial = serial;
    self.wire.faults = self.env.faults;
    self.setup_deadline_ns = self.env.clock.now() +| self.env.connect_timeout_ns;
    const origin = self.originOf();
    if (origin.target.pinned.len != 0) return self.advanceAttempts(false, self.env.clock.now());
    self.advance(.resolve);
    if (!origin.lookup.acquire(self.env.waker, origin.target)) return .{ .setup = .local_failure };
    self.uses_lookup = true;
    return null;
}

/// Takes the setup one step on from whatever its state is waiting for, and
/// fails it once the connect deadline passes.
pub fn advanceSetup(self: *Connection, time: u64) ?Failure {
    if (!self.settingUp()) return null;
    const stepped = switch (self.state) {
        .resolving => self.finishLookup(),
        .connecting => self.advanceConnect(time),
        .tunneling => if (self.revents != 0) self.continueTunnel() else null,
        .handshaking => if (self.revents != 0) self.continueHandshake() else null,
        .verifying => self.finishVerification(),
        else => null,
    };
    if (stepped != null) return stepped;
    if (self.settingUp() and time >= self.setup_deadline_ns) return .{ .setup = .connect_timeout };
    return null;
}

fn finishLookup(self: *Connection) ?Failure {
    const lookup = self.originOf().lookup.result() orelse return null;
    if (lookup.found().len == 0) return .{ .setup = .resolve_failed };
    return self.advanceAttempts(false, self.env.clock.now());
}

fn stopUsingLookup(self: *Connection) void {
    if (!self.uses_lookup) return;
    self.uses_lookup = false;
    self.originOf().lookup.release();
}

fn advanceConnect(self: *Connection, time: u64) ?Failure {
    var failed = false;
    if (self.earlier >= 0 and self.earlier_revents != 0) {
        if (connectSucceeded(self.earlier)) {
            std.mem.swap(std.posix.fd_t, &self.wire.socket, &self.earlier);
            return self.connected();
        }
        self.dropEarlier();
        failed = true;
    }
    if (self.revents != 0) {
        if (connectSucceeded(self.wire.socket)) return self.connected();
        self.dropNewest();
        failed = true;
    }
    return self.advanceAttempts(failed, time);
}

fn earlierAttempt(self: *const Connection) ?std.posix.fd_t {
    return if (self.state == .connecting and self.earlier >= 0) self.earlier else null;
}

pub fn setupDeadline(self: *const Connection) u64 {
    if (self.next_attempt_ns == 0) return self.setup_deadline_ns;
    return @min(self.next_attempt_ns, self.setup_deadline_ns);
}

fn advance(self: *Connection, event: lifecycle.Event) void {
    self.state = lifecycle.next(self.state, event).?;
}

fn advanceAttempts(self: *Connection, failed: bool, time: u64) ?Failure {
    self.advance(.connect);
    var refused = failed;
    while (true) {
        switch (dial_policy.nextAttempt(.{
            .in_flight = @as(u8, @intFromBool(self.wire.socket >= 0)) + @intFromBool(self.earlier >= 0),
            .more_addresses = self.originOf().address(self.address_index) != null,
            .failed = refused,
            .delay_passed = self.next_attempt_ns != 0 and time >= self.next_attempt_ns,
        })) {
            .wait => return null,
            .fail => return .{ .setup = .connect_failed },
            .replace_oldest => self.dropEarlier(),
            .start => {},
        }
        switch (self.attempt(time)) {
            .connected => return self.connected(),
            .in_flight => return null,
            .refused => refused = true,
            .local_failure => return .{ .setup = .local_failure },
        }
    }
}

fn attempt(self: *Connection, time: u64) enum { connected, in_flight, refused, local_failure } {
    std.debug.assert(self.earlier < 0);
    const address = self.originOf().address(self.address_index).?;
    self.address_index += 1;
    self.next_attempt_ns = if (self.originOf().address(self.address_index) != null) time +| dial_policy.attempt_delay_ns else 0;
    const fd = std.c.socket(address.family, std.c.SOCK.STREAM, 0);
    if (fd < 0) return .local_failure;
    self.earlier = self.wire.socket;
    self.wire.socket = fd;
    if (!socket_os.configure(fd, true)) return .local_failure;
    while (true) {
        switch (std.posix.errno(std.c.connect(fd, @ptrCast(&address.storage), address.length))) {
            .SUCCESS => return .connected,
            .INTR => continue,
            .INPROGRESS => return .in_flight,
            else => {
                self.dropNewest();
                return .refused;
            },
        }
    }
}

fn dropEarlier(self: *Connection) void {
    if (self.earlier >= 0) closeSocket(self.earlier);
    self.earlier = -1;
}

fn dropNewest(self: *Connection) void {
    closeSocket(self.wire.socket);
    self.wire.socket = self.earlier;
    self.earlier = -1;
}

fn connectSucceeded(fd: std.posix.fd_t) bool {
    var result: c_int = 0;
    var result_len: std.c.socklen_t = @sizeOf(c_int);
    return std.c.getsockopt(fd, std.c.SOL.SOCKET, std.c.SO.ERROR, &result, &result_len) == 0 and result == 0;
}

fn closeSocket(fd: std.posix.fd_t) void {
    _ = std.c.close(fd);
}

fn connected(self: *Connection) ?Failure {
    self.dropEarlier();
    self.next_attempt_ns = 0;
    self.stopUsingLookup();
    const origin = self.originOf();
    if (origin.scheme == .http) return self.startAdmittedProtocol(origin.cleartextProtocol());
    if (origin.via != null) return self.startTunnel();
    return self.startTls();
}

fn startTunnel(self: *Connection) ?Failure {
    var request: [proxy.max_request_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &request);
    self.tunnel_request_len = @intCast(self.tunnelRequest(&request).len);
    self.tunnel_sent = 0;
    self.tunnel_answer = .{};
    self.advance(.tunnel);
    return self.continueTunnel();
}

fn tunnelRequest(self: *const Connection, buffer: *[proxy.max_request_bytes]u8) []const u8 {
    const origin = self.originOf();
    return proxy.connectRequest(buffer, origin.host, origin.port, origin.via.?.credentials);
}

fn continueTunnel(self: *Connection) ?Failure {
    if (self.tunnel_sent < self.tunnel_request_len) {
        var request: [proxy.max_request_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &request);
        switch (self.wire.writeSome(self.tunnelRequest(&request)[self.tunnel_sent..])) {
            .bytes => |count| self.tunnel_sent += @intCast(count),
            .again => return null,
            .closed => return .{ .setup = .proxy_failed },
        }
        if (self.tunnel_sent < self.tunnel_request_len) return null;
    }
    var buffer: [512]u8 = undefined;
    while (true) {
        const count = switch (self.wire.readSome(&buffer)) {
            .bytes => |count| count,
            .again => return null,
            .closed => return .{ .setup = .proxy_failed },
        };
        switch (self.tunnel_answer.feed(buffer[0..count])) {
            .more => {},
            .malformed => return .{ .setup = .proxy_failed },
            .done => |answer| {
                if (dial_policy.tunnelRefusal(answer.status)) |cause| return .{ .setup = cause };
                if (answer.used != count) return .{ .setup = .proxy_failed };
                return self.startTls();
            },
        }
    }
}

fn startTls(self: *Connection) ?Failure {
    const origin = self.originOf();
    const context = &self.env.tls.*.?;
    self.wire.ssl = context.newSession(self.wire.socket, origin.server_name, if (origin.literal != null) .ip_literal else .dns_name) orelse
        return .{ .setup = .local_failure };
    self.advance(.handshake);
    return self.continueHandshake();
}

fn continueHandshake(self: *Connection) ?Failure {
    const progress = tls.handshake(self.wire.ssl.?);
    self.wire.noteTls(progress);
    switch (progress) {
        .done => {
            if (sec_trust.enabled and self.env.tls.*.?.deferred) return self.startVerification();
            return self.startTrustedSession();
        },
        .want_read, .want_write => {},
        .failed => |cause| return .{ .setup = cause },
    }
    return null;
}

fn startVerification(self: *Connection) ?Failure {
    std.debug.assert(self.verification == null);
    const server_name = self.originOf().server_name;
    self.verification = sec_trust.Verification.start(self.env.waker, self.wire.ssl.?, server_name) orelse
        return .{ .setup = .local_failure };
    self.advance(.verify);
    return null;
}

fn finishVerification(self: *Connection) ?Failure {
    if (!sec_trust.enabled) unreachable else {
        const verdict = (self.verification.?.result() orelse return null).verdict;
        self.releaseVerification();
        return switch (verdict) {
            .trusted => self.startTrustedSession(),
            .untrusted => .{ .setup = .untrusted_peer },
            .failed => .{ .setup = .local_failure },
        };
    }
}

fn startTrustedSession(self: *Connection) ?Failure {
    return self.startAdmittedProtocol(tls.negotiated(self.wire.ssl.?));
}

fn startAdmittedProtocol(self: *Connection, protocol: policy.Protocol) ?Failure {
    if (self.env.protocol_requirement == .h2_required and protocol != .h2) return .{ .setup = .protocol_error };
    return switch (protocol) {
        .h2 => self.startSession(.{ .h2 = .{} }),
        .http1 => self.startSession(.{ .http1 = .{} }),
    };
}

fn startSession(self: *Connection, session: Session) ?Failure {
    const before = self.mark();
    self.session = session;
    self.advance(.await_settings);
    return self.apply(before, switch ((&self.session.?).*) {
        inline else => |*s| s.start(self.env, &self.wire),
    });
}

pub fn submit(self: *Connection, record: *Record, origin: *const Origin, path: []const u8) ?i32 {
    std.debug.assert(self.hasRoom());
    return switch ((&self.session.?).*) {
        inline else => |*s| s.submit(record, origin, path),
    };
}

pub fn adopt(self: *Connection, record: *Record, stream_id: i32) void {
    _ = record.apply(.{ .open = .{ .stream_id = stream_id, .connection = self.index + 1, .first = !self.carried_any } });
    self.carried_any = true;
    self.idle_since_ns = null;
}

pub fn detach(self: *Connection, record: *Record) void {
    const before = self.mark();
    _ = self.apply(before, switch ((&self.session.?).*) {
        inline else => |*s| s.detach(record),
    });
}

pub fn ping(self: *Connection, time: u64) void {
    const sent = switch ((&self.session.?).*) {
        inline else => |*s| s.ping(),
    };
    if (sent) self.ping_sent_ns = time;
}

pub fn readReady(self: *Connection) ?Failure {
    self.read_capped = false;
    if (!self.hasSession() or (self.revents == 0 and !self.tlsPending())) return null;
    const before = self.mark();
    const report = switch ((&self.session.?).*) {
        inline else => |*s| s.receive(&self.wire),
    };
    self.read_capped = report.outcome == .capped;
    return self.apply(before, report);
}

const Mark = struct { in_flight: u32, received: u64 };

fn mark(self: *const Connection) Mark {
    return .{ .in_flight = self.inFlight(), .received = self.wire.received };
}

/// The one place that turns what the session read into Connection state.
fn apply(self: *Connection, before: Mark, report: Env.Report) ?Failure {
    const time = self.env.clock.now();
    if (self.wire.received != before.received) {
        self.last_inbound_ns = time;
        self.ping_sent_ns = null;
    }
    if (report.learned) |fact| {
        self.originOf().learn(fact);
        if (std.meta.activeTag(fact) == .http1 and std.meta.activeTag(self.session.?) == .h2) {
            return if (self.env.protocol_requirement == .h2_required) .{ .setup = .protocol_error } else .redial;
        }
    }
    const was = self.state;
    self.state = lifecycle.afterReport(was, .{ .settings = report.learned != null, .drain = report.drain });
    if (was == .awaiting_settings and self.state != .awaiting_settings) {
        self.idle_since_ns = time;
        self.last_inbound_ns = time;
    }
    if (before.in_flight > 0 and self.inFlight() == 0) self.idle_since_ns = time;
    return if (report.failure) |cause| self.failure(cause) else null;
}

pub fn send(self: *Connection) ?Failure {
    const before = self.mark();
    return self.apply(before, switch ((&self.session.?).*) {
        inline else => |*s| s.send(&self.wire),
    });
}

fn failure(self: *const Connection, cause: policy.Cause) ?Failure {
    return switch (self.state) {
        .free => null,
        .ready, .draining => .{ .lost = self.lost(cause) },
        else => .{ .setup = if (cause == .connection_lost) .connect_failed else cause },
    };
}

pub fn lost(self: *const Connection, cause: policy.Cause) Lost {
    if (self.session) |*session| return switch (session.*) {
        inline else => |*s| s.lostWith(cause),
    };
    return .{ .cause = cause, .goaway_last_stream_id = null };
}

pub fn retire(self: *Connection) void {
    std.debug.assert(self.state == .ready or self.state == .draining);
    if (self.inFlight() == 0) self.close(.goaway) else self.advance(.drain);
}

pub fn close(self: *Connection, mode: enum { goaway, abrupt }) void {
    if (self.session) |*session| {
        const goaway = mode == .goaway and (self.state == .ready or self.state == .draining);
        switch (session.*) {
            inline else => |*s| s.close(&self.wire, goaway),
        }
    }
    if (self.wire.ssl) |ssl| openssl.SSL_free(ssl);
    self.stopUsingLookup();
    if (self.wire.socket >= 0) closeSocket(self.wire.socket);
    self.dropEarlier();
    const verification = self.verification;
    self.* = .vacant(self.env, self.index);
    self.verification = verification;
}

pub fn available(self: *Connection) bool {
    if (self.state != .free) return false;
    if (sec_trust.enabled) if (self.verification) |verification| {
        if (verification.result() == null) return false;
        self.releaseVerification();
    };
    return true;
}

pub fn releaseVerification(self: *Connection) void {
    if (!sec_trust.enabled) return;
    if (self.verification) |verification| verification.release();
    self.verification = null;
}
