const std = @import("std");
const http1 = @import("http1");
const c = @import("h2_c");
const openssl = @import("tls_client").c;
const http = @import("http.zig");
const policy = @import("policy.zig");
const Record = @import("Stream.zig");
const Origin = @import("Origin.zig");
const Env = @import("Env.zig");
const Wire = @import("Wire.zig");
const H2Session = @This();

env: *const Env = undefined,
session: ?*c.nghttp2_session = null,
in_flight: u32 = 0,
peer_max_streams: u32 = 0,
goaway_last_stream_id: ?u32 = null,
closing_stream_id: i32 = 0,
/// Bytes from the last mem_send not yet accepted by the socket. A view
/// into nghttp2's frame buffer, valid until the next mem_send.
unsent: []const u8 = &.{},
/// The header block being decoded. HTTP/2 allows no other frame inside
/// HEADERS + CONTINUATION, so a connection has at most one. Fields point
/// into nghttp2 rcbufs held by `refs`, released at the end of the block.
head: Head = .{},
received_any: bool = false,
protocol_failure: bool = false,
local_failure: bool = false,
/// What the callbacks saw since the last `finish`.
facts: Env.Report = .{},

pub fn start(self: *H2Session, env: *const Env, wire: *Wire) Env.Report {
    self.env = env;
    var session: ?*c.nghttp2_session = null;
    if (c.nghttp2_session_client_new3(&session, self.env.callbacks, self, self.env.session_options, null) != 0)
        return self.finish(.drained, .local_failure);
    self.session = session;
    const settings = [_]c.nghttp2_settings_entry{
        .{ .settings_id = c.NGHTTP2_SETTINGS_ENABLE_PUSH, .value = 0 },
        .{ .settings_id = c.NGHTTP2_SETTINGS_INITIAL_WINDOW_SIZE, .value = http.stream_window_bytes },
        .{ .settings_id = c.NGHTTP2_SETTINGS_MAX_HEADER_LIST_SIZE, .value = http.max_field_block_bytes },
    };
    if (c.nghttp2_submit_settings(session, c.NGHTTP2_FLAG_NONE, &settings, settings.len) != 0)
        return self.finish(.drained, .local_failure);
    return self.send(wire);
}

pub fn receive(self: *H2Session, wire: *Wire) Env.Report {
    const buffer = &self.env.scratch.read_buffer;
    var total: usize = 0;
    while (total < http.read_allowance_bytes) {
        const bytes = switch (wire.readSome(buffer)) {
            .bytes => |count| buffer[0..count],
            .again => return self.finish(.drained, null),
            .closed => return self.finish(.drained, .connection_lost),
        };
        if (!self.received_any and wire.ssl == null) {
            self.received_any = true;
            // An HTTP/1 server answers the preface with a status line; an
            // HTTP/2 one starts with a SETTINGS frame, whose first byte is 0.
            if (std.mem.startsWith(u8, "HTTP/", bytes[0..@min(bytes.len, 5)])) {
                self.facts.learned = .http1;
                return self.finish(.drained, null);
            }
        }
        const decoded = c.nghttp2_session_mem_recv2(self.session, bytes.ptr, bytes.len);
        self.flush(null);
        if (decoded < 0) {
            self.violate();
            return self.finish(.drained, .protocol_error);
        }
        if (self.local_failure) return self.finish(.drained, .local_failure);
        total += bytes.len;
    }
    return self.finish(.capped, null);
}

pub fn send(self: *H2Session, wire: *Wire) Env.Report {
    if (self.local_failure) return self.finish(.drained, .local_failure);
    while (true) {
        if (self.unsent.len == 0) {
            var data: [*c]const u8 = undefined;
            const packed_len = c.nghttp2_session_mem_send2(self.session, &data);
            if (packed_len < 0) return self.finish(.drained, .protocol_error);
            if (packed_len == 0) break;
            self.unsent = data[0..@intCast(packed_len)];
        }
        switch (wire.writeSome(self.unsent)) {
            .bytes => |count| self.unsent = self.unsent[count..],
            .again => return self.finish(.drained, null),
            .closed => return self.finish(.drained, .connection_lost),
        }
    }
    if (c.nghttp2_session_want_read(self.session) == 0 and c.nghttp2_session_want_write(self.session) == 0)
        return self.finish(.drained, if (self.protocol_failure) .protocol_error else .connection_lost);
    return self.finish(.drained, null);
}

