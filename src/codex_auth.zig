const diagnostic = @import("diagnostic.zig");
const facts = @import("provider_diagnostics.zig");
const transport_policy = @import("transport_policy.zig");
const std = @import("std");
const credentials = @import("codex_credentials.zig");
const policy = @import("codex_credential_policy.zig");
const wire = @import("codex_token_wire.zig");
const plan_wire = @import("chatgpt_plan_wire.zig");
const pages = @import("os/pages.zig");

const http = @import("http");

pub const issuer = wire.issuer;
pub const client_id = wire.client_id;
pub const fixture_access_token = policy.fixture_access_token;
pub const fixture_id_token = policy.fixture_id_token;
pub const fixture_account_id = policy.fixture_account_id;
pub const response_limit = wire.response_limit;
pub const loginRecord = wire.loginRecord;
pub const LocalStatus = policy.LocalStatus;
pub const Tokens = wire.Tokens;

pub const failureCode = policy.failureCode;

pub const nowSeconds = credentials.nowSeconds;

pub const Work = struct {
    credentials: credentials.Scratch = undefined,
    claims: policy.ClaimScratch = undefined,
};

pub const Login = struct {
    work: Work = undefined,
    tokens: Tokens = undefined,
    record: credentials.Record = undefined,
};

pub const Wire = enum {
    codex_device,
    chatgpt_plan,

    fn refreshRequest(self: Wire, current: *const credentials.Record, buffer: []u8) !wire.Request {
        return switch (self) {
            .codex_device => wire.refreshRequest(current, buffer),
            .chatgpt_plan => plan_wire.refreshRequest(current, buffer),
        };
    }

    fn parseRefreshResponse(self: Wire, current: *const credentials.Record, status: u16, json: []const u8, refreshed_at: i64, replacement: *credentials.Record, scratch: *wire.Scratch) !void {
        return switch (self) {
            .codex_device => wire.parseRefreshResponse(current, status, json, refreshed_at, replacement, scratch),
            .chatgpt_plan => plan_wire.parseRefreshResponse(current, status, json, refreshed_at, replacement, scratch),
        };
    }
};

pub const Source = struct {
    path: []const u8,
    wire: Wire,
    refresh: RefreshTarget = .issuer,

    pub const RefreshTarget = union(enum) {
        issuer,
        synthetic,
        fixture_endpoint: []const u8,
    };

    pub fn fixture(self: Source) bool {
        return self.refresh != .issuer;
    }

    fn synthetic(self: Source) bool {
        return self.refresh == .synthetic;
    }
};

pub fn localStatus(path: []const u8, now_seconds: i64) !LocalStatus {
    var shown: Shown = undefined;
    try localSignIn(path, now_seconds, &shown);
    return shown.status;
}

pub const Shown = struct {
    status: LocalStatus,
    email: policy.Email = .{},
    expires_at: i64 = 0,
};

pub fn localSignIn(path: []const u8, now_seconds: i64, shown: *Shown) !void {
    shown.* = .{ .status = .missing };
    const mapped = try pages.Mapped(Work).map();
    defer mapped.unmap();
    const work = mapped.value;
    const record = &work.credentials.current;
    defer std.crypto.secureZero(u8, std.mem.asBytes(record));
    if (!try credentials.readSnapshotInto(path, record, &work.credentials)) return;
    shown.status = try policy.localStatus(record, now_seconds, &work.claims);
    if (!shown.status.usable()) return;
    shown.expires_at = record.expires_at;
    policy.emailOf(record.id_token.slice(), &work.claims, &shown.email) catch {};
}

pub fn acquireInto(io: std.Io, source: Source, destination: *credentials.Lease, evidence: *diagnostic.Evidence) !void {
    evidence.* = .{ .primary = .{ .cause = .{ .credential = .unknown }, .effect = .excluded }, .capture = .inapplicable };
    const mapped = try pages.Mapped(Work).map();
    defer mapped.unmap();
    const work = mapped.value;
    try credentials.acquireInto(source.path, destination, &work.credentials, .{
        .io = io,
        .synthetic = source.synthetic(),
        .fixture_endpoint = source.refresh == .fixture_endpoint,
        .claims = &work.claims,
    }, evidence, .{ .io = io, .source = source, .evidence = evidence }, exchangeGeneration);
}

