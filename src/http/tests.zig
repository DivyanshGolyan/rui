const std = @import("std");
const http = @import("http.zig");
const Peer = @import("testing/Peer.zig");
const Proxy = @import("testing/Proxy.zig");
const Engine = @import("Engine.zig");
const test_poll = @import("test_poll");
const Connection = @import("Connection.zig");
const Resolver = @import("Resolver.zig");
const c = @import("h2_c");
const tls_client = @import("tls_client");
const os = @import("os");
const openssl = tls_client.c;

const ns_per_ms = std.time.ns_per_ms;

const Receiver = struct {
    heads: u32 = 0,
    interims: u32 = 0,
    trailers: u32 = 0,
    bodies: u32 = 0,
    retired: u32 = 0,
    content_type_seen: bool = false,
    refuse_heads: bool = false,

    pub fn observe(self: *Receiver, _: *http.Stream, event: http.Event) http.Verdict {
        switch (event) {
            .head => |head| {
                switch (head.kind) {
                    .interim => self.interims += 1,
                    .final => self.heads += 1,
                    .trailers => self.trailers += 1,
                }
                for (head.fields) |field| {
                    if (std.mem.eql(u8, field.name, "content-type")) self.content_type_seen = true;
                }
                if (self.refuse_heads) return .refuse;
            },
            .body => self.bodies += 1,
            .body_retired => self.retired += 1,
        }
        return .accept;
    }
};

const Harness = struct {
    client: http.Client,
    peer: *Peer,
    receiver: Receiver,
    endpoint: http.Endpoint,
    limit_ns: u64,

    const Config = struct {
        peer: Peer.Options = .{},
        capacity: u32 = 8,
        inactivity_ns: u64 = 10 * std.time.ns_per_s,
        liveness: http.Liveness = .{},
        connect_timeout_ns: u64 = 5 * std.time.ns_per_s,
        url: ?[]const u8 = null,
        trust: ?http.Trust = null,
        io: std.Io = std.testing.io,
        cleartext: http.Cleartext = .h2_prior_knowledge,
        http1_reuse: bool = true,
    };

    fn create(config: Config) !*Harness {
        const allocator = std.testing.allocator;
        const self = try allocator.create(Harness);
        errdefer allocator.destroy(self);
        self.peer = try Peer.start(allocator, config.peer);
        errdefer self.peer.stop();
        self.receiver = .{};
        self.limit_ns = @max(5 * std.time.ns_per_s, config.connect_timeout_ns + std.time.ns_per_s);
        try self.client.init(allocator, config.io, .{
            .stream_capacity = config.capacity,
            .inactivity_ns = config.inactivity_ns,
            .connect_timeout_ns = config.connect_timeout_ns,
            .liveness = config.liveness,
            .trust = config.trust orelse if (config.peer.tls == .none) .system else .{ .ca_file = self.peer.caPath() },
            .cleartext = config.cleartext,
            .http1_reuse = config.http1_reuse,
        });
        errdefer self.client.deinit();
        self.endpoint = try self.client.addEndpoint(config.url orelse self.peer.url());
        return self;
    }

    fn destroy(self: *Harness) void {
        self.client.deinit();
        self.peer.stop();
        std.testing.allocator.destroy(self);
    }

    fn launch(self: *Harness, stream: *http.Stream, request: http.Request) !void {
        try self.client.prepare(stream, request);
        self.client.launch(stream);
    }

    fn step(self: *Harness) !void {
        try self.client.drive(&self.receiver);
        try self.peer.pump();
        try self.client.drive(&self.receiver);
        try self.client.wait(1);
    }

    fn runUntil(self: *Harness, context: anytype, comptime done: fn (*Harness, @TypeOf(context)) bool) !void {
        const start = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
        while (!done(self, context)) {
            if (std.Io.Clock.awake.now(std.testing.io).nanoseconds - start > self.limit_ns) {
                std.debug.print("timed out: finished={d} peer_streams={d} peer_conns={d}\n", .{ self.client.finishedCount(), self.peer.streams.items.len, self.peer.seen.connections });
                return error.Timeout;
            }
            try self.step();
        }
    }

    fn runUntilFinished(self: *Harness, count: usize) !void {
        try self.runUntil(count, struct {
            fn done(harness: *Harness, wanted: usize) bool {
                return harness.client.finishedCount() >= wanted;
            }
        }.done);
    }

    fn runUntilPeerStreams(self: *Harness, count: usize) !void {
        try self.runUntil(count, struct {
            fn done(harness: *Harness, wanted: usize) bool {
                return harness.peer.streams.items.len >= wanted;
            }
        }.done);
    }

    fn runFor(self: *Harness, ns: u64) !void {
        const start = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
        while (std.Io.Clock.awake.now(std.testing.io).nanoseconds - start < ns) try self.step();
    }

    fn collect(self: *Harness, stream: *http.Stream) !http.End {
        try std.testing.expectEqual(stream, self.client.nextFinished().?);
        return stream.end().?;
    }
};

fn bytesRequest(endpoint: http.Endpoint, body: []const u8, sink: []u8) http.Request {
    return .{ .endpoint = endpoint, .fields = &.{}, .body = .{ .bytes = body }, .sink = .{ .buffer = sink } };
}

fn hold(_: *Peer, _: *Peer.Stream) void {}

test "HTTP/2 submission waits for the final DATA frame to drain without waiting for a response" {
    var faults: @import("testing/Faults.zig") = .init(1, .{ .short = 0, .again = 100, .cut = 0 });
    const harness = try Harness.create(.{ .peer = .{ .on_request = hold } });
    defer harness.destroy();
    http.test_access.engineOf(&harness.client).env.faults = &faults;
    var stream: http.Stream = .idle;
    var sink: [8]u8 = undefined;
    try harness.launch(&stream, bytesRequest(harness.endpoint, "call", &sink));
    defer harness.client.cancel(&stream);
    try harness.runUntil(&stream, struct {
        fn buffered(_: *Harness, request: *http.Stream) bool {
            const record = http.test_access.recordOf(request);
            return record.body_offset == record.body_length;
        }
    }.buffered);
    try std.testing.expect(stream.requestSent());
    try std.testing.expect(!stream.requestSubmitted());
    faults.rates.again = 0;
    try harness.runUntil({}, struct {
        fn complete(h: *Harness, _: void) bool {
            return h.peer.streams.items.len != 0 and h.peer.streams.items[0].complete;
        }
    }.complete);
    try std.testing.expect(stream.requestSubmitted());
    try std.testing.expectEqual(null, stream.end());
}

test "a request and its response round trip" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [64]u8 = undefined;
    try harness.launch(&stream, .{
        .endpoint = harness.endpoint,
        .fields = &.{
            .{ .name = "authorization", .value = "Bearer secret", .sensitive = true },
            .{ .name = "accept", .value = "text/event-stream" },
        },
        .body = .{ .bytes = "{\"input\":1}" },
        .sink = .{ .buffer = &sink },
    });
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&stream));
    try std.testing.expectEqual(@as(?u16, 200), stream.status());
    try std.testing.expectEqualStrings("ok", sink[0..@intCast(stream.responseLength())]);
    try std.testing.expect(stream.openedConnection());
    try std.testing.expectEqual(@as(u32, 1), harness.receiver.heads);
    try std.testing.expect(harness.receiver.content_type_seen);
    try std.testing.expectEqual(@as(u32, 1), harness.receiver.retired);
    const seen = harness.peer.streams.items[0];
    try std.testing.expectEqualStrings("POST", seen.method.items);
    try std.testing.expectEqualStrings("/v1/responses", seen.path.items);
    try std.testing.expectEqualStrings("11", seen.content_length.items);
    try std.testing.expectEqualStrings("Bearer secret", seen.authorization.items);
    try std.testing.expectEqualStrings("{\"input\":1}", seen.body.items);
    try std.testing.expectEqual(@as(?*http.Stream, null), harness.client.nextFinished());
    stream.deinit();
}

test "a GET sends no body and no length, and a GET with a body is refused" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [8]u8 = undefined;
    var refused = bytesRequest(harness.endpoint, "x", &sink);
    refused.method = .get;
    try std.testing.expectError(error.InvalidRequest, harness.client.prepare(&stream, refused));
    var request = bytesRequest(harness.endpoint, "", &sink);
    request.method = .get;
    try harness.launch(&stream, request);
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&stream));
    try std.testing.expectEqualStrings("ok", sink[0..@intCast(stream.responseLength())]);
    stream.deinit();
    const seen = harness.peer.streams.items[0];
    try std.testing.expectEqualStrings("GET", seen.method.items);
    try std.testing.expectEqualStrings("", seen.content_length.items);
    try std.testing.expectEqualStrings("", seen.body.items);
}

test "requests accept only identity, and the peer is told the header limit" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [8]u8 = undefined;
    try harness.launch(&stream, bytesRequest(harness.endpoint, "x", &sink));
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&stream));
    stream.deinit();
    try std.testing.expectEqualStrings("identity", harness.peer.streams.items[0].accept_encoding.items);
    const session = harness.peer.connections.items[0].session;
    try std.testing.expectEqual(@as(u32, http.max_field_block_bytes), c.nghttp2_session_get_remote_settings(session, c.NGHTTP2_SETTINGS_MAX_HEADER_LIST_SIZE));
}

test "a response in any content coding but identity is refused at its head" {
    for ([_]struct { coding: []const u8, cause: http.Cause }{
        .{ .coding = "gzip", .cause = .encoded_response },
        .{ .coding = "identity, br", .cause = .encoded_response },
        .{ .coding = "Identity", .cause = .complete },
        .{ .coding = "identity, identity", .cause = .complete },
    }) |case| {
        const harness = try Harness.create(.{ .peer = .{ .content_encoding = case.coding } });
        defer harness.destroy();
        var stream: http.Stream = .idle;
        var sink: [8]u8 = undefined;
        try harness.launch(&stream, bytesRequest(harness.endpoint, "x", &sink));
        try harness.runUntilFinished(1);
        try std.testing.expectEqual(http.End{ .cause = case.cause, .request_sent = true }, try harness.collect(&stream));
        try std.testing.expectEqual(@as(u32, if (case.cause == .complete) 1 else 0), harness.receiver.heads);
        try std.testing.expectEqual(@as(u64, if (case.cause == .complete) 2 else 0), stream.responseLength());
        stream.deinit();
    }
}

test "a borrowed field is sent from the caller's bytes and a copied one from prepare's copy" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var borrowed_stream: http.Stream = .idle;
    var copied_stream: http.Stream = .idle;
    var sinks: [2][64]u8 = undefined;
    var shared = "Bearer first".*;
    var own = "Bearer first".*;
    try harness.launch(&borrowed_stream, .{
        .endpoint = harness.endpoint,
        .fields = &.{.{ .name = "authorization", .value = &shared, .sensitive = true, .borrowed = true }},
        .body = .{ .bytes = "x" },
        .sink = .{ .buffer = &sinks[0] },
    });
    try harness.launch(&copied_stream, .{
        .endpoint = harness.endpoint,
        .fields = &.{.{ .name = "authorization", .value = &own, .sensitive = true }},
        .body = .{ .bytes = "x" },
        .sink = .{ .buffer = &sinks[1] },
    });
    shared = "Bearer later".*;
    own = "Bearer later".*;
    try harness.runUntilFinished(2);
    for (0..2) |_| try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, harness.client.nextFinished().?.end().?);
    try std.testing.expectEqualStrings("Bearer later", harness.peer.streams.items[0].authorization.items);
    try std.testing.expectEqualStrings("Bearer first", harness.peer.streams.items[1].authorization.items);
    borrowed_stream.deinit();
    copied_stream.deinit();
}

test "request bodies come from a file and responses go to one" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const body_file = try tmp.dir.createFile(io, "body", .{ .read = true });
    defer body_file.close(io);
    const sink_file = try tmp.dir.createFile(io, "sink", .{ .read = true });
    defer sink_file.close(io);
    var body: [40 * 1024]u8 = undefined;
    for (&body, 0..) |*byte, index| byte.* = @truncate(index * 7);
    try body_file.writePositionalAll(io, &body, 0);

    var response: [256 * 1024]u8 = undefined;
    for (&response, 0..) |*byte, index| byte.* = @truncate(index * 13);
    const Respond = struct {
        var bytes: []const u8 = &.{};
        fn handle(peer: *Peer, stream: *Peer.Stream) void {
            peer.respond(stream, 200, bytes);
        }
    };
    Respond.bytes = &response;
    const harness = try Harness.create(.{ .peer = .{ .on_request = Respond.handle } });
    defer harness.destroy();
    var stream: http.Stream = .idle;
    try harness.launch(&stream, .{
        .endpoint = harness.endpoint,
        .fields = &.{},
        .body = .{ .file = .{ .handle = body_file.handle, .length = body.len } },
        .sink = .{ .file = sink_file.handle },
    });
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&stream));
    try std.testing.expectEqualSlices(u8, &body, harness.peer.streams.items[0].body.items);
    try std.testing.expectEqual(@as(u64, response.len), stream.responseLength());
    var written: [256 * 1024]u8 = undefined;
    try std.testing.expectEqual(written.len, try sink_file.readPositionalAll(io, &written, 0));
    try std.testing.expectEqualSlices(u8, &response, &written);
    try std.testing.expect(harness.peer.seen.max_stream_window <= http.stream_window_bytes);
    stream.deinit();
}

