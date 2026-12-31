const std = @import("std");
const http = @import("http");
const pages = @import("../os/pages.zig");
const headers = @import("headers.zig");
const reply = @import("reply.zig");
const Transport = @import("Transport.zig");
const challenge = @import("../oauth/challenge.zig");

const Exchange = @This();

pub const sink_bytes = http.read_allowance_bytes + http.read_buffer_bytes;
const authenticate_bytes = http.max_field_block_bytes;

pub const Error = http.DriveError || error{
    LocalFailure,
    ConnectFailed,
    ResolveFailed,
    TlsFailed,
    UntrustedPeer,
    ProxyFailed,
    ConnectionLost,
    ProtocolError,
    AnswerTooLarge,
};

pub const Head = struct {
    status: u16,
    reading: reply.Reading,
    challenge: ?challenge.Challenge,
};

pub const Event = union(enum) {
    waiting,
    head: Head,
    body: []const u8,
    end,
};

const State = enum {
    prepared,
    sending,
    submitted,
    done,

    const Transition = enum { launched, submitted, finished };

    fn next(state: State, transition: Transition) State {
        return switch (transition) {
            .launched => if (state == .prepared) .sending else state,
            .submitted => if (state == .sending) .submitted else state,
            .finished => .done,
        };
    }
};

transport: *Transport,
stream: http.Stream,
memory: []u8,
state: State,
status: u16,
pending_reading: ?reply.Reading,
authenticate_len: ?u16,
given: usize,
sent: bool,
consume: ?Consumer,
next_ready: ?*Exchange = null,
queued: bool = false,

const Consumer = *const fn (*Exchange, []const u8) void;

pub fn init(self: *Exchange, server: Transport.Server, request: @import("post.zig").Request, consume: ?Consumer) error{ OutOfMemory, InvalidRequest }!void {
    self.* = .{
        .transport = server.transport,
        .stream = .idle,
        .memory = &.{},
        .state = .prepared,
        .status = 0,
        .pending_reading = null,
        .authenticate_len = 0,
        .given = 0,
        .sent = false,
        .consume = consume,
    };
    var fields: [headers.max_fields]http.Field = undefined;
    for (request.head.slice(), fields[0..request.head.len]) |field, *out| out.* = .{ .name = field.name, .value = field.value, .sensitive = field.sensitive };
    self.memory = pages.mapZeroed(u8, sink_bytes + 2 * authenticate_bytes) catch return error.OutOfMemory;
    errdefer {
        pages.unmapZeroed(self.memory);
        self.memory = &.{};
    }
    try self.transport.client.prepare(&self.stream, .{
        .endpoint = server.endpoint,
        .fields = fields[0..request.head.len],
        .body = .{ .bytes = request.body },
        .sink = .{ .buffer = self.memory[0..sink_bytes] },
    });
}

pub fn deinit(self: *Exchange) void {
    if (self.memory.len == 0) return;
    self.sent = self.stream.requestSent();
    self.transport.client.cancel(&self.stream);
    self.stream.deinit();
    drive(self.transport) catch |err| switch (err) {
        error.PollFailed => {},
    };
    pages.unmapZeroed(self.memory);
    self.memory = &.{};
    self.state = self.state.next(.finished);
}

fn ofStream(stream: *http.Stream) *Exchange {
    return @fieldParentPtr("stream", stream);
}

fn drive(transport: *Transport) http.DriveError!void {
    var routes: Routes = .{};
    defer routes.drain();
    const result = transport.client.drive(&routes);
    while (transport.client.nextFinished() != null) {}
    return result;
}

const Routes = struct {
    ready: ?*Exchange = null,

    pub fn observe(self: *Routes, stream: *http.Stream, event: http.Event) http.Verdict {
        const exchange = ofStream(stream);
        if (event == .body and exchange.consume != null and !exchange.queued) {
            exchange.next_ready = self.ready;
            exchange.queued = true;
            self.ready = exchange;
        }
        return exchange.observe(event);
    }

    fn drain(self: *Routes) void {
        while (self.ready) |exchange| {
            self.ready = exchange.next_ready;
            exchange.next_ready = null;
            exchange.queued = false;
            const held: usize = @intCast(exchange.stream.responseLength());
            if (held == 0) continue;
            exchange.consume.?(exchange, exchange.memory[0..held]);
            exchange.transport.client.take(&exchange.stream, held);
        }
    }
};