fn exchangeGeneration(context: anytype, generation: u64) !void {
    _ = try exchangeAt(context.io, context.source, generation, context.evidence);
}

pub fn forceRefresh(io: std.Io, source: Source, expected_generation: u64, evidence: *diagnostic.Evidence) !bool {
    evidence.* = .{ .capture = .inapplicable };
    return exchangeAt(io, source, expected_generation, evidence);
}

const Refresh = struct {
    credentials: credentials.Scratch = undefined,
    replacement: credentials.Record = undefined,
    wire: wire.Scratch = undefined,
    response: Response = undefined,
    body: [32 * 1024]u8 = undefined,
};

fn exchangeAt(io: std.Io, source: Source, expected_generation: u64, evidence: *diagnostic.Evidence) !bool {
    evidence.renewal = .{ .cause = .{ .credential = .renewal }, .effect = .excluded };
    const mapped = try pages.Mapped(Refresh).map();
    defer mapped.unmap();
    const room = mapped.value;
    const Context = struct { io: std.Io, source: Source, room: *Refresh, evidence: *diagnostic.Evidence };
    return credentials.exchangeObserved(source.path, expected_generation, &room.credentials, &room.replacement, evidence, Context{ .evidence = evidence, .io = io, .source = source, .room = room }, struct {
        fn exchange(context: Context, current: *const credentials.Record, replacement: *credentials.Record) !void {
            try policy.validateSelected(current, context.source.synthetic(), &context.room.wire.claims);
            if (context.source.synthetic()) {
                replacement.* = current.*;
                try policy.apply(replacement, .replacement_ready);
                replacement.refreshed_at = nowSeconds(context.io);
            } else try refresh(context.io, context.source, current, replacement, context.room, &context.evidence.renewal.?);
        }
    }.exchange);
}

test "an acquired or forced refresh that cannot reach the issuer says so and makes the next lease renew first" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(io, "private", .{ .permissions = .fromMode(0o700) });
    private.close(io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/private/chatgpt.json", .{root[0..root_len]});
    var record: credentials.Record = .{ .generation = 0, .account_id = .{}, .id_token = .{}, .access_token = .{}, .refresh_token = .{}, .expires_at = 4_102_444_800, .refreshed_at = 1 };
    try record.account_id.set("plan-subject");
    try record.id_token.set("e30.eyJzdWIiOiJwbGFuLXN1YmplY3QifQ.c2ln");
    try record.access_token.set(fixture_access_token);
    try record.refresh_token.set("test-refresh");
    try record.client_id.set(policy.fixture_client_id);
    var scratch: credentials.Scratch = undefined;
    try credentials.install(path, &record, null, &scratch);

    var url: [64]u8 = undefined;
    const source: Source = .{ .path = path, .wire = .chatgpt_plan, .refresh = .{ .fixture_endpoint = try testUrl(&url, try @import("socket_fixture.zig").refusedPort()) } };
    var lease: credentials.Lease = undefined;
    var first: diagnostic.Evidence = .{};
    try acquireInto(io, source, &lease, &first);
    lease.release();
    for ([_]bool{ true, false, false }) |forced| {
        var evidence: diagnostic.Evidence = .{};
        if (forced)
            try std.testing.expectError(error.RefreshUnreachable, forceRefresh(io, source, 1, &evidence))
        else
            try std.testing.expectError(error.RefreshUnreachable, acquireInto(io, source, &lease, &evidence));
        try std.testing.expectEqualDeep(diagnostic.Fact{ .cause = .{ .transport = .connection }, .effect = .excluded }, evidence.renewal.?);
    }
}