fn waitForLimit(harness: *Harness, index: usize, limit: u32) !void {
    const Settings = struct {
        index: usize,
        limit: u32,

        fn acknowledged(h: *Harness, expected: @This()) bool {
            if (h.peer.connections.items.len <= expected.index) return false;
            const session = h.peer.connections.items[expected.index].session orelse return false;
            return c.nghttp2_session_get_local_settings(session, c.NGHTTP2_SETTINGS_MAX_CONCURRENT_STREAMS) == expected.limit;
        }
    };
    try harness.runUntil(Settings{ .index = index, .limit = limit }, Settings.acknowledged);
}

fn setLimit(harness: *Harness, index: usize, limit: u32) !void {
    const session = harness.peer.connections.items[index].session;
    const settings = [_]c.nghttp2_settings_entry{.{ .settings_id = c.NGHTTP2_SETTINGS_MAX_CONCURRENT_STREAMS, .value = limit }};
    try std.testing.expectEqual(@as(c_int, 0), c.nghttp2_submit_settings(session, 0, &settings, settings.len));
    try waitForLimit(harness, index, limit);
}

fn wakesImmediately(armed: http.Client.Armed) !bool {
    return armed.timeout_ms == 0 or try std.posix.poll(armed.pollfds, 0) != 0;
}

fn driveThroughIdleDeadline(harness: *Harness) !void {
    for (harness.peer.connections.items) |connection| if (!connection.closed) try Peer.awaitSocketDelivery(connection.socket);
    try harness.client.drive(&harness.receiver);
    const waiting = harness.client.armWait(std.math.maxInt(u32));
    if (try wakesImmediately(waiting)) {
        std.debug.print("idle deadline: the client was not waiting, it still had socket work\n", .{});
        return error.ClientNotWaiting;
    }
    const elapsed = @as(u64, waiting.timeout_ms) * ns_per_ms;
    try std.testing.expectEqual(std.time.ns_per_s, elapsed);
    TestClock.advance(elapsed);
    try harness.client.drive(&harness.receiver);

    const next = harness.client.armWait(std.math.maxInt(u32));
    if (try wakesImmediately(next)) {
        try next.block();
        try harness.client.drive(&harness.receiver);
    }
}

test "a zero stream limit delays requests only while the peer can raise it" {
    for (std.enums.values(enum { raise, close, retire, idle })) |action| {
        const harness = try Harness.create(.{
            .peer = .{ .max_concurrent_streams = 0 },
            .io = TestClock.start(),
            .liveness = .{ .idle_close_ns = std.time.ns_per_s },
        });
        defer harness.destroy();
        var stream: http.Stream = .idle;
        var sink: [8]u8 = undefined;
        try harness.launch(&stream, bytesRequest(harness.endpoint, "queued", &sink));
        defer harness.client.cancel(&stream);
        try waitForLimit(harness, 0, 0);
        try std.testing.expectEqual(@as(u32, 1), harness.peer.seen.connections);
        try std.testing.expectEqual(@as(usize, 0), harness.peer.streams.items.len);
        try std.testing.expect(!stream.requestSent());

        harness.peer.options.max_concurrent_streams = 1;
        switch (action) {
            .raise => try setLimit(harness, 0, 1),
            .close => harness.peer.closeConnection(harness.peer.connections.items[0]),
            .retire => harness.client.retireConnections(harness.endpoint),
            .idle => {
                try driveThroughIdleDeadline(harness);
                try std.testing.expect(harness.client.hasConnections());
            },
        }
        try harness.runUntilFinished(1);
        try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&stream));
        var later: http.Stream = .idle;
        try harness.launch(&later, bytesRequest(harness.endpoint, "later", &sink));
        defer harness.client.cancel(&later);
        try harness.runUntilFinished(1);
        try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&later));
        try std.testing.expectEqual(@as(u32, if (action == .raise) 1 else 2), harness.peer.seen.connections);
        try std.testing.expectEqual(@as(usize, 2), harness.peer.streams.items.len);
    }
}

test "one silent peer at zero still blocks new dials for its origin until it drains" {
    const harness = try Harness.create(.{
        .peer = .{ .max_concurrent_streams = 1, .on_request = hold },
        .io = TestClock.start(),
        .liveness = .{ .idle_close_ns = std.time.ns_per_s },
    });
    defer harness.destroy();
    const peer = harness.peer;
    var url: [128]u8 = undefined;
    const same = try harness.client.addEndpoint(try std.fmt.bufPrint(&url, "{s}/next", .{peer.url()}));
    const other = try harness.client.addEndpoint(try std.fmt.bufPrint(&url, "http://localhost:{d}/other", .{peer.port}));
    var streams: [5]http.Stream = @splat(.idle);
    var sinks: [streams.len][8]u8 = undefined;
    for (0..2) |i| try harness.launch(&streams[i], bytesRequest(harness.endpoint, "held", &sinks[i]));
    try harness.runUntilPeerStreams(2);
    try setLimit(harness, 0, 0);
    try setLimit(harness, 1, 0);
    const first = peer.streams.items[0];
    const second = peer.streams.items[1];
    try harness.launch(&streams[2], bytesRequest(harness.endpoint, "queued", &sinks[2]));
    try harness.launch(&streams[3], bytesRequest(same, "queued", &sinks[3]));
    defer for (streams[0..4]) |*stream| harness.client.cancel(stream);
    peer.respond(second, 200, "ok");
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(.complete, (try harness.collect(&streams[1])).cause);
    try driveThroughIdleDeadline(harness);
    try std.testing.expect(!try wakesImmediately(harness.client.armWait(std.math.maxInt(u32))));

    peer.options.max_concurrent_streams = 2;
    try harness.launch(&streams[4], bytesRequest(other, "other", &sinks[4]));
    defer harness.client.cancel(&streams[4]);
    try harness.runUntilPeerStreams(3);
    try std.testing.expect(second.connection.closed);
    try std.testing.expectEqualStrings("/other", peer.streams.items[2].path.items);
    try std.testing.expectEqual(@as(u32, 3), peer.seen.connections);
    try std.testing.expect(!streams[2].requestSent() and !streams[3].requestSent());

    peer.goaway(first.connection, first.id, 0);
    try harness.runUntilPeerStreams(5);
    try std.testing.expectEqual(@as(u32, 4), peer.seen.connections);
    try std.testing.expectEqualStrings("/v1/responses", peer.streams.items[3].path.items);
    try std.testing.expectEqualStrings("/v1/responses/next", peer.streams.items[4].path.items);
    try std.testing.expectEqual(peer.connections.items[3], peer.streams.items[3].connection);
    try std.testing.expectEqual(peer.connections.items[3], peer.streams.items[4].connection);
    for (peer.streams.items) |stream| if (stream != second) peer.respond(stream, 200, "ok");
    try harness.runUntilFinished(4);
    while (harness.client.nextFinished()) |stream| try std.testing.expectEqual(.complete, stream.end().?.cause);
}

test "requests return to the first connection with room even when a later one has room" {
    const harness = try Harness.create(.{ .peer = .{ .max_concurrent_streams = 2, .on_request = hold } });
    defer harness.destroy();
    var streams: [5]http.Stream = @splat(.idle);
    var sinks: [streams.len][8]u8 = undefined;
    for (streams[0..3], sinks[0..3]) |*stream, *sink| try harness.launch(stream, bytesRequest(harness.endpoint, "x", sink));
    defer for (streams[0..3]) |*stream| harness.client.cancel(stream);
    try harness.runUntilPeerStreams(3);
    const first = harness.peer.streams.items[0];
    try std.testing.expectEqual(first.connection, harness.peer.streams.items[1].connection);
    try std.testing.expect(first.connection != harness.peer.streams.items[2].connection);
    harness.peer.respond(first, 200, "ok");
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(.complete, (try harness.collect(&streams[0])).cause);

    try harness.launch(&streams[3], bytesRequest(harness.endpoint, "next", &sinks[3]));
    defer harness.client.cancel(&streams[3]);
    try harness.runUntilPeerStreams(4);
    try std.testing.expectEqual(first.connection, harness.peer.streams.items[3].connection);

    try setLimit(harness, 0, 0);
    try harness.launch(&streams[4], bytesRequest(harness.endpoint, "last", &sinks[4]));
    defer harness.client.cancel(&streams[4]);
    try harness.runUntilPeerStreams(5);
    try std.testing.expectEqual(harness.peer.streams.items[2].connection, harness.peer.streams.items[4].connection);
    try std.testing.expectEqual(@as(u32, 2), harness.peer.seen.connections);
    for (harness.peer.streams.items[1..]) |stream| harness.peer.respond(stream, 200, "ok");
    try harness.runUntilFinished(4);
    while (harness.client.nextFinished()) |stream| try std.testing.expectEqual(.complete, stream.end().?.cause);
}

test "a peer allowing one stream gets one connection per stream" {
    const harness = try Harness.create(.{ .peer = .{ .max_concurrent_streams = 1, .on_request = hold } });
    defer harness.destroy();
    var streams: [3]http.Stream = @splat(.idle);
    var sinks: [3][8]u8 = undefined;
    for (&streams, &sinks) |*stream, *sink| try harness.launch(stream, bytesRequest(harness.endpoint, "x", sink));
    try harness.runUntilPeerStreams(3);
    try std.testing.expectEqual(@as(u32, 3), harness.peer.seen.connections);
    for (harness.peer.streams.items) |seen| harness.peer.respond(seen, 200, "ok");
    try harness.runUntilFinished(3);
    for (0..3) |_| {
        const stream = harness.client.nextFinished().?;
        try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, stream.end().?);
        try std.testing.expect(stream.openedConnection());
        stream.deinit();
    }
}

test "a stream above GOAWAY's last stream id is sent again elsewhere" {
    const Script = struct {
        fn handle(peer: *Peer, stream: *Peer.Stream) void {
            switch (stream.index) {
                0 => {},
                1 => {
                    peer.goaway(stream.connection, peer.streams.items[0].id, 0);
                    peer.respond(peer.streams.items[0], 200, "first");
                },
                else => peer.respond(stream, 200, "again"),
            }
        }
    };
    const harness = try Harness.create(.{ .peer = .{ .on_request = Script.handle } });
    defer harness.destroy();
    var first: http.Stream = .idle;
    var second: http.Stream = .idle;
    var first_sink: [8]u8 = undefined;
    var second_sink: [8]u8 = undefined;
    try harness.launch(&first, bytesRequest(harness.endpoint, "1", &first_sink));
    try harness.launch(&second, bytesRequest(harness.endpoint, "2", &second_sink));
    try harness.runUntilFinished(2);
    for (0..2) |_| {
        const stream = harness.client.nextFinished().?;
        try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, stream.end().?);
    }
    try std.testing.expectEqualStrings("first", first_sink[0..5]);
    try std.testing.expectEqualStrings("again", second_sink[0..5]);
    try std.testing.expectEqual(@as(u8, 0), first.replays());
    try std.testing.expectEqual(@as(u8, 1), second.replays());
    try std.testing.expectEqual(@as(u32, 2), harness.peer.seen.connections);
    try std.testing.expectEqualStrings("2", harness.peer.streams.items[2].body.items);
    first.deinit();
    second.deinit();
}

test "a GOAWAY that carries an error code, then a dropped connection, fails the stream as protocol_error" {
    const Script = struct {
        fn handle(peer: *Peer, stream: *Peer.Stream) void {
            peer.goaway(stream.connection, stream.id, c.NGHTTP2_PROTOCOL_ERROR);
            peer.ping(stream.connection);
        }
    };
    const harness = try Harness.create(.{ .peer = .{ .on_request = Script.handle } });
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [8]u8 = undefined;
    try harness.launch(&stream, bytesRequest(harness.endpoint, "x", &sink));
    try harness.runUntil({}, struct {
        fn done(h: *Harness, _: void) bool {
            return h.peer.seen.ping_acks == 1;
        }
    }.done);
    harness.peer.closeConnection(harness.peer.connections.items[0]);
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .protocol_error, .request_sent = true }, try harness.collect(&stream));
    stream.deinit();
}