fn finish(self: *H2Session, outcome: Env.Outcome, failure: ?policy.Cause) Env.Report {
    var report = self.facts;
    self.facts = .{};
    report.outcome = outcome;
    report.failure = failure;
    return report;
}

pub fn ping(self: *H2Session) bool {
    return c.nghttp2_submit_ping(self.session, c.NGHTTP2_FLAG_NONE, null) == 0;
}

pub fn wantsWrite(self: *const H2Session) bool {
    return self.unsent.len > 0 or (self.session != null and c.nghttp2_session_want_write(self.session) != 0);
}

pub fn inFlight(self: *const H2Session) u32 {
    return self.in_flight;
}

pub fn maxStreams(self: *const H2Session) u32 {
    return self.peer_max_streams;
}

pub fn lostWith(self: *const H2Session, cause: policy.Cause) policy.Lost {
    return .{
        .cause = if (self.protocol_failure and cause == .connection_lost) .protocol_error else cause,
        .goaway_last_stream_id = self.goaway_last_stream_id,
    };
}

pub fn close(self: *H2Session, wire: *Wire, goaway: bool) void {
    if (self.session) |session| {
        if (goaway and self.unsent.len == 0 and c.nghttp2_session_terminate_session(session, c.NGHTTP2_NO_ERROR) == 0) {
            var data: [*c]const u8 = undefined;
            const packed_len = c.nghttp2_session_mem_send2(session, &data);
            const goaway_sent = packed_len > 0 and switch (wire.writeSome(data[0..@intCast(packed_len)])) {
                .bytes => |count| count == packed_len,
                .again, .closed => false,
            };
            if (goaway_sent) if (wire.ssl) |ssl| {
                _ = openssl.SSL_shutdown(ssl);
            };
        }
        c.nghttp2_session_del(session);
    }
    self.releaseHead();
    self.head.fields.deinit(self.env.allocator);
    self.head.refs.deinit(self.env.allocator);
}

pub const Head = struct {
    record: ?*Record = null,
    status: u16 = 0,
    bytes: usize = 0,
    fields: std.ArrayList(http.Field) = .empty,
    refs: std.ArrayList(*c.nghttp2_rcbuf) = .empty,
};

/// Latches that the peer broke the protocol, so a later loss reports protocol_error.
fn violate(self: *H2Session) void {
    self.protocol_failure = true;
}

fn sizeWindow(self: *H2Session) void {
    const carried: u64 = @min(self.peer_max_streams, self.env.stream_capacity);
    const window: i32 = @intCast(@min(@as(u64, http.stream_window_bytes) * @max(carried, 1), std.math.maxInt(i32)));
    self.check(c.nghttp2_session_set_local_window_size(self.session, c.NGHTTP2_FLAG_NONE, 0, window));
}