test "a forced refresh runs only for the rejected lease's unchanged generation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(io, "private", .{ .permissions = .fromMode(0o700) });
    private.close(io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/private/codex.json", .{root[0..root_len]});
    var record: credentials.Record = .{
        .generation = 0,
        .account_id = .{},
        .id_token = .{},
        .access_token = .{},
        .refresh_token = .{},
        .expires_at = 4_102_444_800,
        .refreshed_at = 100,
    };
    try record.account_id.set(fixture_account_id);
    try record.id_token.set(fixture_id_token);
    try record.access_token.set(fixture_access_token);
    try record.refresh_token.set("synthetic-refresh");
    var scratch: credentials.Scratch = undefined;
    const committed = &scratch.current;
    try credentials.install(path, &record, null, &scratch);
    try credentials.loadInto(path, committed, &scratch);
    try std.testing.expectEqual(@as(u64, 1), committed.generation);

    const source: Source = .{ .path = path, .wire = .codex_device, .refresh = .synthetic };
    var evidence: diagnostic.Evidence = .{};
    try std.testing.expect(try forceRefresh(io, source, 1, &evidence));
    try std.testing.expectEqualDeep(diagnostic.Fact{ .cause = .unknown, .effect = .committed }, evidence.renewal.?);
    try credentials.loadInto(path, committed, &scratch);
    try std.testing.expectEqual(@as(u64, 2), committed.generation);
    try std.testing.expectEqual(policy.State.ready, committed.state);
    try std.testing.expectEqualStrings(fixture_account_id, committed.account_id.slice());
    try std.testing.expect(!try forceRefresh(io, source, 1, &evidence));
    try std.testing.expectEqualDeep(diagnostic.Fact{ .cause = .unknown, .effect = .excluded }, evidence.renewal.?);
    try credentials.loadInto(path, committed, &scratch);
    try std.testing.expectEqual(@as(u64, 2), committed.generation);

    record.generation = 2;
    record.state = .refresh_pending;
    var pending_file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    var serialized: [policy.max_file_bytes]u8 = undefined;
    try pending_file.writeStreamingAll(io, try policy.encode(&record, &serialized));
    pending_file.close(io);
    try std.testing.expectError(error.RefreshRequiresLogin, forceRefresh(io, source, 2, &evidence));
    try std.testing.expectEqualDeep(diagnostic.Fact{ .cause = .{ .credential = .login_required }, .effect = .excluded }, evidence.renewal.?);
    try std.testing.expectEqualStrings("provider_sign_in_required", failureCode(error.RefreshRequiresLogin));
}

pub const Response = struct {
    bytes: [response_limit]u8 = undefined,
    len: usize = 0,
    request_not_sent: bool = true,
    may_reconnect: bool = false,
    cause: diagnostic.Cause = .{ .transport = .unknown },

    fn failure(self: *const Response) diagnostic.Fact {
        return .{ .cause = self.cause, .effect = if (self.request_not_sent) .excluded else .possible };
    }
};

pub fn post(io: std.Io, request: wire.Request, response: *Response, cancelled: ?*const fn () bool) !u16 {
    return postWithProtocol(io, request, response, cancelled, .negotiated);
}

fn postWithProtocol(io: std.Io, request: wire.Request, response: *Response, cancelled: ?*const fn () bool, requirement: http.ProtocolRequirement) !u16 {
    response.* = .{};
    if (cancelled) |check| if (check()) return error.LoginInterrupted;
    const fields = [_]http.Field{.{ .name = "content-type", .value = request.content_type }};
    const outcome = http.exchange(io, .{
        .url = request.url,
        .fields = &fields,
        .body = request.body,
        .response = &response.bytes,
        .trust = .system,
        .proxy = http.proxyFromEnvironment(),
        .connect_timeout_ns = 15 * std.time.ns_per_s,
        .total_timeout_ns = 60 * std.time.ns_per_s,
        .cancelled = cancelled,
        .protocol_requirement = requirement,
    }) catch |err| {
        response.cause = .{ .transport = switch (err) {
            error.HttpsProxyInvalid, error.HttpsProxySchemeUnsupported => .proxy,
            error.InvalidSslCertFile, error.InvalidSslCertDir, error.TrustUnavailable, error.InvalidCaFile => .trust,
            else => .unknown,
        } };
        switch (err) {
            error.InvalidUrl, error.CleartextNotLoopback => return error.TransportFailed,
            error.HttpsProxyInvalid, error.HttpsProxySchemeUnsupported => |proxy| return proxy,
            error.OutOfMemory, error.SystemResources, error.TooManyEndpoints, error.TrustUnavailable, error.InvalidCaFile, error.InvalidRequest => return error.TransportInitializationFailed,
            error.InvalidSslCertFile, error.InvalidSslCertDir => |trust| return trust,
            error.Interrupted => {
                response.request_not_sent = false;
                return error.LoginInterrupted;
            },
            error.PollFailed => {
                response.request_not_sent = false;
                return error.TransportFailed;
            },
        }
    };
    switch (outcome) {
        .answered => |answer| {
            response.request_not_sent = false;
            response.len = answer.body.len;
            if (cancelled) |check| if (check()) return error.LoginInterrupted;
            return answer.status;
        },
        .failed => |end| {
            response.cause = facts.transport(end.cause);
            response.request_not_sent = !end.request_sent;
            response.may_reconnect = transport_policy.mayReconnect(facts.policyCause(end.cause));
            return if (end.cause == .sink_refused) error.ResponseTooLong else error.TransportFailed;
        },
        .timed_out => |timed_out| {
            response.cause = .{ .transport = .timeout };
            response.request_not_sent = !timed_out.request_sent;
            response.may_reconnect = true;
            return error.TransportFailed;
        },
    }
}