test "REFUSED_STREAM is sent again at most four times" {
    const Refuse = struct {
        fn handle(peer: *Peer, stream: *Peer.Stream) void {
            peer.reset(stream, 0x7);
        }
    };
    const harness = try Harness.create(.{ .peer = .{ .on_request = Refuse.handle } });
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [8]u8 = undefined;
    try harness.launch(&stream, .{
        .endpoint = harness.endpoint,
        .fields = &.{.{ .name = "authorization", .value = "Bearer shared", .sensitive = true, .borrowed = true }},
        .body = .{ .bytes = "x" },
        .sink = .{ .buffer = &sink },
    });
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .refused, .request_sent = true }, try harness.collect(&stream));
    try std.testing.expectEqual(@as(u8, 4), stream.replays());
    try std.testing.expectEqual(@as(usize, 5), harness.peer.streams.items.len);
    for (harness.peer.streams.items) |seen| try std.testing.expectEqualStrings("Bearer shared", seen.authorization.items);
    try std.testing.expectEqual(@as(u32, 1), harness.peer.seen.connections);
    stream.deinit();
}

test "a reset after a response began is not sent again" {
    const Respond = struct {
        fn handle(peer: *Peer, stream: *Peer.Stream) void {
            peer.respondHeadOnly(stream, 200);
        }
    };
    const harness = try Harness.create(.{ .peer = .{ .on_request = Respond.handle } });
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [8]u8 = undefined;
    try harness.launch(&stream, bytesRequest(harness.endpoint, "x", &sink));
    try harness.runUntil({}, struct {
        fn done(h: *Harness, _: void) bool {
            return h.receiver.heads == 1;
        }
    }.done);
    harness.peer.reset(harness.peer.streams.items[0], 0x7);
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .reset_by_peer, .request_sent = true }, try harness.collect(&stream));
    try std.testing.expectEqual(@as(usize, 1), harness.peer.streams.items.len);
    stream.deinit();
}

test "cancel resets one stream and keeps its connection and siblings" {
    const harness = try Harness.create(.{ .peer = .{ .on_request = hold } });
    defer harness.destroy();
    var first: http.Stream = .idle;
    var second: http.Stream = .idle;
    var first_sink: [8]u8 = undefined;
    var second_sink: [8]u8 = undefined;
    try harness.launch(&first, bytesRequest(harness.endpoint, "1", &first_sink));
    try harness.launch(&second, bytesRequest(harness.endpoint, "2", &second_sink));
    try harness.runUntilPeerStreams(2);
    harness.client.cancel(&first);
    harness.client.cancel(&first);
    try harness.runUntil({}, struct {
        fn done(h: *Harness, _: void) bool {
            return h.peer.seen.rst_received == 1;
        }
    }.done);
    harness.peer.respond(harness.peer.streams.items[1], 200, "ok");
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&second));
    try std.testing.expectEqual(@as(u32, 1), harness.peer.seen.connections);
    try std.testing.expectEqual(@as(u32, 1), harness.peer.seen.rst_received);
    try std.testing.expectEqual(@as(u32, 1), harness.receiver.retired);
    first.deinit();
    second.deinit();
}

test "a connection outlives its last stream's cancel, which only drive sends" {
    const harness = try Harness.create(.{ .peer = .{ .on_request = hold } });
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [8]u8 = undefined;
    try std.testing.expect(!harness.client.hasConnections());
    try harness.launch(&stream, bytesRequest(harness.endpoint, "1", &sink));
    try harness.runUntilPeerStreams(1);
    harness.client.cancel(&stream);
    try std.testing.expect(harness.client.hasConnections());
    try std.testing.expectEqual(@as(u32, 0), harness.peer.seen.rst_received);
    try harness.runUntil({}, struct {
        fn done(h: *Harness, _: void) bool {
            return h.peer.seen.rst_received == 1;
        }
    }.done);
    try std.testing.expect(harness.client.hasConnections());
    stream.deinit();
}

test "retireConnections closes idle TLS state and the endpoint reconnects" {
    const harness = try Harness.create(.{ .peer = .{ .tls = .h2 } });
    defer harness.destroy();
    for (0..2) |index| {
        var stream: http.Stream = .idle;
        var sink: [128]u8 = undefined;
        try harness.launch(&stream, bytesRequest(harness.endpoint, "1", &sink));
        try harness.runUntilFinished(1);
        try std.testing.expectEqual(.complete, (try harness.collect(&stream)).cause);
        stream.deinit();
        try std.testing.expect(harness.client.hasConnections());
        harness.client.retireConnections(harness.endpoint);
        try std.testing.expect(!harness.client.hasConnections());
        try std.testing.expectEqual(@as(u32, @intCast(index + 1)), harness.peer.seen.connections);
    }
}

test "retireConnections closes abandoned setup before the peer answers" {
    const harness = try Harness.create(.{ .peer = .{ .tls = .h2 } });
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [128]u8 = undefined;
    try harness.launch(&stream, bytesRequest(harness.endpoint, "1", &sink));
    try harness.client.drive(&harness.receiver);
    try std.testing.expect(harness.client.hasConnections());
    harness.client.cancel(&stream);
    stream.deinit();
    harness.client.retireConnections(harness.endpoint);
    try std.testing.expect(!harness.client.hasConnections());
}

test "retireConnections drains shared siblings without cancelling them" {
    const harness = try Harness.create(.{ .peer = .{ .on_request = hold } });
    defer harness.destroy();
    var first: http.Stream = .idle;
    var second: http.Stream = .idle;
    var first_sink: [8]u8 = undefined;
    var second_sink: [8]u8 = undefined;
    try harness.launch(&first, bytesRequest(harness.endpoint, "1", &first_sink));
    try harness.launch(&second, bytesRequest(harness.endpoint, "2", &second_sink));
    try harness.runUntilPeerStreams(2);
    harness.peer.respond(harness.peer.streams.items[0], 200, "ok");
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(.complete, (try harness.collect(&first)).cause);
    first.deinit();
    harness.client.retireConnections(harness.endpoint);
    try std.testing.expect(harness.client.hasConnections());
    harness.peer.respond(harness.peer.streams.items[1], 200, "ok");
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(.complete, (try harness.collect(&second)).cause);
    second.deinit();
    try harness.runUntil({}, struct {
        fn done(h: *Harness, _: void) bool {
            return !h.client.hasConnections();
        }
    }.done);
    try std.testing.expectEqual(@as(u32, 0), harness.peer.seen.rst_received);
}

test "small DATA frames decoded from one read reach the sink in one write" {
    const Chunked = struct {
        const body: [200]u8 = blk: {
            var bytes: [200]u8 = undefined;
            for (&bytes, 0..) |*byte, index| byte.* = 'a' + index % 10;
            break :blk bytes;
        };
        fn handle(peer: *Peer, stream: *Peer.Stream) void {
            peer.respond(stream, 200, &body);
        }
    };
    const harness = try Harness.create(.{ .peer = .{ .data_chunk_bytes = 10, .on_request = Chunked.handle } });
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [256]u8 = undefined;
    try harness.launch(&stream, bytesRequest(harness.endpoint, "x", &sink));
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&stream));
    try std.testing.expectEqualStrings(&Chunked.body, sink[0..200]);
    try std.testing.expectEqual(@as(u32, 1), harness.receiver.bodies);
    stream.deinit();
}

test "a stream that closes mid-read leaves its siblings one write each" {
    const Both = struct {
        const long: [200]u8 = @splat('l');
        const short: [20]u8 = @splat('s');
        fn handle(peer: *Peer, stream: *Peer.Stream) void {
            if (stream.index != 1) return;
            peer.respond(peer.streams.items[0], 200, &long);
            peer.respond(stream, 200, &short);
        }
    };
    const harness = try Harness.create(.{ .peer = .{ .data_chunk_bytes = 10, .interleave = true, .on_request = Both.handle } });
    defer harness.destroy();
    var long: http.Stream = .idle;
    var short: http.Stream = .idle;
    var long_sink: [256]u8 = undefined;
    var short_sink: [32]u8 = undefined;
    try harness.launch(&long, bytesRequest(harness.endpoint, "x", &long_sink));
    try harness.launch(&short, bytesRequest(harness.endpoint, "x", &short_sink));
    try harness.runUntilFinished(2);
    while (harness.client.nextFinished()) |stream| {
        try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, stream.end().?);
    }
    try std.testing.expectEqualSlices(u8, &Both.long, long_sink[0..@intCast(long.responseLength())]);
    try std.testing.expectEqualSlices(u8, &Both.short, short_sink[0..@intCast(short.responseLength())]);
    try std.testing.expectEqual(@as(u32, 2), harness.receiver.bodies);
}

test "a refused sink returns connection credit, so siblings keep flowing" {
    const Both = struct {
        var big: [64 * 1024]u8 = @splat('b');
        fn handle(peer: *Peer, stream: *Peer.Stream) void {
            peer.respond(stream, 200, &big);
        }
    };
    const harness = try Harness.create(.{ .peer = .{ .on_request = Both.handle } });
    defer harness.destroy();
    var small: http.Stream = .idle;
    var large: http.Stream = .idle;
    var small_sink: [8]u8 = undefined;
    var large_sink: [64 * 1024]u8 = undefined;
    try harness.launch(&small, bytesRequest(harness.endpoint, "x", &small_sink));
    try harness.launch(&large, bytesRequest(harness.endpoint, "x", &large_sink));
    try harness.runUntilFinished(2);
    try std.testing.expectEqual(http.End{ .cause = .sink_refused, .request_sent = true }, try harness.collect(&small));
    try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&large));
    try std.testing.expectEqual(@as(u64, Both.big.len), large.responseLength());
}

test "a peer allowing 100 streams gets a second connection for the 101st" {
    const harness = try Harness.create(.{ .peer = .{ .on_request = hold }, .capacity = 101 });
    defer harness.destroy();
    var streams: [101]http.Stream = @splat(.idle);
    var sinks: [101][8]u8 = undefined;
    for (&streams, &sinks) |*stream, *sink| try harness.launch(stream, bytesRequest(harness.endpoint, "x", sink));
    try harness.runUntilPeerStreams(101);
    try std.testing.expectEqual(@as(u32, 2), harness.peer.seen.connections);
    for (harness.peer.streams.items) |stream| harness.peer.respond(stream, 200, "ok");
    try harness.runUntilFinished(101);
    while (harness.client.nextFinished()) |stream| {
        try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, stream.end().?);
    }
}

test "HTTP/2 refuses an invalid response status and preserves the sibling's final status through trailers" {
    // nghttp2: passes 600 through, rejects 101 while decoding, and rejects a missing status at the end of the head.
    for ([_]?u16{ 600, 101, null }) |status| {
        const harness = try Harness.create(.{ .peer = .{ .on_request = hold } });
        defer harness.destroy();
        var refused: http.Stream = .idle;
        defer refused.deinit();
        var sibling: http.Stream = .idle;
        defer sibling.deinit();
        var refused_sink: [8]u8 = undefined;
        var sibling_sink: [8]u8 = undefined;
        try harness.launch(&refused, bytesRequest(harness.endpoint, "1", &refused_sink));
        errdefer harness.client.cancel(&refused);
        try harness.launch(&sibling, bytesRequest(harness.endpoint, "2", &sibling_sink));
        errdefer harness.client.cancel(&sibling);
        try harness.runUntilPeerStreams(2);
        try std.testing.expectEqual(@as(u32, 1), harness.peer.seen.connections);

        const refused_peer_stream = harness.peer.streams.items[0];
        if (status) |code| {
            harness.peer.respond(refused_peer_stream, code, "");
        } else {
            harness.peer.respondWithoutStatus(refused_peer_stream);
        }
        try harness.runUntilFinished(1);
        try std.testing.expectEqual(http.End{ .cause = .protocol_error, .request_sent = true }, try harness.collect(&refused));
        try std.testing.expectEqual(@as(?u16, null), refused.status());
        try std.testing.expectEqual(@as(u32, 0), harness.receiver.interims);
        try std.testing.expectEqual(@as(u32, 0), harness.receiver.heads);
        try std.testing.expectEqual(@as(u32, 0), harness.receiver.trailers);
        try std.testing.expectEqual(@as(?*http.Stream, null), harness.client.nextFinished());

        harness.peer.respondWith(harness.peer.streams.items[1], 200, "body", true);
        try harness.runUntilFinished(1);
        try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&sibling));
        try std.testing.expectEqual(@as(?u16, 200), sibling.status());
        try std.testing.expectEqualStrings("body", sibling_sink[0..@intCast(sibling.responseLength())]);
        try std.testing.expectEqual(@as(u32, 1), harness.receiver.heads);
        try std.testing.expectEqual(@as(u32, 1), harness.receiver.trailers);
        try std.testing.expectEqual(@as(?*http.Stream, null), harness.client.nextFinished());
    }
}

