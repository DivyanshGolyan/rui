//! One MCP POST on the Host's MCP client, read as head, body slices and end.
//! It is sent on the first `advance`, so the caller decides when bytes may leave.
const std = @import("std");
const http = @import("http");
const pages = @import("../os/pages.zig");
const headers = @import("headers.zig");
const Transport = @import("Transport.zig");

const Exchange = @This();

/// Room for what one drive can deliver to a stream before its reader takes it.
pub const sink_bytes = http.read_allowance_bytes + http.read_buffer_bytes;
const max_content_type_bytes = 128;

pub const Error = error{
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
    content_type: ?[]const u8,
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
    done,

    const Transition = enum { launched, finished };

    fn next(state: State, transition: Transition) State {
        return switch (transition) {
            .launched => if (state == .prepared) .sending else state,
            .finished => .done,
        };
    }
};

transport: *Transport,
stream: http.Stream,
sink: []u8,
state: State,
/// Set when the client collected the stream; its `end()` then holds the cause.
collected: bool,
status: u16,
content_type: [max_content_type_bytes]u8,
content_type_len: ?u8,
head_given: bool,
/// Body bytes handed out by the last `advance`, taken from the sink on the next.
given: usize,
/// Whether a request byte left, kept when the stream is released.
sent: bool,

pub fn init(self: *Exchange, server: Transport.Server, request: @import("post.zig").Request) error{ OutOfMemory, InvalidRequest }!void {
    self.* = .{
        .transport = server.transport,
        .stream = .idle,
        .sink = &.{},
        .state = .prepared,
        .collected = false,
        .status = 0,
        .content_type = undefined,
        .content_type_len = null,
        .head_given = false,
        .given = 0,
        .sent = false,
    };
    var fields: [headers.max_fields]http.Field = undefined;
    for (request.head.slice(), fields[0..request.head.len]) |field, *out| out.* = .{ .name = field.name, .value = field.value, .sensitive = field.sensitive };
    self.sink = pages.mapZeroed(u8, sink_bytes) catch return error.OutOfMemory;
    errdefer {
        pages.unmapZeroed(self.sink);
        self.sink = &.{};
    }
    try self.transport.client.prepare(&self.stream, .{
        .endpoint = server.endpoint,
        .fields = fields[0..request.head.len],
        .body = .{ .bytes = request.body },
        .sink = .{ .buffer = self.sink },
    });
}

pub fn deinit(self: *Exchange) void {
    if (self.sink.len == 0) return;
    self.sent = self.stream.requestSent();
    self.transport.client.cancel(&self.stream);
    self.stream.deinit();
    // A cancelled HTTP/1.1 request's connection closes on the next drive; close it now.
    drive(self.transport);
    pages.unmapZeroed(self.sink);
    self.sink = &.{};
    self.state = self.state.next(.finished);
}

fn ofStream(stream: *http.Stream) *Exchange {
    return @fieldParentPtr("stream", stream);
}

/// Moves every open request on `transport` as far as its bytes allow, without blocking.
fn drive(transport: *Transport) void {
    var routes: Routes = .{};
    transport.client.drive(&routes) catch return;
    while (transport.client.nextFinished()) |stream| ofStream(stream).collected = true;
}

/// Hands each stream's events to the exchange that owns it.
const Routes = struct {
    pub fn observe(_: *Routes, stream: *http.Stream, event: http.Event) http.Verdict {
        return ofStream(stream).observe(event);
    }
};

/// Whether the request was handed to the client; it may send from then on.
pub fn launched(self: *const Exchange) bool {
    return self.state != .prepared;
}

/// Whether any request byte has left, so the peer may have acted on it.
pub fn requestSent(self: *const Exchange) bool {
    return if (self.sink.len == 0) self.sent else self.stream.requestSent();
}

fn observe(self: *Exchange, event: http.Event) http.Verdict {
    switch (event) {
        .head => |head| if (head.kind == .final) {
            self.status = head.status;
            for (head.fields) |field| if (std.mem.eql(u8, field.name, "content-type")) {
                const length = @min(field.value.len, max_content_type_bytes);
                @memcpy(self.content_type[0..length], field.value[0..length]);
                self.content_type_len = @intCast(length);
            };
        },
        .body, .body_retired => {},
    }
    return .accept;
}

pub fn advance(self: *Exchange) Error!Event {
    if (self.state == .done) return .end;
    if (self.given != 0) {
        self.transport.client.take(&self.stream, self.given);
        self.given = 0;
    }
    if (self.state == .prepared) {
        self.transport.client.launch(&self.stream);
        self.state = self.state.next(.launched);
    }
    drive(self.transport);
    if (self.status != 0 and !self.head_given) {
        self.head_given = true;
        return .{ .head = .{ .status = self.status, .content_type = if (self.content_type_len) |length| self.content_type[0..length] else null } };
    }
    const held: usize = @intCast(self.stream.responseLength());
    if (held != 0) {
        self.given = held;
        return .{ .body = self.sink[0..held] };
    }
    if (!self.collected) return .waiting;
    const end = self.stream.end().?;
    self.state = self.state.next(.finished);
    return if (end.cause == .complete) .end else failure(end);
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