const json_request = wire.Request{ .url = "", .content_type = "application/json", .body = "synthetic" };

fn testUrl(buffer: []u8, port: u16) ![]const u8 {
    return std.fmt.bufPrint(buffer, "http://127.0.0.1:{d}/oauth/token", .{port});
}

test "refresh transport requires positive evidence that no request was sent" {
    const io = std.testing.io;
    var answer: Response = .{};
    var request = json_request;
    request.url = "://";
    try std.testing.expectError(error.TransportFailed, postWithProtocol(io, request, &answer, null, .h2_required));
    try std.testing.expect(answer.request_not_sent);

    var url: [64]u8 = undefined;
    request.url = try testUrl(&url, try @import("socket_fixture.zig").refusedPort());
    answer.request_not_sent = false;
    try std.testing.expectError(error.TransportFailed, postWithProtocol(io, request, &answer, null, .h2_required));
    try std.testing.expect(answer.request_not_sent);
}

const RawPeer = struct {
    fn run(server: *std.Io.net.Server, greeting: []const u8, until: []const u8, reply: []const u8) bool {
        const io = std.testing.io;
        const peer = server.accept(io) catch return false;
        defer peer.close(io);
        var writer = peer.writer(io, &.{});
        writer.interface.writeAll(greeting) catch return false;
        var received: [4096]u8 = undefined;
        var used: usize = 0;
        while (used < received.len) {
            var data = [_][]u8{received[used..]};
            const count = (peer.readWithControl(io, &data, &.{}) catch return false).data_len;
            if (count == 0) return false;
            used += count;
            if (std.mem.indexOf(u8, received[0..used], until) != null) {
                if (reply.len == 0) return true;
                writer.interface.writeAll(reply) catch return true;
                while (true) {
                    var rest = [_][]u8{&received};
                    const drained = (peer.readWithControl(io, &rest, &.{}) catch return true).data_len;
                    if (drained == 0) return true;
                }
            }
        }
        return false;
    }

    fn exchangeWith(greeting: []const u8, until: []const u8, reply: []const u8, answer: *Response) !struct { anyerror!u16, bool } {
        const io = std.testing.io;
        var listener = try (try std.Io.net.IpAddress.parseLiteral("127.0.0.1:0")).listen(io, .{});
        defer listener.deinit(io);
        var url: [64]u8 = undefined;
        var request = json_request;
        request.url = try testUrl(&url, listener.socket.address.getPort());
        var peer = try std.Io.concurrent(io, run, .{ &listener, greeting, until, reply });
        const outcome = postWithProtocol(io, request, answer, null, .h2_required);
        return .{ outcome, peer.cancel(io) };
    }
};

const preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
const empty_settings = [_]u8{ 0, 0, 0, 4, 0, 0, 0, 0, 0 };

test "refresh transport keeps not-sent evidence when the peer goes before it is ready" {
    var answer: Response = .{};
    const outcome, const saw = try RawPeer.exchangeWith("", preface, "", &answer);
    try std.testing.expect(saw);
    try std.testing.expectError(error.TransportFailed, outcome);
    try std.testing.expect(answer.request_not_sent);
}

test "refresh transport retains sent evidence when the peer loses its reply" {
    var answer: Response = .{};
    const outcome, const saw = try RawPeer.exchangeWith(&empty_settings, "synthetic", "", &answer);
    try std.testing.expect(saw);
    try std.testing.expectError(error.TransportFailed, outcome);
    try std.testing.expect(!answer.request_not_sent);
    try std.testing.expectEqual(diagnostic.Effect.possible, answer.failure().effect);
}