test "local refusals end the stream and reset it" {
    {
        const harness = try Harness.create(.{});
        defer harness.destroy();
        harness.receiver.refuse_heads = true;
        var stream: http.Stream = .idle;
        var sink: [8]u8 = undefined;
        try harness.launch(&stream, bytesRequest(harness.endpoint, "x", &sink));
        try harness.runUntilFinished(1);
        try std.testing.expectEqual(http.End{ .cause = .rejected_headers, .request_sent = true }, try harness.collect(&stream));
        stream.deinit();
    }
    {
        const harness = try Harness.create(.{});
        defer harness.destroy();
        var stream: http.Stream = .idle;
        var sink: [1]u8 = undefined;
        try harness.launch(&stream, bytesRequest(harness.endpoint, "x", &sink));
        try harness.runUntilFinished(1);
        try std.testing.expectEqual(http.End{ .cause = .sink_refused, .request_sent = true }, try harness.collect(&stream));
        try std.testing.expectEqual(@as(u64, 0), stream.responseLength());
        stream.deinit();
    }
}

test "a short request body file ends the stream" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const body_file = try tmp.dir.createFile(io, "body", .{ .read = true });
    defer body_file.close(io);
    try body_file.writePositionalAll(io, "only ten b", 0);
    const harness = try Harness.create(.{ .peer = .{ .on_request = hold } });
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [8]u8 = undefined;
    try harness.launch(&stream, .{
        .endpoint = harness.endpoint,
        .fields = &.{},
        .body = .{ .file = .{ .handle = body_file.handle, .length = 100 } },
        .sink = .{ .buffer = &sink },
    });
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .body_failed, .request_sent = true }, try harness.collect(&stream));
    stream.deinit();
}

test "an inactive stream ends and is reset" {
    const harness = try Harness.create(.{ .peer = .{ .on_request = hold }, .inactivity_ns = 100 * ns_per_ms });
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [8]u8 = undefined;
    try harness.launch(&stream, bytesRequest(harness.endpoint, "x", &sink));
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .inactive, .request_sent = true }, try harness.collect(&stream));
    try harness.runUntil({}, struct {
        fn done(h: *Harness, _: void) bool {
            return h.peer.seen.rst_received == 1;
        }
    }.done);
    stream.deinit();
}

const TestClock = @import("testing/Clock.zig");

fn firstConnectionClosed(peer: *Peer) !bool {
    try peer.pump();
    return peer.connections.items[0].closed;
}

test "HTTP/1 and HTTP/2 must finish setup before the connection deadline" {
    const Ready = struct {
        fn pump(h: *Harness) !bool {
            try h.peer.pump();
            return h.peer.seen.connections == 1 and try wakesImmediately(h.client.armWait(std.math.maxInt(u32)));
        }
    };
    const deadline = 100 * ns_per_ms;
    const reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    const timeout = http.End{ .cause = .connect_timeout, .request_sent = false };
    for (std.enums.values(enum { connect, handshake, untrusted, settings })) |stage| {
        const early: http.End = if (stage == .untrusted)
            .{ .cause = .untrusted_peer, .request_sent = false }
        else
            .{ .cause = .complete, .request_sent = true };
        for ([_]struct { elapsed: u64, expected: http.End }{
            .{ .elapsed = deadline - 1, .expected = early },
            .{ .elapsed = deadline, .expected = timeout },
            .{ .elapsed = deadline + 1, .expected = timeout },
        }) |case| {
            const harness = try Harness.create(.{
                .io = TestClock.start(),
                .connect_timeout_ns = deadline,
                .cleartext = if (stage == .connect) .http1 else .h2_prior_knowledge,
                .peer = switch (stage) {
                    .connect => .{ .http1_reply = reply },
                    .handshake => .{ .tls = .http1, .http1_reply = reply },
                    .untrusted => .{ .tls = .http1, .untrusted_issuer = true },
                    .settings => .{},
                },
            });
            defer harness.destroy();
            var stream: http.Stream = .idle;
            var sink: [8]u8 = undefined;
            try harness.launch(&stream, bytesRequest(harness.endpoint, "x", &sink));
            defer harness.client.cancel(&stream);
            try harness.client.drive(&harness.receiver);
            const watchdog = test_poll.after(std.testing.io, .fromSeconds(3));
            if (stage != .connect) {
                try test_poll.waitUntil(std.testing.io, watchdog, harness.client.armWait(std.math.maxInt(u32)), wakesImmediately);
                try harness.client.drive(&harness.receiver);
            }
            try test_poll.waitUntil(std.testing.io, watchdog, harness, Ready.pump);
            try Peer.awaitSocketDelivery(harness.peer.connections.items[0].socket);
            TestClock.advance(case.elapsed);
            try harness.runUntilFinished(1);
            try std.testing.expectEqual(case.expected, try harness.collect(&stream));
            if (!case.expected.request_sent) {
                try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(3)), harness.peer, firstConnectionClosed);
            }
            try std.testing.expectEqual(@as(u32, @intFromBool(case.expected.request_sent)), harness.peer.seen.requests);
        }
    }
}

test "a setup timeout ends pending streams only without a sibling setting up or ready with room" {
    for (std.enums.values(enum { full, ready, setting_up })) |sibling| {
        const harness = try Harness.create(.{
            .peer = .{ .max_concurrent_streams = 1, .on_request = hold },
            .io = TestClock.start(),
            .connect_timeout_ns = 100 * ns_per_ms,
        });
        defer harness.destroy();
        var held: http.Stream = .idle;
        var pending: http.Stream = .idle;
        var later: http.Stream = .idle;
        var sinks: [3][8]u8 = undefined;
        try harness.launch(&held, bytesRequest(harness.endpoint, "held", &sinks[0]));
        defer harness.client.cancel(&held);
        try harness.runUntilPeerStreams(1);
        harness.peer.options.on_request = null;
        try harness.launch(&pending, bytesRequest(harness.endpoint, "pending", &sinks[1]));
        defer harness.client.cancel(&pending);
        try harness.client.drive(&harness.receiver);
        TestClock.advance(50 * ns_per_ms);
        switch (sibling) {
            .full => {},
            .ready => harness.client.cancel(&held),
            .setting_up => try harness.launch(&later, bytesRequest(harness.endpoint, "later", &sinks[2])),
        }
        defer if (sibling == .setting_up) harness.client.cancel(&later);
        try harness.client.drive(&harness.receiver);
        TestClock.advance(50 * ns_per_ms);
        try harness.client.drive(&harness.receiver);
        if (sibling == .full) {
            try std.testing.expectEqual(http.End{ .cause = .connect_timeout, .request_sent = false }, try harness.collect(&pending));
        } else {
            try harness.runUntilFinished(if (sibling == .ready) 1 else 2);
            while (harness.client.nextFinished()) |stream| try std.testing.expectEqual(.complete, stream.end().?.cause);
        }
    }
}

test "an overdue pending stream ends before it is sent, even with room on a warm connection" {
    const harness = try Harness.create(.{ .inactivity_ns = 100 * ns_per_ms, .io = TestClock.start() });
    defer harness.destroy();
    var warm: http.Stream = .idle;
    var sink: [8]u8 = undefined;
    try harness.launch(&warm, bytesRequest(harness.endpoint, "x", &sink));
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&warm));

    var late: http.Stream = .idle;
    try harness.launch(&late, bytesRequest(harness.endpoint, "x", &sink));
    TestClock.advance(150 * ns_per_ms);
    try harness.client.drive(&harness.receiver);
    try std.testing.expectEqual(http.End{ .cause = .inactive, .request_sent = false }, try harness.collect(&late));
    try harness.runFor(20 * ns_per_ms);
    try std.testing.expectEqual(@as(usize, 1), harness.peer.streams.items.len);
}

test "a read cap defers expiry only for streams on that connection" {
    const harness = try Harness.create(.{ .peer = .{ .on_request = hold }, .inactivity_ns = 100 * ns_per_ms, .io = TestClock.start() });
    defer harness.destroy();
    const quiet = try Peer.start(std.testing.allocator, .{ .on_request = hold });
    defer quiet.stop();
    const quiet_endpoint = try harness.client.addEndpoint(quiet.url());

    var busy: [5]http.Stream = @splat(.idle);
    var sinks: [5][32 * 1024]u8 = undefined;
    for (&busy, &sinks) |*stream, *sink| try harness.launch(stream, bytesRequest(harness.endpoint, "x", sink));
    var silent: http.Stream = .idle;
    var silent_sink: [8]u8 = undefined;
    try harness.launch(&silent, bytesRequest(quiet_endpoint, "x", &silent_sink));
    const start = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
    while (harness.peer.streams.items.len < 5 or quiet.streams.items.len < 1) {
        if (std.Io.Clock.awake.now(std.testing.io).nanoseconds - start > 5 * std.time.ns_per_s) return error.Timeout;
        try harness.step();
        try quiet.pump();
    }

    TestClock.advance(150 * ns_per_ms);
    var response: [32 * 1024]u8 = undefined;
    @memset(&response, 'r');
    for (harness.peer.streams.items) |stream| harness.peer.respond(stream, 200, &response);
    try harness.peer.pump();
    const Busy = struct {
        fn queued(socket: std.posix.fd_t) !bool {
            const bytes = os.socket.unreadBytes(socket) orelse return error.Unexpected;
            return bytes >= http.read_allowance_bytes;
        }
    };
    const busy_socket = for (http.test_access.engineOf(&harness.client).connections.usable()[0..http.test_access.engineOf(&harness.client).connections_len]) |*connection| {
        if (connection.inFlight() == busy.len) break connection.wire.socket;
    } else return error.TestUnexpectedResult;
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(3)), busy_socket, Busy.queued);
    try harness.client.drive(&harness.receiver);
    try std.testing.expectEqual(@as(usize, 1), harness.client.finishedCount());
    try std.testing.expectEqual(http.End{ .cause = .inactive, .request_sent = true }, try harness.collect(&silent));
    const starved = for (&busy) |*stream| {
        if (stream.responseLength() == 0) break stream;
    } else return error.TestUnexpectedResult;
    const Frame = struct {
        harness: *Harness,
        socket: std.posix.fd_t,

        fn queued(self: @This()) !bool {
            try self.harness.peer.pump();
            const bytes = os.socket.unreadBytes(self.socket) orelse return error.Unexpected;
            return bytes >= 17 * 1024;
        }
    };
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(3)), Frame{ .harness = harness, .socket = busy_socket }, Frame.queued);
    try harness.client.drive(&harness.receiver);
    try std.testing.expect(starved.responseLength() > 0);
    try std.testing.expectEqual(@as(usize, 0), harness.client.finishedCount());

    try harness.runUntilFinished(5);
    while (harness.client.nextFinished()) |stream| {
        try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, stream.end().?);
        try std.testing.expectEqual(@as(u64, response.len), stream.responseLength());
    }
}

test "a quiet connection is pinged, and one that never answers is dead" {
    const liveness: http.Liveness = .{ .ping_after_quiet_ns = 50 * ns_per_ms, .ping_timeout_ns = 100 * ns_per_ms };
    {
        const harness = try Harness.create(.{ .peer = .{ .on_request = hold }, .liveness = liveness });
        defer harness.destroy();
        var stream: http.Stream = .idle;
        var sink: [8]u8 = undefined;
        try harness.launch(&stream, bytesRequest(harness.endpoint, "x", &sink));
        try harness.runFor(400 * ns_per_ms);
        try std.testing.expectEqual(@as(usize, 0), harness.client.finishedCount());
        try std.testing.expect(harness.peer.seen.pings_received >= 2);
        harness.peer.respond(harness.peer.streams.items[0], 200, "ok");
        try harness.runUntilFinished(1);
        try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&stream));
        stream.deinit();
    }
    {
        const harness = try Harness.create(.{ .peer = .{ .on_request = hold, .ignore_ping = true }, .liveness = liveness });
        defer harness.destroy();
        var stream: http.Stream = .idle;
        var sink: [8]u8 = undefined;
        try harness.launch(&stream, bytesRequest(harness.endpoint, "x", &sink));
        try harness.runUntilFinished(1);
        try std.testing.expectEqual(http.End{ .cause = .peer_silent, .request_sent = true }, try harness.collect(&stream));
        try std.testing.expectEqual(@as(u32, 1), harness.peer.seen.pings_received);
        stream.deinit();
    }
}