pub fn submit(self: *H2Session, record: *Record, origin: *const Origin, path: []const u8) ?i32 {
    var nva: [http.max_fields + 6]c.nghttp2_nv = undefined;
    const borrowed: u8 = c.NGHTTP2_NV_FLAG_NO_COPY_NAME | c.NGHTTP2_NV_FLAG_NO_COPY_VALUE;
    nva[0] = nv(":method", if (record.flags.get) "GET" else "POST", borrowed);
    nva[1] = nv(":scheme", switch (origin.scheme) {
        .http => "http",
        .https => "https",
    }, borrowed);
    nva[2] = nv(":authority", origin.authority, borrowed);
    nva[3] = nv(":path", path, borrowed);
    var count: usize = 4;
    var length_text: [20]u8 = undefined;
    // A GET has no content, so it sends no length (RFC 9110 8.6). nghttp2
    // copies this value at submit.
    if (!record.flags.get) {
        nva[count] = nv("content-length", std.fmt.bufPrint(&length_text, "{d}", .{record.body_length}) catch unreachable, c.NGHTTP2_NV_FLAG_NO_COPY_NAME);
        count += 1;
    }
    // No content coding is decoded here, so none is accepted (RFC 9110
    // 12.5.3: a request without accept-encoding accepts any).
    nva[count] = nv("accept-encoding", "identity", borrowed);
    count += 1;
    var entries = record.fieldEntries();
    while (entries.next()) |entry| : (count += 1) {
        nva[count] = nv(entry.name, entry.value, borrowed | if (entry.sensitive) @as(u8, c.NGHTTP2_NV_FLAG_NO_INDEX) else 0);
    }
    const provider: c.nghttp2_data_provider2 = .{ .source = .{ .ptr = record }, .read_callback = readBody };
    const stream_id = c.nghttp2_submit_request2(
        self.session,
        null,
        &nva,
        count,
        if (record.body_length > 0) &provider else null,
        record,
    );
    if (stream_id <= 0) return null;
    self.in_flight += 1;
    return stream_id;
}

fn nv(name: []const u8, value: []const u8, flags: u8) c.nghttp2_nv {
    return .{
        .name = @constCast(name.ptr),
        .value = @constCast(value.ptr),
        .namelen = name.len,
        .valuelen = value.len,
        .flags = flags,
    };
}

pub fn detach(self: *H2Session, record: *Record) Env.Report {
    const stream_id = record.route.open.stream_id;
    if (stream_id != self.closing_stream_id) {
        self.check(c.nghttp2_submit_rst_stream(self.session, c.NGHTTP2_FLAG_NONE, stream_id, c.NGHTTP2_CANCEL));
    }
    _ = c.nghttp2_session_set_stream_user_data(self.session, stream_id, null);
    if (self.head.record == record) self.head.record = null;
    return .{};
}

pub fn endOpen(self: *H2Session, record: *Record, cause: policy.Cause) void {
    _ = self.detach(record);
    self.settle(record, .{ .end = cause });
}

fn settle(self: *H2Session, record: *Record, outcome: policy.Settle) void {
    const port = self.env.streams;
    port.settle(port.context, record, outcome);
}

pub fn consume(self: *H2Session, stream_id: i32, bytes: usize) void {
    self.check(c.nghttp2_session_consume(self.session, stream_id, bytes));
}

pub fn consumeConnection(self: *H2Session, bytes: usize) void {
    self.check(c.nghttp2_session_consume_connection(self.session, bytes));
}

fn flush(self: *H2Session, only: ?*Record) void {
    const scratch = self.env.scratch;
    defer if (only == null) {
        scratch.chunk_count = 0;
    };
    const chunks = scratch.chunks[0..scratch.chunk_count];
    for (chunks, 0..) |*first, first_index| {
        const record = first.record orelse continue;
        if (only != null and only != record) continue;
        var total: usize = 0;
        var iovec_count: usize = 0;
        for (chunks[first_index..]) |*chunk| {
            if (chunk.record != record) continue;
            scratch.iovecs[iovec_count] = .{ .base = chunk.bytes.ptr, .len = chunk.bytes.len };
            iovec_count += 1;
            total += chunk.bytes.len;
            chunk.record = null;
        }
        const stream_id = record.route.open.stream_id;
        if (record.state != .open) {
            self.consume(stream_id, total);
            continue;
        }
        const streams_port = self.env.streams;
        if (streams_port.deliver(streams_port.context, record, scratch.iovecs[0..iovec_count], total)) |cause| {
            self.consumeConnection(total);
            self.endOpen(record, cause);
            continue;
        }
        self.consume(stream_id, total);
    }
}