pub fn launched(self: *const Exchange) bool {
    return self.state != .prepared;
}

pub fn takeSubmission(self: *Exchange) bool {
    if (self.state != .sending or !self.stream.requestSubmitted()) return false;
    self.state = self.state.next(.submitted);
    return true;
}

pub fn requestSent(self: *const Exchange) bool {
    return if (self.memory.len == 0) self.sent else self.stream.requestSent();
}

fn observe(self: *Exchange, event: http.Event) http.Verdict {
    switch (event) {
        .head => |head| if (head.kind == .final) {
            self.status = head.status;
            var content_type: ?[]const u8 = null;
            for (head.fields) |field| if (std.mem.eql(u8, field.name, "content-type")) {
                content_type = field.value;
            } else if (std.mem.eql(u8, field.name, "www-authenticate")) self.keepAuthenticate(field.value);
            self.pending_reading = reply.reading(head.status, content_type);
        },
        .body, .body_retired => {},
    }
    return .accept;
}

/// RFC 9110 §11.6.1: a challenge may span several `WWW-Authenticate` lines.
fn keepAuthenticate(self: *Exchange, line: []const u8) void {
    const kept = self.authenticate_len orelse return;
    const separator = if (kept == 0) "" else ", ";
    if (kept + separator.len + line.len > authenticate_bytes) {
        self.authenticate_len = null;
        return;
    }
    const area = self.memory[sink_bytes..][0..authenticate_bytes];
    @memcpy(area[kept..][0..separator.len], separator);
    @memcpy(area[kept + separator.len ..][0..line.len], line);
    self.authenticate_len = @intCast(kept + separator.len + line.len);
}

fn challengeOf(self: *Exchange) ?challenge.Challenge {
    if (self.status != 401 and self.status != 403) return null;
    const kept = self.authenticate_len orelse return null;
    const value = self.memory[sink_bytes..][0..kept];
    return challenge.bearer(value, self.memory[sink_bytes + authenticate_bytes ..]) catch null;
}

pub fn takeHead(self: *Exchange) ?Head {
    const reading = self.pending_reading orelse return null;
    self.pending_reading = null;
    return .{
        .status = self.status,
        .reading = reading,
        .challenge = self.challengeOf(),
    };
}

pub fn pump(self: *Exchange) http.DriveError!void {
    if (self.state == .done) return;
    if (self.given != 0) {
        self.transport.client.take(&self.stream, self.given);
        self.given = 0;
    }
    if (self.state == .prepared) {
        self.transport.client.launch(&self.stream);
        self.state = self.state.next(.launched);
    }
    if (self.stream.end() != null) return;
    drive(self.transport) catch |err| {
        if (self.stream.end() == null) return err;
    };
}

pub fn advance(self: *Exchange) Error!Event {
    try self.pump();
    if (self.takeHead()) |head| return .{ .head = head };
    const held: usize = @intCast(self.stream.responseLength());
    if (held != 0) {
        self.given = held;
        return .{ .body = self.memory[0..held] };
    }
    return if (try self.ended()) .end else .waiting;
}

pub fn ended(self: *Exchange) Error!bool {
    if (self.state == .done) return true;
    const end = self.stream.end() orelse return false;
    self.state = self.state.next(.finished);
    return if (end.cause == .complete) true else failure(end);
}

fn failure(end: http.End) Error {
    return switch (end.cause) {
        .complete => unreachable,
        .sink_refused => error.AnswerTooLarge,
        .resolve_failed => error.ResolveFailed,
        .tls_failed => error.TlsFailed,
        .untrusted_peer => error.UntrustedPeer,
        .proxy_auth_required, .proxy_refused, .proxy_failed => error.ProxyFailed,
        .connect_failed, .connect_timeout, .refused => if (end.request_sent) error.ConnectionLost else error.ConnectFailed,
        .protocol_error, .rejected_headers, .encoded_response => error.ProtocolError,
        .local_failure, .sink_failed, .body_failed => if (end.request_sent) error.ConnectionLost else error.LocalFailure,
        .connection_lost, .reset_by_peer, .peer_silent, .inactive => error.ConnectionLost,
    };
}