test "EXR-124 a cleartext peer that answers the h2c preface in HTTP/1 is redialled as HTTP/1.1 and keeps it" {
    const keep_alive = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    const refusal = "HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n\r\n";
    const Row = struct { peer: Peer.Options, streams: u32, status: u16, connections: u32 };
    const rows = [_]Row{
        .{ .peer = .{}, .streams = 1, .status = 200, .connections = 1 },
        .{ .peer = .{ .tls = .none, .http1_reply = keep_alive }, .streams = 2, .status = 200, .connections = 2 },
        .{ .peer = .{ .tls = .none, .http1_reply = refusal }, .streams = 1, .status = 403, .connections = 2 },
    };
    for (rows) |row| {
        const harness = try Harness.create(.{ .peer = row.peer });
        defer harness.destroy();
        for (0..row.streams) |_| {
            var stream: http.Stream = .idle;
            var sink: [8]u8 = undefined;
            try harness.launch(&stream, bytesRequest(harness.endpoint, "1", &sink));
            try harness.runUntilFinished(1);
            try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&stream));
            try std.testing.expectEqual(@as(?u16, row.status), stream.status());
            stream.deinit();
        }
        try std.testing.expectEqual(row.connections, harness.peer.seen.connections);
    }
}

test "a cleartext-HTTP/1.1 client speaks HTTP/1.1 from the first connection, reusing it only when allowed" {
    const keep_alive = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    for ([_]bool{ true, false }) |reuse| {
        const harness = try Harness.create(.{ .peer = .{ .tls = .none, .http1_reply = keep_alive }, .cleartext = .http1, .http1_reuse = reuse });
        defer harness.destroy();
        try twoRequests(harness);
        try std.testing.expectEqual(@as(u32, if (reuse) 1 else 2), harness.peer.seen.connections);
    }
}

fn twoRequests(harness: *Harness) !void {
    for (0..2) |_| {
        var stream: http.Stream = .idle;
        var sink: [8]u8 = undefined;
        try harness.launch(&stream, bytesRequest(harness.endpoint, "1", &sink));
        try harness.runUntilFinished(1);
        try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&stream));
        try std.testing.expect(stream.requestSent());
        try std.testing.expectEqualStrings("ok", sink[0..@intCast(stream.responseLength())]);
        stream.deinit();
    }
}

test "take drops a buffer sink's read bytes, so later bytes land at its start" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [8]u8 = undefined;
    try harness.client.prepare(&stream, bytesRequest(harness.endpoint, "", &sink));
    defer {
        harness.client.cancel(&stream);
        stream.deinit();
    }
    try std.testing.expect(!stream.requestSent());
    const record = http.test_access.recordOf(&stream);
    @memcpy(sink[0..6], "abcdef");
    record.sink_written = 6;
    harness.client.take(&stream, 4);
    try std.testing.expectEqual(@as(u64, 2), stream.responseLength());
    try std.testing.expectEqualStrings("ef", sink[0..2]);
    harness.client.take(&stream, 2);
    try std.testing.expectEqual(@as(u64, 0), stream.responseLength());
}

test "a refused connection fails its streams as never sent" {
    var client: http.Client = undefined;
    try client.init(std.testing.allocator, std.testing.io, .{
        .stream_capacity = 2,
        .inactivity_ns = std.time.ns_per_s,
        .connect_timeout_ns = std.time.ns_per_s,
    });
    defer client.deinit();
    // Darwin: drops SYNs to a bound socket that never listens instead of refusing
    // them.
    const peer = try Peer.start(std.testing.allocator, .{});
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "{s}", .{peer.url()});
    peer.stop();
    const endpoint = try client.addEndpoint(url);
    var stream: http.Stream = .idle;
    var sink: [8]u8 = undefined;
    try client.prepare(&stream, bytesRequest(endpoint, "x", &sink));
    client.launch(&stream);
    var receiver: Receiver = .{};
    var steps: u32 = 0;
    while (client.finishedCount() == 0) : (steps += 1) {
        if (steps > 2000) return error.Timeout;
        try client.drive(&receiver);
        try client.wait(1);
    }
    try std.testing.expectEqual(&stream, client.nextFinished().?);
    try std.testing.expectEqual(http.End{ .cause = .connect_failed, .request_sent = false }, stream.end().?);
    try std.testing.expect(!client.hasConnections());
    stream.deinit();
}

test "a prepared stream that is never launched opens nothing" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [8]u8 = undefined;
    try harness.client.prepare(&stream, .{
        .endpoint = harness.endpoint,
        .fields = &.{.{ .name = "authorization", .value = "Bearer secret", .sensitive = true }},
        .body = .{ .bytes = "x" },
        .sink = .{ .buffer = &sink },
    });
    try harness.runFor(20 * ns_per_ms);
    try std.testing.expectEqual(@as(u32, 0), harness.peer.seen.connections);
    harness.client.cancel(&stream);
    stream.deinit();
}

test "requests the client cannot send are refused before anything opens" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [8]u8 = undefined;
    for ([_]http.Field{
        .{ .name = "Authorization", .value = "x" },
        .{ .name = ":path", .value = "/" },
        .{ .name = "content-length", .value = "1" },
        .{ .name = "accept-encoding", .value = "gzip" },
        .{ .name = "x-value", .value = "a\r\nb" },
    }) |field| {
        try std.testing.expectError(error.InvalidRequest, harness.client.prepare(&stream, .{
            .endpoint = harness.endpoint,
            .fields = &.{field},
            .body = .{ .bytes = "" },
            .sink = .{ .buffer = &sink },
        }));
    }
    const huge = @as([*]u8, &sink)[0 .. @as(usize, std.math.maxInt(u32)) + 1];
    try std.testing.expectError(error.InvalidRequest, harness.client.prepare(&stream, bytesRequest(harness.endpoint, "", huge)));
    try std.testing.expectError(error.CleartextNotLoopback, harness.client.addEndpoint("http://example.com/"));
}

test "a wait with the largest timeout still returns on wake" {
    const harness = try Harness.create(.{});
    defer harness.destroy();
    harness.client.wake();
    try harness.client.wait(std.math.maxInt(u32));
}

test "https: a request completes over TLS with ALPN h2" {
    const harness = try Harness.create(.{ .peer = .{ .tls = .h2 } });
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [64]u8 = undefined;
    try harness.launch(&stream, .{
        .endpoint = harness.endpoint,
        .fields = &.{.{ .name = "authorization", .value = "Bearer secret", .sensitive = true }},
        .body = .{ .bytes = "{\"input\":1}" },
        .sink = .{ .buffer = &sink },
    });
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&stream));
    try std.testing.expectEqualStrings("ok", sink[0..@intCast(stream.responseLength())]);
    try std.testing.expectEqualStrings("Bearer secret", harness.peer.streams.items[0].authorization.items);
    try std.testing.expectEqualStrings("{\"input\":1}", harness.peer.streams.items[0].body.items);
}

test "https: large bodies both ways stay within the stream window" {
    var body: [100 * 1024]u8 = undefined;
    for (&body, 0..) |*byte, index| byte.* = @truncate(index * 7);
    var response: [300 * 1024]u8 = undefined;
    for (&response, 0..) |*byte, index| byte.* = @truncate(index * 13);
    const Respond = struct {
        var bytes: []const u8 = &.{};
        fn handle(peer: *Peer, stream: *Peer.Stream) void {
            peer.respond(stream, 200, bytes);
        }
    };
    Respond.bytes = &response;
    const harness = try Harness.create(.{ .peer = .{ .tls = .h2, .on_request = Respond.handle } });
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [300 * 1024]u8 = undefined;
    try harness.launch(&stream, bytesRequest(harness.endpoint, &body, &sink));
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&stream));
    try std.testing.expectEqualSlices(u8, &body, harness.peer.streams.items[0].body.items);
    try std.testing.expectEqualSlices(u8, &response, sink[0..@intCast(stream.responseLength())]);
    try std.testing.expect(harness.peer.seen.max_stream_window <= http.stream_window_bytes);
}

test "https by name: the lookup runs, every address is tried, and the name is verified" {
    const harness = try Harness.create(.{ .peer = .{ .tls = .h2, .url_host = "racer.test", .leaf_names = "DNS:racer.test" } });
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [64]u8 = undefined;
    try launchRacing(harness, &stream, &sink, &.{Resolver.Address.literal("127.0.0.1", try @import("testing/refused.zig").refusedPort()).?});
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&stream));
}

/// macOS: reads a listen backlog of 0 as the system maximum.
const BlackHole = struct {
    listener: std.posix.fd_t,
    fillers: [16]std.posix.fd_t = @splat(-1),
    address: Resolver.Address,

    fn open() !BlackHole {
        var self: BlackHole = .{ .listener = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0), .address = Resolver.Address.literal("127.0.0.1", 0).? };
        if (self.listener < 0) return error.SocketFailed;
        errdefer self.close();
        if (std.c.bind(self.listener, @ptrCast(&self.address.storage), self.address.length) != 0) return error.BindFailed;
        if (!os.socket.listen(self.listener, 1)) return error.ListenFailed;
        var length = self.address.length;
        if (std.c.getsockname(self.listener, @ptrCast(&self.address.storage), &length) != 0) return error.SocketFailed;
        for (&self.fillers) |*filler| {
            filler.* = std.c.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
            if (filler.* < 0) return error.SocketFailed;
            const flags = std.c.fcntl(filler.*, std.c.F.GETFL);
            if (flags < 0 or std.c.fcntl(filler.*, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true }))) < 0) return error.SocketFailed;
            _ = std.c.connect(filler.*, @ptrCast(&self.address.storage), self.address.length);
            var poll = [_]std.c.pollfd{.{ .fd = filler.*, .events = std.c.POLL.OUT, .revents = 0 }};
            if (std.c.poll(&poll, 1, 200) == 0) return self;
        }
        return error.QueueNeverFilled;
    }

    fn close(self: *BlackHole) void {
        for (self.fillers) |fd| if (fd >= 0) {
            _ = std.c.close(fd);
        };
        _ = std.c.close(self.listener);
    }
};

fn launchRacing(harness: *Harness, stream: *http.Stream, sink: []u8, before_peer: []const Resolver.Address) !void {
    var addresses: [Resolver.max_addresses]Resolver.Address = undefined;
    @memcpy(addresses[0..before_peer.len], before_peer);
    addresses[before_peer.len] = Resolver.Address.literal("127.0.0.1", harness.peer.port).?;
    try launchAnswered(harness, stream, sink, addresses[0 .. before_peer.len + 1]);
}

fn launchAnswered(harness: *Harness, stream: *http.Stream, sink: []u8, addresses: []const Resolver.Address) !void {
    try harness.launch(stream, bytesRequest(harness.endpoint, "x", sink));
    try harness.client.drive(&harness.receiver);
    const engine = http.test_access.engineOf(&harness.client);
    try std.testing.expectEqual(Connection.State.resolving, engine.connections.usable()[0].state);
    const origin = &engine.origins[0];
    origin.lookup.job.?.release();
    origin.lookup.job = Resolver.answered(&engine.waker, addresses) orelse return error.OutOfMemory;
}

test "https by name: an address that never answers does not keep the next from connecting" {
    var hole = try BlackHole.open();
    defer hole.close();
    const harness = try Harness.create(.{ .peer = .{ .tls = .h2, .url_host = "racer.test", .leaf_names = "DNS:racer.test" }, .connect_timeout_ns = 3 * std.time.ns_per_s });
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [64]u8 = undefined;
    try launchRacing(harness, &stream, &sink, &.{hole.address});
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&stream));
}

test "https by name: two addresses that never answer do not keep the third from its turn" {
    var holes: [2]BlackHole = .{ try BlackHole.open(), undefined };
    defer holes[0].close();
    holes[1] = try BlackHole.open();
    defer holes[1].close();
    const harness = try Harness.create(.{ .peer = .{ .tls = .h2, .url_host = "racer.test", .leaf_names = "DNS:racer.test" }, .connect_timeout_ns = 3 * std.time.ns_per_s });
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [64]u8 = undefined;
    try launchRacing(harness, &stream, &sink, &.{ holes[0].address, holes[1].address });
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&stream));
}