test "device login cancellation rejects before a provider request" {
    const cancelled = struct {
        fn yes() bool {
            return true;
        }
    }.yes;
    var tokens: Tokens = undefined;
    try std.testing.expectError(error.LoginInterrupted, login(std.testing.io, struct {
        fn display(_: []const u8) !void {}
    }.display, cancelled, &tokens));
}

const Device = struct {
    response: Response = undefined,
    start: wire.DeviceStart = undefined,
    form: [32 * 1024]u8 = undefined,
    arena: [wire.wire_arena_bytes]u8 = undefined,
};

pub fn login(io: std.Io, callback: anytype, cancelled: *const fn () bool, tokens: *Tokens) !void {
    const mapped = try pages.Mapped(Device).map();
    defer mapped.unmap();
    const room = mapped.value;
    const answer = &room.response;
    const device = &room.start;
    defer std.crypto.secureZero(u8, std.mem.asBytes(device));
    {
        defer std.crypto.secureZero(u8, std.mem.asBytes(answer));
        const begin_status = try post(io, wire.device_start, answer, cancelled);
        try wire.parseDeviceStart(begin_status, answer.bytes[0..answer.len], &room.arena, device);
    }
    try callback(device.userCode());

    const started = std.Io.Clock.Timestamp.now(io, .boot);
    const deadline_ns = 15 * std.time.ns_per_min;
    while (true) {
        if (cancelled()) return error.LoginInterrupted;
        const elapsed = started.durationTo(std.Io.Clock.Timestamp.now(io, .boot)).raw.nanoseconds;
        if (elapsed >= deadline_ns) return error.LoginExpired;
        defer std.crypto.secureZero(u8, std.mem.asBytes(answer));
        const answer_status = try post(io, device.pollRequest(), answer, cancelled);
        if (try wire.classifyPoll(answer_status, answer.bytes[0..answer.len]) == .pending) {
            const remaining = deadline_ns - started.durationTo(std.Io.Clock.Timestamp.now(io, .boot)).raw.nanoseconds;
            if (remaining <= 0) return error.LoginExpired;
            var waiting = @min(@as(i96, device.interval_seconds) * std.time.ns_per_s, remaining);
            while (waiting > 0) {
                if (cancelled()) return error.LoginInterrupted;
                const slice = @min(waiting, 100 * std.time.ns_per_ms);
                io.sleep(.fromNanoseconds(slice), .awake) catch |err| {
                    if (cancelled()) return error.LoginInterrupted;
                    return err;
                };
                waiting -= slice;
            }
            continue;
        }
        defer std.crypto.secureZero(u8, &room.form);
        const exchange = try wire.grantExchangeRequest(answer.bytes[0..answer.len], &room.form, &room.arena);
        const exchange_status = try post(io, exchange, answer, cancelled);
        return wire.parseTokenResponse(exchange_status, answer.bytes[0..answer.len], &room.arena, tokens);
    }
}

fn refresh(io: std.Io, source: Source, current: *const credentials.Record, replacement: *credentials.Record, room: *Refresh, fact: *diagnostic.Fact) !void {
    fact.cause = .{ .credential = .renewal };
    defer std.crypto.secureZero(u8, &room.body);
    const answer = &room.response;
    defer std.crypto.secureZero(u8, std.mem.asBytes(answer));
    var request = source.wire.refreshRequest(current, &room.body) catch return error.RefreshRequestNotSent;
    switch (source.refresh) {
        .issuer => {},
        .fixture_endpoint => |url| {
            policy.requireFixtureClient(current) catch return error.RefreshRequestNotSent;
            request.url = url;
        },
        .synthetic => unreachable,
    }
    const status = postWithProtocol(io, request, answer, null, .h2_required) catch |err| {
        fact.* = answer.failure();
        if (answer.request_not_sent) return if (answer.may_reconnect) error.RefreshUnreachable else error.RefreshRequestNotSent;
        return err;
    };
    fact.* = if (status >= 200 and status < 300)
        .{ .effect = .answered, .status = status, .cause = .{ .credential = .validation } }
    else
        facts.answered(status);
    try source.wire.parseRefreshResponse(current, status, answer.bytes[0..answer.len], nowSeconds(io), replacement, &room.wire);
}