fn gather(self: *H2Session, record: *Record, bytes: []const u8) void {
    const scratch = self.env.scratch;
    if (scratch.chunk_count == Env.Scratch.max_chunks) self.flush(null);
    scratch.chunks[scratch.chunk_count] = .{ .record = record, .bytes = bytes };
    scratch.chunk_count += 1;
}

fn check(self: *H2Session, result: c_int) void {
    if (result != 0) self.local_failure = true;
}

fn releaseHead(self: *H2Session) void {
    for (self.head.refs.items) |ref| c.nghttp2_rcbuf_decref(ref);
    self.head.refs.clearRetainingCapacity();
    self.head.fields.clearRetainingCapacity();
    self.head.record = null;
}

pub fn setCallbacks(callbacks: *c.nghttp2_session_callbacks) void {
    c.nghttp2_session_callbacks_set_before_frame_send_callback(callbacks, beforeFrameSend);
    c.nghttp2_session_callbacks_set_on_frame_send_callback(callbacks, onFrameSend);
    c.nghttp2_session_callbacks_set_on_begin_headers_callback(callbacks, onBeginHeaders);
    c.nghttp2_session_callbacks_set_on_header_callback2(callbacks, onHeader);
    c.nghttp2_session_callbacks_set_on_frame_recv_callback(callbacks, onFrameRecv);
    c.nghttp2_session_callbacks_set_on_invalid_frame_recv_callback(callbacks, onInvalidFrameRecv);
    c.nghttp2_session_callbacks_set_on_data_chunk_recv_callback(callbacks, onDataChunk);
    c.nghttp2_session_callbacks_set_on_stream_close_callback(callbacks, onStreamClose);
}

fn of(user_data: ?*anyopaque) *H2Session {
    return @ptrCast(@alignCast(user_data.?));
}

fn recordOf(self: *H2Session, stream_id: i32) ?*Record {
    return @ptrCast(@alignCast(c.nghttp2_session_get_stream_user_data(self.session, stream_id)));
}

fn beforeFrameSend(_: ?*c.nghttp2_session, frame: [*c]const c.nghttp2_frame, user_data: ?*anyopaque) callconv(.c) c_int {
    const self = of(user_data);
    if (frame.*.hd.type != c.NGHTTP2_HEADERS) return 0;
    const record = self.recordOf(frame.*.hd.stream_id) orelse return 0;
    _ = record.apply(.request_sent);
    return 0;
}

fn onFrameSend(_: ?*c.nghttp2_session, frame: [*c]const c.nghttp2_frame, user_data: ?*anyopaque) callconv(.c) c_int {
    const self = of(user_data);
    switch (frame.*.hd.type) {
        c.NGHTTP2_HEADERS, c.NGHTTP2_DATA => {
            if (frame.*.hd.flags & c.NGHTTP2_FLAG_END_STREAM == 0) return 0;
            const record = self.recordOf(frame.*.hd.stream_id) orelse return 0;
            if (record.apply(.body_done).retire_body) self.retireBody(record);
        },
        c.NGHTTP2_GOAWAY => if (frame.*.goaway.error_code != c.NGHTTP2_NO_ERROR) self.violate(),
        else => {},
    }
    return 0;
}

fn responseStarted(self: *H2Session, record: *Record) void {
    const effect = record.apply(.response_started);
    if (!effect.changed) return;
    record.releaseFields(self.env.allocator);
    if (effect.retire_body) self.retireBody(record);
}

fn retireBody(self: *H2Session, record: *Record) void {
    const streams_port = self.env.streams;
    streams_port.retireBody(streams_port.context, record);
}

fn onBeginHeaders(_: ?*c.nghttp2_session, frame: [*c]const c.nghttp2_frame, user_data: ?*anyopaque) callconv(.c) c_int {
    const self = of(user_data);
    self.releaseHead();
    if (frame.*.hd.type != c.NGHTTP2_HEADERS) return 0;
    const record = self.recordOf(frame.*.hd.stream_id) orelse return 0;
    self.responseStarted(record);
    self.head.record = record;
    self.head.status = 0;
    self.head.bytes = 0;
    return 0;
}