test "https: a partial TLS record waits for the socket instead of spinning" {
    const harness = try Harness.create(.{ .peer = .{ .tls = .h2, .on_request = hold } });
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [64]u8 = undefined;
    try harness.launch(&stream, bytesRequest(harness.endpoint, "x", &sink));
    try harness.runUntilPeerStreams(1);
    try harness.runFor(20 * ns_per_ms);

    const connection = harness.peer.connections.items[0];
    const ssl = connection.ssl.?;
    const memory = openssl.BIO_new(openssl.BIO_s_mem()) orelse return error.OutOfMemory;
    openssl.SSL_set0_wbio(ssl, memory);
    var written: usize = 0;
    try std.testing.expectEqual(@as(c_int, 1), openssl.SSL_write_ex(ssl, "a whole record of plaintext", 27, &written));
    var record: [128]u8 = undefined;
    const record_len = openssl.BIO_read(memory, &record, record.len);
    try std.testing.expect(record_len > 10);
    try std.testing.expectEqual(@as(isize, 10), std.c.send(connection.socket, &record, 10, 0));
    try harness.client.wait(100);
    try harness.client.drive(&harness.receiver);

    const start = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
    try harness.client.wait(200);
    const waited = std.Io.Clock.awake.now(std.testing.io).nanoseconds - start;
    try std.testing.expect(waited >= 150 * ns_per_ms);
    harness.client.cancel(&stream);
}

fn expectSetupFailure(config: Harness.Config, cause: http.Cause) !void {
    const harness = try Harness.create(config);
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [64]u8 = undefined;
    try harness.launch(&stream, bytesRequest(harness.endpoint, "x", &sink));
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = cause, .request_sent = false }, try harness.collect(&stream));
    try std.testing.expectEqual(@as(usize, 0), harness.peer.streams.items.len);
}

test "https: a leaf from another issuer is untrusted, before any request byte" {
    try expectSetupFailure(.{ .peer = .{ .tls = .h2, .untrusted_issuer = true } }, .untrusted_peer);
}

test "https: a leaf for another name is untrusted" {
    try expectSetupFailure(.{ .peer = .{ .tls = .h2, .leaf_names = "DNS:other.example" } }, .untrusted_peer);
    try expectSetupFailure(.{ .peer = .{ .tls = .h2, .leaf_names = "DNS:localhost" } }, .untrusted_peer);
}

test "https: the system roots do not trust a private CA" {
    try expectSetupFailure(.{ .peer = .{ .tls = .h2 }, .trust = .system }, .untrusted_peer);
}

test "https: an untrusted peer that does not choose h2 is untrusted" {
    try expectSetupFailure(.{ .peer = .{ .tls = .no_alpn }, .trust = .system }, .untrusted_peer);
}

fn liveEnd(url: []const u8) !http.End {
    var client: http.Client = undefined;
    try client.init(std.testing.allocator, std.testing.io, .{
        .stream_capacity = 1,
        .inactivity_ns = 30 * std.time.ns_per_s,
        .connect_timeout_ns = 30 * std.time.ns_per_s,
    });
    defer client.deinit();
    const endpoint = try client.addEndpoint(url);
    var stream: http.Stream = .idle;
    var sink: [4096]u8 = undefined;
    try client.prepare(&stream, bytesRequest(endpoint, "", &sink));
    client.launch(&stream);
    var receiver: Receiver = .{};
    while (client.finishedCount() == 0) {
        try client.drive(&receiver);
        try client.wait(100);
    }
    const end = client.nextFinished().?.end().?;
    std.debug.print("live: {s} -> {any}, status {?d}\n", .{ url, end, stream.status() });
    stream.deinit();
    return end;
}

test "https live: system trust verifies a public server" {
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const url = environ.get("RUI_H2_LIVE_URL") orelse return error.SkipZigTest;
    try std.testing.expectEqual(http.Cause.complete, (try liveEnd(url)).cause);
}

// SecTrust: only it checks revocation (with its revocation policy).
// 1.1.1.1's certificate names that IP.
test "https live: system trust refuses broken certificates and unnamed IPs" {
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    _ = environ.get("RUI_H2_LIVE_NEGATIVE") orelse return error.SkipZigTest;
    for ([_][]const u8{
        "https://wrong.host.badssl.com/",
        "https://expired.badssl.com/",
        "https://self-signed.badssl.com/",
        "https://untrusted-root.badssl.com/",
        "https://104.154.89.105/",
    } ++ if (os.sec_trust) [_][]const u8{"https://revoked.badssl.com/"} else [_][]const u8{}) |url| {
        try std.testing.expectEqual(http.End{ .cause = .untrusted_peer, .request_sent = false }, try liveEnd(url));
    }
    try std.testing.expectEqual(http.Cause.complete, (try liveEnd("https://1.1.1.1/")).cause);
}

test "EXR-120 an https peer is spoken to in the protocol it selects by ALPN" {
    const reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    const peers = [_]Peer.Options{
        .{ .tls = .h2 },
        .{ .tls = .http1, .http1_reply = reply },
        .{ .tls = .no_alpn, .http1_reply = reply },
    };
    for (peers) |options| {
        const harness = try Harness.create(.{ .peer = options });
        defer harness.destroy();
        var stream: http.Stream = .idle;
        var sink: [8]u8 = undefined;
        try harness.launch(&stream, bytesRequest(harness.endpoint, "1", &sink));
        try harness.runUntilFinished(1);
        try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&stream));
        try std.testing.expectEqual(@as(?u16, 200), stream.status());
        try std.testing.expectEqualStrings("ok", sink[0..@intCast(stream.responseLength())]);
        stream.deinit();
    }
}

test "EXR-121 an HTTP/1.1 response reaches the receiver under every framing, and the connection is reused only when the exchange allows it" {
    const Row = struct { reply: []const u8, status: u16, body: []const u8, reusable: bool };
    const rows = [_]Row{
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\nok", .status = 200, .body = "ok", .reusable = true },
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok", .status = 200, .body = "ok", .reusable = false },
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\nX-Trailer: t\r\n\r\n", .status = 200, .body = "ok", .reusable = true },
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n2\r\nok\r\n0\r\nX-Trailer: t\r\n\r\n", .status = 200, .body = "ok", .reusable = false },
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: keep-alive\r\n\r\nok", .status = 200, .body = "ok", .reusable = false },
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\nok", .status = 200, .body = "ok", .reusable = false },
        .{ .reply = "HTTP/1.1 204 No Content\r\nContent-Type: text/plain\r\nConnection: keep-alive\r\n\r\n", .status = 204, .body = "", .reusable = true },
        .{ .reply = "HTTP/1.1 204 No Content\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\n", .status = 204, .body = "", .reusable = false },
    };
    for (rows) |row| {
        const harness = try Harness.create(.{ .peer = .{ .tls = .no_alpn, .http1_reply = row.reply } });
        defer harness.destroy();
        var streams: [2]http.Stream = .{ .idle, .idle };
        var sinks: [2][8]u8 = undefined;
        for (&streams, &sinks) |*stream, *sink| {
            try harness.launch(stream, bytesRequest(harness.endpoint, "1", sink));
            try harness.runUntilFinished(1);
            try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(stream));
            try std.testing.expectEqual(@as(?u16, row.status), stream.status());
            try std.testing.expectEqualStrings(row.body, sink[0..@intCast(stream.responseLength())]);
        }
        try std.testing.expect(harness.receiver.content_type_seen);
        try std.testing.expectEqual(@as(u32, 2), harness.peer.seen.requests);
        try std.testing.expectEqual(@as(u32, if (row.reusable) 1 else 2), harness.peer.seen.connections);
        for (&streams) |*stream| stream.deinit();
    }
}

test "HTTP/1.1 response completion requires full framing or a clean end for a close-delimited body" {
    const Row = struct { body: []const u8, clean: http.Cause, abrupt: http.Cause };
    const rows = [_]Row{
        .{ .body = "\r\nok", .clean = .complete, .abrupt = .connection_lost },
        .{ .body = "Content-Length: 2\r\n\r\nok", .clean = .complete, .abrupt = .complete },
        .{ .body = "Content-Length: 3\r\n\r\nok", .clean = .connection_lost, .abrupt = .connection_lost },
        .{ .body = "Transfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n", .clean = .complete, .abrupt = .complete },
        .{ .body = "Transfer-Encoding: chunked\r\n\r\n2\r\nok\r\n", .clean = .connection_lost, .abrupt = .connection_lost },
    };
    for (rows) |row| {
        const reply = try std.mem.concat(std.testing.allocator, u8, &.{ "HTTP/1.1 200 OK\r\nConnection: close\r\n", row.body });
        defer std.testing.allocator.free(reply);
        for ([_]bool{ false, true }) |abrupt| {
            const harness = try Harness.create(.{ .peer = .{ .tls = .http1, .http1_reply = reply, .omit_close_notify = abrupt } });
            defer harness.destroy();
            var stream: http.Stream = .idle;
            var sink: [8]u8 = undefined;
            try harness.launch(&stream, bytesRequest(harness.endpoint, "1", &sink));
            try harness.runUntilFinished(1);
            const end = try harness.collect(&stream);
            defer stream.deinit();
            try std.testing.expectEqualStrings("ok", sink[0..@intCast(stream.responseLength())]);
            try std.testing.expectEqual(http.End{ .cause = if (abrupt) row.abrupt else row.clean, .request_sent = true }, end);
        }
    }
}

test "EXR-122 a cancelled HTTP/1.1 exchange closes its connection" {
    const partial_replies = [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhalf",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nhalf\r\n",
    };
    for (partial_replies) |partial| {
        const harness = try Harness.create(.{ .peer = .{ .tls = .no_alpn, .http1_reply = partial } });
        defer harness.destroy();
        var first: http.Stream = .idle;
        var first_sink: [16]u8 = undefined;
        try harness.launch(&first, bytesRequest(harness.endpoint, "1", &first_sink));
        try harness.runUntil({}, struct {
            fn done(h: *Harness, _: void) bool {
                return h.receiver.bodies >= 1;
            }
        }.done);
        harness.client.cancel(&first);
        harness.peer.options.http1_reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
        var second: http.Stream = .idle;
        var second_sink: [16]u8 = undefined;
        try harness.launch(&second, bytesRequest(harness.endpoint, "2", &second_sink));
        try harness.runUntilFinished(1);
        try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, try harness.collect(&second));
        try std.testing.expectEqualStrings("ok", second_sink[0..@intCast(second.responseLength())]);
        try std.testing.expectEqual(@as(u32, 2), harness.peer.seen.connections);
        first.deinit();
        second.deinit();
    }
}

test "https: a name that does not resolve fails the setup" {
    const harness = try Harness.create(.{ .peer = .{ .tls = .h2 }, .url = "https://h2-test.invalid/v1/responses" });
    defer harness.destroy();
    var stream: http.Stream = .idle;
    var sink: [64]u8 = undefined;
    try launchAnswered(harness, &stream, &sink, &.{});
    try harness.runUntilFinished(1);
    try std.testing.expectEqual(http.End{ .cause = .resolve_failed, .request_sent = false }, try harness.collect(&stream));
    try std.testing.expectEqual(@as(usize, 0), harness.peer.streams.items.len);
}

test "every endpoint up to max_endpoints registers before the bounded refusal" {
    var client: http.Client = undefined;
    try client.init(std.testing.allocator, std.testing.io, .{
        .stream_capacity = 1,
        .inactivity_ns = std.time.ns_per_s,
        .connect_timeout_ns = std.time.ns_per_s,
    });
    defer client.deinit();
    var registered: [http.max_endpoints]http.Endpoint = undefined;
    var text: [http.max_endpoints][48]u8 = undefined;
    for (&registered, 0..) |*endpoint, index| {
        const url = try std.fmt.bufPrint(&text[index], "http://127.0.0.1:{d}/endpoint-{d}", .{ index + 1, index });
        endpoint.* = try client.addEndpoint(url);
        for (registered[0..index]) |earlier| try std.testing.expect(earlier != endpoint.*);
    }
    try std.testing.expectError(error.TooManyEndpoints, client.addEndpoint("http://127.0.0.1:99/refused"));
}

test "an additional path can share a full origin table but cannot add another origin" {
    var client: http.Client = undefined;
    try client.init(std.testing.allocator, std.testing.io, .{
        .endpoint_limit = http.max_endpoints + 1,
        .stream_capacity = 1,
        .inactivity_ns = std.time.ns_per_s,
        .connect_timeout_ns = std.time.ns_per_s,
    });
    defer client.deinit();
    for (0..http.max_endpoints) |index| {
        var text: [48]u8 = undefined;
        _ = try client.addEndpoint(try std.fmt.bufPrint(&text, "http://127.0.0.1:{d}/first", .{index + 1}));
    }
    try std.testing.expectError(error.TooManyEndpoints, client.addEndpoint("http://127.0.0.1:99/refused"));
    _ = try client.addEndpoint("http://127.0.0.1:1/second");
    try std.testing.expectError(error.TooManyEndpoints, client.addEndpoint("http://127.0.0.1:1/third"));
}