fn onHeader(
    _: ?*c.nghttp2_session,
    _: [*c]const c.nghttp2_frame,
    name_buffer: ?*c.nghttp2_rcbuf,
    value_buffer: ?*c.nghttp2_rcbuf,
    _: u8,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    const self = of(user_data);
    const record = self.head.record orelse return 0;
    const name = bytesOf(name_buffer.?);
    const value = bytesOf(value_buffer.?);
    if (std.mem.eql(u8, name, ":status")) {
        self.head.status = http1.Parser.parseStatusCode(value) orelse {
            self.rejectHead(record);
            return 0;
        };
        return 0;
    }
    if (name.len > 0 and name[0] == ':') return 0;
    self.head.bytes += name.len + value.len;
    const allocator = self.env.allocator;
    if (self.head.bytes > http.max_field_block_bytes) {
        self.releaseHead();
        self.endOpen(record, .rejected_headers);
        return 0;
    }
    self.head.fields.ensureUnusedCapacity(allocator, 1) catch return self.headFailed(record);
    self.head.refs.ensureUnusedCapacity(allocator, 2) catch return self.headFailed(record);
    c.nghttp2_rcbuf_incref(name_buffer);
    c.nghttp2_rcbuf_incref(value_buffer);
    self.head.refs.appendAssumeCapacity(name_buffer.?);
    self.head.refs.appendAssumeCapacity(value_buffer.?);
    self.head.fields.appendAssumeCapacity(.{ .name = name, .value = value });
    return 0;
}

fn headFailed(self: *H2Session, record: *Record) c_int {
    self.releaseHead();
    self.endOpen(record, .local_failure);
    return 0;
}

fn bytesOf(buffer: *c.nghttp2_rcbuf) []const u8 {
    const vec = c.nghttp2_rcbuf_get_buf(buffer);
    return vec.base[0..vec.len];
}

fn onInvalidFrameRecv(_: ?*c.nghttp2_session, frame: [*c]const c.nghttp2_frame, code: c_int, user_data: ?*anyopaque) callconv(.c) c_int {
    if (frame.*.hd.type != c.NGHTTP2_HEADERS) return 0;
    if (code != c.NGHTTP2_ERR_HTTP_HEADER and code != c.NGHTTP2_ERR_HTTP_MESSAGING) return 0;
    const self = of(user_data);
    const record = self.head.record orelse return 0;
    if (record.route.open.stream_id != frame.*.hd.stream_id or record.flags.final_seen) return 0;
    // nghttp2 already queued its protocol reset and ignores another reset on this stream.
    self.rejectHead(record);
    return 0;
}

fn rejectHead(self: *H2Session, record: *Record) void {
    self.releaseHead();
    self.endOpen(record, .protocol_error);
}

fn onFrameRecv(_: ?*c.nghttp2_session, frame: [*c]const c.nghttp2_frame, user_data: ?*anyopaque) callconv(.c) c_int {
    const self = of(user_data);
    switch (frame.*.hd.type) {
        c.NGHTTP2_SETTINGS => {
            if (frame.*.hd.flags & c.NGHTTP2_FLAG_ACK != 0) return 0;
            self.peer_max_streams = c.nghttp2_session_get_remote_settings(self.session, c.NGHTTP2_SETTINGS_MAX_CONCURRENT_STREAMS);
            self.facts.learned = .{ .h2 = self.peer_max_streams };
            self.sizeWindow();
        },
        c.NGHTTP2_GOAWAY => {
            // nghttp2 closes the streams above `last_stream_id` as
            // REFUSED_STREAM; those at or below it run to their end.
            self.facts.drain = true;
            self.goaway_last_stream_id = @intCast(frame.*.goaway.last_stream_id);
            if (frame.*.goaway.error_code != c.NGHTTP2_NO_ERROR) self.violate();
        },
        c.NGHTTP2_HEADERS => {
            const record = self.recordOf(frame.*.hd.stream_id) orelse return 0;
            if (frame.*.hd.flags & c.NGHTTP2_FLAG_END_STREAM != 0) _ = record.apply(.end_stream);
            if (self.head.record == record) self.emitHead(record);
        },
        c.NGHTTP2_DATA => {
            const record = self.recordOf(frame.*.hd.stream_id) orelse return 0;
            if (frame.*.hd.flags & c.NGHTTP2_FLAG_END_STREAM != 0) _ = record.apply(.end_stream);
        },
        else => {},
    }
    return 0;
}