test "https: trust is loaded by the first https endpoint, and a missing CA file fails it" {
    var client: http.Client = undefined;
    try client.init(std.testing.allocator, std.testing.io, .{
        .stream_capacity = 1,
        .inactivity_ns = std.time.ns_per_s,
        .connect_timeout_ns = std.time.ns_per_s,
        .trust = .{ .ca_file = "/nonexistent/h2-ca.pem" },
    });
    defer client.deinit();
    _ = try client.addEndpoint("http://127.0.0.1:9/v1");
    try std.testing.expectError(error.InvalidCaFile, client.addEndpoint("https://127.0.0.1:9/v1"));
}

const PeerThread = struct {
    peer: *Peer,
    thread: ?std.Thread,
    stopping: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,

    fn start(self: *PeerThread, options: Peer.Options) !void {
        self.* = .{ .peer = try Peer.start(std.testing.allocator, options), .thread = null };
        errdefer self.peer.stop();
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *PeerThread) void {
        while (!self.stopping.load(.acquire)) {
            self.peer.pump() catch |err| {
                self.failure = err;
                return;
            };
            std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch {};
        }
    }

    fn join(self: *PeerThread) !void {
        if (self.thread) |thread| {
            self.stopping.store(true, .release);
            thread.join();
            self.thread = null;
        }
        if (self.failure) |err| return err;
    }

    fn stop(self: *PeerThread) void {
        self.join() catch {};
        self.peer.stop();
    }

    fn streams(self: *const PeerThread) []*Peer.Stream {
        std.debug.assert(self.thread == null);
        return self.peer.streams.items;
    }
};

fn exchangeRequest(url: []const u8, response: []u8) http.Exchange {
    return .{
        .url = url,
        .fields = &.{.{ .name = "content-type", .value = "application/x-www-form-urlencoded" }},
        .body = "grant_type=refresh_token",
        .response = response,
        .connect_timeout_ns = 5 * std.time.ns_per_s,
        .total_timeout_ns = 5 * std.time.ns_per_s,
    };
}

test "exchange: one request and its whole answer" {
    var peer: PeerThread = undefined;
    try peer.start(.{});
    defer peer.stop();
    var response: [64]u8 = undefined;
    const outcome = try http.exchange(std.testing.io, exchangeRequest(peer.peer.url(), &response));
    try peer.join();
    try std.testing.expectEqual(@as(u16, 200), outcome.answered.status);
    try std.testing.expectEqualStrings("ok", outcome.answered.body);
    const seen = peer.streams()[0];
    try std.testing.expectEqualStrings("/v1/responses", seen.path.items);
    try std.testing.expectEqualStrings("grant_type=refresh_token", seen.body.items);
    try std.testing.expectEqual(@as(u32, 1), peer.peer.seen.connections);
}

test "exchange: https against a CA file" {
    var peer: PeerThread = undefined;
    try peer.start(.{ .tls = .h2 });
    defer peer.stop();
    var response: [64]u8 = undefined;
    var request = exchangeRequest(peer.peer.url(), &response);
    request.trust = .{ .ca_file = peer.peer.caPath() };
    const outcome = try http.exchange(std.testing.io, request);
    try peer.join();
    try std.testing.expectEqual(@as(u16, 200), outcome.answered.status);
    try std.testing.expectEqualStrings("ok", outcome.answered.body);
}

test "an HTTP/2-only exchange keeps the POST unsent to a peer without HTTP/2" {
    const reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    for ([_]Peer.Options{
        .{ .tls = .h2 },
        .{ .tls = .http1, .http1_reply = reply },
        .{ .tls = .no_alpn, .http1_reply = reply },
        .{ .http1_reply = reply },
    }) |options| {
        var peer: PeerThread = undefined;
        try peer.start(options);
        defer peer.stop();
        var response: [64]u8 = undefined;
        var request = exchangeRequest(peer.peer.url(), &response);
        if (options.tls != .none) request.trust = .{ .ca_file = peer.peer.caPath() };
        request.protocol_requirement = .h2_required;
        const outcome = try http.exchange(std.testing.io, request);
        try peer.join();
        if (options.tls == .h2) {
            try std.testing.expect(outcome == .answered);
            try std.testing.expectEqual(@as(u16, 200), outcome.answered.status);
            try std.testing.expectEqualStrings("grant_type=refresh_token", peer.streams()[0].body.items);
        } else {
            try std.testing.expect(outcome == .failed);
            try std.testing.expectEqual(http.End{ .cause = .protocol_error, .request_sent = false }, outcome.failed);
            try std.testing.expectEqual(@as(u32, 0), peer.peer.seen.requests);
        }
    }
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const TrustVariables = struct {
    const names = [_][*:0]const u8{ "SSL_CERT_FILE", "SSL_CERT_DIR" };
    saved: [names.len]?[std.posix.PATH_MAX:0]u8 = .{ null, null },

    fn isolate() !TrustVariables {
        var self: TrustVariables = .{};
        for (names, &self.saved) |name, *slot| {
            const value = std.mem.span(std.c.getenv(name) orelse continue);
            var copy: [std.posix.PATH_MAX:0]u8 = undefined;
            _ = try std.fmt.bufPrintSentinel(&copy, "{s}", .{value}, 0);
            slot.* = copy;
            try clear(name);
        }
        return self;
    }

    fn restore(self: *TrustVariables) void {
        for (names, &self.saved) |name, *slot| {
            if (slot.*) |*value| _ = setenv(name, value, 1) else _ = unsetenv(name);
        }
    }

    fn set(name: [*:0]const u8, value: []const u8) !void {
        var value_z: [std.posix.PATH_MAX]u8 = undefined;
        if (setenv(name, try std.fmt.bufPrintSentinel(&value_z, "{s}", .{value}, 0), 1) != 0) return error.SetenvFailed;
    }

    /// Zig: `unsetenv` of a variable the process started with shifts the environment
    /// array that std's stderr setup later walks.
    fn clear(name: [*:0]const u8) !void {
        try set(name, "");
    }
};

fn systemTrustExchange(peer: ?*PeerThread) !http.ExchangeOutcome {
    var response: [64]u8 = undefined;
    const request = exchangeRequest(if (peer) |running| running.peer.url() else "https://127.0.0.1:9/v1", &response);
    const outcome = http.exchange(std.testing.io, request);
    if (peer) |running| try running.join();
    return outcome;
}

fn proxiedExchange(peer: ?*PeerThread, url: []const u8, proxy_url: []const u8, no_proxy: []const u8) !http.ExchangeOutcome {
    var response: [64]u8 = undefined;
    var request = exchangeRequest(url, &response);
    if (peer) |running| request.trust = .{ .ca_file = running.peer.caPath() };
    request.proxy = .{ .url = proxy_url, .no_proxy = no_proxy };
    const outcome = http.exchange(std.testing.io, request);
    if (peer) |running| try running.join();
    return outcome;
}

test "exchange: on Linux, SSL_CERT_FILE and SSL_CERT_DIR replace the bundle probe" {
    if (os.sec_trust) return error.SkipZigTest;
    var variables = try TrustVariables.isolate();
    defer variables.restore();
    {
        var peer: PeerThread = undefined;
        try peer.start(.{ .tls = .h2 });
        defer peer.stop();
        try TrustVariables.set("SSL_CERT_FILE", peer.peer.caPath());
        try std.testing.expectEqual(@as(u16, 200), (try systemTrustExchange(&peer)).answered.status);
        try TrustVariables.clear("SSL_CERT_FILE");
    }
    var directory_z: [std.posix.PATH_MAX]u8 = undefined;
    {
        var peer: PeerThread = undefined;
        try peer.start(.{ .tls = .h2 });
        defer peer.stop();
        try TrustVariables.set("SSL_CERT_DIR", try peer.peer.caDirectory(&directory_z));
        try std.testing.expectEqual(@as(u16, 200), (try systemTrustExchange(&peer)).answered.status);
        try TrustVariables.clear("SSL_CERT_DIR");
    }
    {
        var peer: PeerThread = undefined;
        try peer.start(.{ .tls = .h2 });
        defer peer.stop();
        try TrustVariables.set("SSL_CERT_FILE", "");
        try TrustVariables.set("SSL_CERT_DIR", "");
        if (systemTrustExchange(&peer)) |outcome| {
            try std.testing.expectEqual(http.Cause.untrusted_peer, outcome.failed.cause);
        } else |err| {
            try std.testing.expectEqual(error.TrustUnavailable, err);
        }
        try TrustVariables.clear("SSL_CERT_FILE");
        try TrustVariables.clear("SSL_CERT_DIR");
    }
    try TrustVariables.set("SSL_CERT_FILE", "/nonexistent/h2-ca.pem");
    try std.testing.expectError(error.InvalidSslCertFile, systemTrustExchange(null));
    try TrustVariables.set("SSL_CERT_FILE", "/dev/null");
    try std.testing.expectError(error.InvalidSslCertFile, systemTrustExchange(null));
    try TrustVariables.clear("SSL_CERT_FILE");
    {
        var peer: PeerThread = undefined;
        try peer.start(.{ .tls = .h2 });
        defer peer.stop();
        var list: [std.posix.PATH_MAX]u8 = undefined;
        const directory = try peer.peer.caDirectory(&directory_z);
        try TrustVariables.set("SSL_CERT_DIR", try std.fmt.bufPrint(&list, "{s}:/nonexistent/h2-certs", .{directory}));
        try std.testing.expectError(error.InvalidSslCertDir, systemTrustExchange(null));
        try TrustVariables.set("SSL_CERT_DIR", peer.peer.caPath());
        try std.testing.expectError(error.InvalidSslCertDir, systemTrustExchange(null));
        try TrustVariables.set("SSL_CERT_DIR", "::");
        try std.testing.expectError(error.InvalidSslCertDir, systemTrustExchange(null));
        try TrustVariables.set("SSL_CERT_FILE", peer.peer.caPath());
        try std.testing.expectError(error.InvalidSslCertDir, systemTrustExchange(null));
        try TrustVariables.set("SSL_CERT_FILE", "/nonexistent/h2-ca.pem");
        try TrustVariables.set("SSL_CERT_DIR", directory);
        try std.testing.expectError(error.InvalidSslCertFile, systemTrustExchange(null));
    }
}

test "system trust takes a certificate directory only when it holds a readable subject-hash entry" {
    for ([_][]const u8{ "002c0b4f.0", "ffffffff.12" }) |name| try std.testing.expect(tls_client.isSubjectHashName(name));
    for ([_][]const u8{ "", "002c0b4f", "002c0b4f.", "002c0b4f.r0", "002c0b4f.0x", "002C0B4F.0", "02c0b4f.0", "002c0b4fa.0", "ca-certificates.crt" }) |name| {
        try std.testing.expect(!tls_client.isSubjectHashName(name));
    }

    var peer: PeerThread = undefined;
    try peer.start(.{ .tls = .h2 });
    defer peer.stop();
    var directory_z: [std.posix.PATH_MAX]u8 = undefined;
    try std.testing.expect(tls_client.hashedDirectory(try peer.peer.caDirectory(&directory_z)));
    var bundle_z: [std.posix.PATH_MAX]u8 = undefined;
    const bundle_directory = try std.fmt.bufPrintSentinel(&bundle_z, "{s}", .{std.fs.path.dirname(peer.peer.caPath()).?}, 0);
    try std.testing.expect(!tls_client.hashedDirectory(bundle_directory));
    try std.testing.expect(!tls_client.hashedDirectory("/nonexistent/h2-certs"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tmp_z: [std.posix.PATH_MAX]u8 = undefined;
    const tmp_directory = try std.fmt.bufPrintSentinel(&tmp_z, ".zig-cache/tmp/{s}", .{tmp.sub_path}, 0);
    var dangling_z: [std.posix.PATH_MAX]u8 = undefined;
    const dangling = try std.fmt.bufPrintSentinel(&dangling_z, "{s}/00000000.0", .{tmp_directory}, 0);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink("/nonexistent/h2-ca.pem", dangling));
    try std.testing.expect(!tls_client.hashedDirectory(tmp_directory));
}

test "exchange: macOS trusts SecTrust and ignores SSL_CERT_FILE and SSL_CERT_DIR" {
    if (!os.sec_trust) return error.SkipZigTest;
    var variables = try TrustVariables.isolate();
    defer variables.restore();
    try TrustVariables.set("SSL_CERT_FILE", "/nonexistent/h2-ca.pem");
    try TrustVariables.set("SSL_CERT_DIR", "/nonexistent/h2-certs");
    var client: http.Client = undefined;
    try client.init(std.testing.allocator, std.testing.io, .{ .stream_capacity = 1, .inactivity_ns = std.time.ns_per_s, .connect_timeout_ns = std.time.ns_per_s });
    defer client.deinit();
    _ = try client.addEndpoint("https://127.0.0.1:9/v1");
}

const proxied_names = "DNS:proxied.test";

test "exchange: https through a proxy's CONNECT tunnel, with its credentials" {
    var peer: PeerThread = undefined;
    try peer.start(.{ .tls = .h2, .leaf_names = proxied_names, .url_host = "proxied.test" });
    defer peer.stop();
    const proxy = try Proxy.start(std.testing.allocator, .{ .target_port = peer.peer.port });
    defer proxy.stop();
    var proxy_url: [96]u8 = undefined;
    const outcome = try proxiedExchange(&peer, peer.peer.url(), try proxy.url(&proxy_url, "us%40er:p%3Ass"), "");
    try std.testing.expectEqual(@as(u16, 200), outcome.answered.status);
    var expected: [256]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "CONNECT proxied.test:{d} HTTP/1.1\r\nHost: proxied.test:{d}\r\nProxy-Authorization: Basic dXNAZXI6cDpzcw==\r\n\r\n", .{ peer.peer.port, peer.peer.port }), proxy.firstRequest().?);
}

test "exchange: a proxy's 407, 403 or other refusal ends the setup before any request byte" {
    const Case = struct { status: u16, cause: http.Cause };
    for ([_]Case{
        .{ .status = 407, .cause = .proxy_auth_required },
        .{ .status = 403, .cause = .proxy_refused },
        .{ .status = 502, .cause = .proxy_failed },
    }) |case| {
        const proxy = try Proxy.start(std.testing.allocator, .{ .status = case.status });
        defer proxy.stop();
        var proxy_url: [96]u8 = undefined;
        const outcome = try proxiedExchange(null, "https://proxied.test/v1", try proxy.url(&proxy_url, ""), "");
        try std.testing.expectEqual(http.End{ .cause = case.cause, .request_sent = false }, outcome.failed);
        try std.testing.expectEqualStrings("CONNECT proxied.test:443 HTTP/1.1\r\nHost: proxied.test:443\r\n\r\n", proxy.firstRequest().?);
    }
}

test "exchange: bytes after the proxy's answer fail the tunnel" {
    const proxy = try Proxy.start(std.testing.allocator, .{ .after_answer = "\x16\x03\x03" });
    defer proxy.stop();
    var proxy_url: [96]u8 = undefined;
    const outcome = try proxiedExchange(null, "https://proxied.test/v1", try proxy.url(&proxy_url, ""), "");
    try std.testing.expectEqual(http.End{ .cause = .proxy_failed, .request_sent = false }, outcome.failed);
}

test "exchange: loopback and NO_PROXY hosts connect directly" {
    const proxy = try Proxy.start(std.testing.allocator, .{ .status = 502 });
    defer proxy.stop();
    var proxy_url: [96]u8 = undefined;
    const url = try proxy.url(&proxy_url, "");
    {
        var peer: PeerThread = undefined;
        try peer.start(.{ .tls = .h2 });
        defer peer.stop();
        try std.testing.expectEqual(@as(u16, 200), (try proxiedExchange(&peer, peer.peer.url(), url, "")).answered.status);
    }
    {
        var peer: PeerThread = undefined;
        try peer.start(.{ .tls = .h2, .url_host = "localhost" });
        defer peer.stop();
        try std.testing.expectEqual(@as(u16, 200), (try proxiedExchange(&peer, peer.peer.url(), url, "")).answered.status);
    }
    switch (try proxiedExchange(null, "https://proxied.test/v1", url, "example.com, .test")) {
        .failed => |end| try std.testing.expectEqual(http.End{ .cause = .resolve_failed, .request_sent = false }, end),
        .timed_out => |timed_out| try std.testing.expect(!timed_out.request_sent),
        .answered => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(?[]const u8, null), proxy.firstRequest());
}

test "exchange: a proxy URL Rui cannot use fails Client init, and checkProxy agrees" {
    var response: [64]u8 = undefined;
    var request = exchangeRequest("https://proxied.test/v1", &response);
    request.proxy = .{ .url = "https://proxy.example:443" };
    try std.testing.expectError(error.HttpsProxySchemeUnsupported, http.exchange(std.testing.io, request));
    try std.testing.expectError(error.HttpsProxySchemeUnsupported, http.checkProxy(std.testing.allocator, request.proxy.?));
    request.proxy = .{ .url = "socks5://127.0.0.1:1080" };
    try std.testing.expectError(error.HttpsProxySchemeUnsupported, http.checkProxy(std.testing.allocator, request.proxy.?));
    request.proxy = .{ .url = "http://proxy.example:0" };
    try std.testing.expectError(error.HttpsProxyInvalid, http.exchange(std.testing.io, request));
    try std.testing.expectError(error.HttpsProxyInvalid, http.checkProxy(std.testing.allocator, request.proxy.?));
    try http.checkProxy(std.testing.allocator, .{ .url = "http://user:p%40ss@proxy.example:3128/", .no_proxy = "localhost" });
}

test "exchange: an answer longer than the buffer is refused, as sent" {
    const Respond = struct {
        fn handle(peer: *Peer, stream: *Peer.Stream) void {
            peer.respond(stream, 200, "0123456789");
        }
    };
    var peer: PeerThread = undefined;
    try peer.start(.{ .on_request = Respond.handle });
    defer peer.stop();
    var response: [4]u8 = undefined;
    const outcome = try http.exchange(std.testing.io, exchangeRequest(peer.peer.url(), &response));
    try peer.join();
    try std.testing.expectEqual(http.End{ .cause = .sink_refused, .request_sent = true }, outcome.failed);
}

const SettingsWait = struct {
    const budget = 100 * ns_per_ms;
    var peer: *Peer = undefined;
    var expire: bool = undefined;

    fn release(client: *http.Client, _: u32) http.DriveError!void {
        if (!client.hasConnections() or http.test_access.engineOf(client).connections.usable()[0].state != .awaiting_settings) return;
        peer.pump() catch return error.PollFailed;
        if (expire) TestClock.advance(budget);
    }

    fn cancelled() bool {
        return peer.seen.connections != 0;
    }

    fn check(event: enum { cancel, deadline }) !void {
        peer = try Peer.start(std.testing.allocator, .{ .on_request = hold });
        defer peer.stop();
        expire = event == .deadline;
        http.test_access.before_wait = release;
        defer http.test_access.before_wait = null;
        var response: [64]u8 = undefined;
        var request = exchangeRequest(peer.url(), &response);
        request.total_timeout_ns = budget;
        if (event == .cancel) request.cancelled = cancelled;
        const outcome = http.exchange(TestClock.start(), request);
        try std.testing.expectEqual(@as(u32, 1), peer.seen.connections);
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(3)), peer, firstConnectionClosed);
        try std.testing.expectEqual(@as(u32, 0), peer.seen.requests);
        switch (event) {
            .cancel => try std.testing.expectError(error.Interrupted, outcome),
            .deadline => try std.testing.expect(!(try outcome).timed_out.request_sent),
        }
    }
};

test "exchange: cancellation while waiting for SETTINGS prevents submission" {
    try SettingsWait.check(.cancel);
}

test "exchange: reaching the total deadline while waiting for SETTINGS prevents submission" {
    try SettingsWait.check(.deadline);
}

test "exchange: a partial response can wait only for the remaining budget rounded up" {
    const Partial = http.testing.PartialResponse;
    for (std.enums.values(Partial.Event)) |event| {
        var partial: Partial = undefined;
        try partial.start(event, 200);
        defer partial.stop();
        var response: [64]u8 = undefined;
        var request = exchangeRequest(partial.peer.url(), &response);
        request.total_timeout_ns = Partial.budget_ns;
        request.cancelled = Partial.cancelled;
        const outcome = http.exchange(partial.io, request);
        try partial.expectWaitAfterHead(if (event == .shorten) 20 else null);
        switch (event) {
            .cancel => try std.testing.expectError(error.Interrupted, outcome),
            .deadline, .shorten => try std.testing.expect((try outcome).timed_out.request_sent),
        }
    }
}

test "exchange: an exhausted budget prevents even the initial connection" {
    const peer = try Peer.start(std.testing.allocator, .{});
    defer peer.stop();
    var response: [64]u8 = undefined;
    var request = exchangeRequest(peer.url(), &response);
    request.total_timeout_ns = 0;
    const outcome = try http.exchange(TestClock.start(), request);
    try std.testing.expect(!outcome.timed_out.request_sent);
    try peer.pump();
    try std.testing.expectEqual(@as(u32, 0), peer.seen.connections);
}

test "exchange: a completed answer wins over cancellation observed after delivery" {
    const Cancel = struct {
        var response: [64]u8 = @splat(0);

        fn cancelled() bool {
            return response[0] != 0;
        }
    };
    var peer: PeerThread = undefined;
    try peer.start(.{});
    defer peer.stop();
    var request = exchangeRequest(peer.peer.url(), &Cancel.response);
    request.cancelled = Cancel.cancelled;
    const outcome = try http.exchange(std.testing.io, request);
    try peer.join();
    try std.testing.expect(Cancel.cancelled());
    try std.testing.expectEqualStrings("ok", outcome.answered.body);
}

test "exchange: the total deadline ends a request the peer never answers" {
    var peer: PeerThread = undefined;
    try peer.start(.{ .on_request = hold });
    defer peer.stop();
    var response: [64]u8 = undefined;
    var request = exchangeRequest(peer.peer.url(), &response);
    request.total_timeout_ns = 300 * ns_per_ms;
    const started = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
    const outcome = try http.exchange(std.testing.io, request);
    const elapsed = std.Io.Clock.awake.now(std.testing.io).nanoseconds - started;
    try peer.join();
    try std.testing.expect(outcome.timed_out.request_sent);
    try std.testing.expect(elapsed >= 300 * ns_per_ms);
    try std.testing.expectEqual(@as(usize, 1), peer.streams().len);
}

test "exchange: cancellation stops a request in flight" {
    const Cancel = struct {
        var requested: std.atomic.Value(bool) = .init(false);
        fn handle(_: *Peer, _: *Peer.Stream) void {
            requested.store(true, .release);
        }
        fn cancelled() bool {
            return requested.load(.acquire);
        }
    };
    var peer: PeerThread = undefined;
    try peer.start(.{ .on_request = Cancel.handle });
    defer peer.stop();
    var response: [64]u8 = undefined;
    var request = exchangeRequest(peer.peer.url(), &response);
    request.cancelled = Cancel.cancelled;
    try std.testing.expectError(error.Interrupted, http.exchange(std.testing.io, request));
    try peer.join();
    try std.testing.expectEqual(@as(usize, 1), peer.streams().len);
}

test "exchange: a refused connection is positive evidence nothing was sent" {
    const peer = try Peer.start(std.testing.allocator, .{});
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "{s}", .{peer.url()});
    peer.stop();
    var response: [64]u8 = undefined;
    const outcome = try http.exchange(std.testing.io, exchangeRequest(url, &response));
    try std.testing.expectEqual(http.End{ .cause = .connect_failed, .request_sent = false }, outcome.failed);
    try std.testing.expectError(error.InvalidUrl, http.exchange(std.testing.io, exchangeRequest("://", &response)));
}

test "a sparse client keeps every stream across table growth and drains the last connection" {
    const harness = try Harness.create(.{ .capacity = 100_000, .peer = .{ .max_concurrent_streams = 1, .on_request = hold } });
    defer harness.destroy();
    const count = Engine.growth_step + 1;
    var streams: [count]http.Stream = @splat(.idle);
    var sinks: [count][8]u8 = undefined;
    try std.testing.expect(!harness.client.hasConnections());
    try harness.launch(&streams[0], bytesRequest(harness.endpoint, "x", &sinks[0]));
    try harness.runUntilPeerStreams(1);
    for (streams[1..], sinks[1..]) |*stream, *sink| try harness.launch(stream, bytesRequest(harness.endpoint, "x", sink));
    try harness.runUntilPeerStreams(count);
    try std.testing.expectEqual(@as(u32, count), harness.peer.seen.connections);
    harness.client.retireConnections(harness.endpoint);
    try std.testing.expect(harness.client.hasConnections());

    for (harness.peer.streams.items) |stream| harness.peer.respond(stream, 200, "ok");
    try harness.runUntilFinished(count);
    for (0..count) |_| {
        const stream = harness.client.nextFinished().?;
        try std.testing.expectEqual(http.End{ .cause = .complete, .request_sent = true }, stream.end().?);
        stream.deinit();
    }
    for (&sinks) |*sink| try std.testing.expectEqualStrings("ok", sink[0..2]);
    try std.testing.expect(!harness.client.hasConnections());
}