fn emitHead(self: *H2Session, record: *Record) void {
    const status = self.head.status;
    if (status == 0 and !record.flags.final_seen) {
        self.rejectHead(record);
        return;
    }
    defer self.releaseHead();
    const kind = record.apply(.{ .status = status }).head.?;
    const streams_port = self.env.streams;
    const refused = streams_port.head(streams_port.context, record, .{
        .kind = kind,
        .status = if (kind == .trailers) 0 else status,
        .fields = self.head.fields.items,
    });
    if (refused) |cause| self.endOpen(record, cause);
}

fn onDataChunk(_: ?*c.nghttp2_session, _: u8, stream_id: i32, data: [*c]const u8, length: usize, user_data: ?*anyopaque) callconv(.c) c_int {
    const self = of(user_data);
    const record = self.recordOf(stream_id) orelse {
        self.consume(stream_id, length);
        return 0;
    };
    self.responseStarted(record);
    self.gather(record, data[0..length]);
    return 0;
}

fn onStreamClose(_: ?*c.nghttp2_session, stream_id: i32, error_code: u32, user_data: ?*anyopaque) callconv(.c) c_int {
    const self = of(user_data);
    self.in_flight -= 1;
    const closing = self.recordOf(stream_id) orelse return 0;
    self.closing_stream_id = stream_id;
    defer self.closing_stream_id = 0;
    self.flush(closing);
    const record = self.recordOf(stream_id) orelse return 0;
    _ = c.nghttp2_session_set_stream_user_data(self.session, stream_id, null);
    if (self.head.record == record) self.releaseHead();
    self.settle(record, policy.streamClosed(@fromBackingInt(@intCast(error_code)), record.facts()));
    return 0;
}

fn readBody(
    session: ?*c.nghttp2_session,
    stream_id: i32,
    buffer: [*c]u8,
    length: usize,
    data_flags: [*c]u32,
    source: [*c]c.nghttp2_data_source,
    _: ?*anyopaque,
) callconv(.c) c.nghttp2_ssize {
    const record: *Record = @ptrCast(@alignCast(source.*.ptr.?));
    if (c.nghttp2_session_get_stream_user_data(session, stream_id) != @as(?*anyopaque, record)) return c.NGHTTP2_ERR_DEFERRED;
    const wanted: usize = @intCast(@min(length, record.body_length - record.body_offset));
    if (record.flags.body_is_bytes) {
        const bytes: [*]const u8 = @ptrFromInt(record.body_source);
        @memcpy(buffer[0..wanted], bytes[@intCast(record.body_offset)..][0..wanted]);
    } else {
        var filled: usize = 0;
        while (filled < wanted) {
            const read = std.c.pread(@intCast(record.body_source), buffer + filled, wanted - filled, @intCast(record.body_offset + filled));
            if (read < 0 and std.posix.errno(read) == .INTR) continue;
            if (read <= 0) {
                _ = record.apply(.body_failed);
                return c.NGHTTP2_ERR_TEMPORAL_CALLBACK_FAILURE;
            }
            filled += @intCast(read);
        }
    }
    _ = record.apply(.{ .body_advanced = wanted });
    if (record.body_offset == record.body_length) data_flags.* |= c.NGHTTP2_DATA_FLAG_EOF;
    return @intCast(wanted);
}
