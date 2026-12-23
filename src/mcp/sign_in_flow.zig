const std = @import("std");
const Challenge = @import("../oauth/challenge.zig").Challenge;
const Transport = @import("Transport.zig");
const Exchange = @import("Exchange.zig");
const post = @import("post.zig");
const grant_http = @import("grant_http.zig");
const http = @import("http");
const os = @import("os");
const Bounded = @import("../bounded.zig").Bounded;
const authorize = @import("../oauth/authorize.zig");
const discovery = @import("../oauth/discovery.zig");
const registration = @import("../oauth/registration.zig");
const grant = @import("../oauth/grant.zig");
const loopback = @import("../oauth/loopback.zig");
const credentials = @import("../codex_credentials.zig");
const auth_file = @import("auth_file.zig");
const auth_record = @import("auth_record.zig");
const scopes = @import("../oauth/scope.zig");

const response_limit = 64 * 1024;
const Url = Bounded(auth_record.max_url_bytes);
pub const max_link_bytes = 8 * 1024;

pub const wait_minutes = 30;

pub const Net = struct {
    cancelled: ?*const fn () bool = null,
    trust: http.Trust = .system,
    proxy: ?http.Proxy = null,
    connect_ns: u64 = 15 * std.time.ns_per_s,
    total_ns: u64 = 60 * std.time.ns_per_s,
};

pub const Room = struct {
    response: [response_limit]u8,
    arena: [4 * response_limit]u8,
    form: [8 * 1024]u8,
    authorization: [grant.max_authorization_bytes]u8,
    decoded: [8 * 1024]u8,
    file: auth_file.Scratch,
    record: auth_record.Record,
    previous: auth_record.Record,

    fn wipe(self: *Room) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
    }
};

pub const Pending = struct {
    resource: Url = .{},
    issuer: Url = .{},
    client_id: Bounded(auth_record.max_client_bytes) = .{},
    client_secret: Bounded(auth_record.max_client_bytes) = .{},
    auth_method: grant.AuthMethod = .none,
    token_endpoint: Url = .{},
    revocation_endpoint: Url = .{},
    scope: Bounded(auth_record.max_scope_bytes) = .{},
    authorization_endpoint: Bounded(auth_record.max_url_bytes) = .{},
    promised_iss: bool = false,
    port: u16,
    state: authorize.Secret,
    verifier: authorize.Secret,

    fn client(self: *const Pending) grant.Client {
        return .{ .id = self.client_id.slice(), .secret = if (self.client_secret.len == 0) null else self.client_secret.slice(), .method = self.auth_method };
    }

    fn registration(self: *const Pending) auth_record.Registration {
        return .{
            .resource = self.resource.slice(),
            .issuer = self.issuer.slice(),
            .client = self.client(),
            .token_endpoint = self.token_endpoint.slice(),
            .revocation_endpoint = self.revocation_endpoint.slice(),
            .scope = self.scope.slice(),
        };
    }

    pub fn wipe(self: *Pending) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
    }

    pub fn link(self: *const Pending, buffer: *[max_link_bytes]u8) error{LinkTooLong}![]const u8 {
        var writer: std.Io.Writer = .fixed(buffer);
        self.writeLink(&writer) catch return error.LinkTooLong;
        return writer.buffered();
    }

    fn writeLink(self: *const Pending, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const endpoint = self.authorization_endpoint.slice();
        try writer.writeAll(endpoint);
        try writer.writeByte(if (std.mem.indexOfScalar(u8, endpoint, '?') == null) '?' else '&');
        try writer.writeAll("response_type=code");
        try authorize.param(writer, "&client_id=", self.client_id.slice());
        try authorize.redirectParam(writer, "&redirect_uri=", self.port);
        try authorize.param(writer, "&code_challenge=", &authorize.s256(&self.verifier));
        try writer.writeAll("&code_challenge_method=S256");
        try authorize.param(writer, "&state=", &self.state);
        try authorize.param(writer, "&resource=", self.resource.slice());
        if (self.scope.len != 0) try authorize.param(writer, "&scope=", self.scope.slice());
    }
};

pub const More = struct { scope: ?[]const u8 = null, record: ?[]const u8 = null };

pub const BeginError = discovery.MetadataError || error{
    InvalidScope,
    Unreadable,
    NoMetadata,
    NoRegistration,
    RegistrationRefused,
    ClientAuthUnsupported,
    InvalidUrl,
    TooLong,
};

const ServerFacts = struct {
    secret_method: ?grant.AuthMethod,
    registration_endpoint: Url,
    has_registration_endpoint: bool,
    client_id_metadata: bool,
};

fn probe(io: std.Io, configured: []const u8, net: Net, room: *Room, arena: std.mem.Allocator) !Challenge {
    var transport: Transport = undefined;
    try transport.init(std.heap.page_allocator, io, .{ .stream_capacity = 1, .trust = net.trust, .proxy = net.proxy, .connect_timeout_ns = net.connect_ns });
    defer transport.deinit();
    const server: Transport.Server = .{ .transport = &transport, .endpoint = try transport.addServer(configured), .bearer_token = "" };
    var writer: std.Io.Writer = .fixed(&room.form);
    const request = try post.writeList(&writer, server.bearer_token, post.rui, 1, null);
    var exchange: Exchange = undefined;
    try exchange.init(server, request, null);
    defer exchange.deinit();
    const start = std.Io.Clock.awake.now(io).nanoseconds;
    while (true) {
        if (net.cancelled) |cancelled| if (cancelled()) return error.Interrupted;
        const elapsed = std.Io.Clock.awake.now(io).nanoseconds - start;
        if (elapsed >= net.total_ns) return error.TimedOut;
        switch (try exchange.advance()) {
            .waiting => try transport.client.wait(@intCast(@min(100, @divFloor(net.total_ns - elapsed, std.time.ns_per_ms)))),
            .head => |head| {
                if (head.status != 401) return .{};
                var challenge = head.challenge orelse return .{};
                if (challenge.resource_metadata) |url| challenge.resource_metadata = try arena.dupe(u8, url);
                if (challenge.scope) |scope| challenge.scope = try arena.dupe(u8, scope);
                return challenge;
            },
            .body, .end => unreachable,
        }
    }
}

fn discoverResource(io: std.Io, configured: []const u8, more: More, net: Net, room: *Room, arena: std.mem.Allocator, pending: *Pending) BeginError!void {
    const challenge = probe(io, configured, net, room, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => Challenge{},
    };
    const resource_urls = try discovery.resourceMetadataUrls(configured, challenge.resource_metadata);
    const resource = for (0..resource_urls.len) |index| {
        const body = get(io, resource_urls.get(index), net, room) orelse continue;
        break discovery.readResource(arena, configured, body) catch |err| switch (err) {
            error.InvalidMetadata => continue,
            else => |other| return other,
        };
    } else return error.NoMetadata;

    if (challenge.resource_metadata != null and !std.mem.eql(u8, configured, resource.resource)) return error.ResourceMismatch;
    try fill(&pending.resource, resource.resource);
    try fill(&pending.issuer, resource.issuer);
    var scope_writer: std.Io.Writer = .fixed(&room.form);
    discovery.firstScope(&scope_writer, challenge.scope, if (more.scope == null) resource.scopes_supported else null) catch return error.TooLong;
    var buffer: [auth_record.max_scope_bytes]u8 = undefined;
    try fill(&pending.scope, try scopes.unite(&buffer, &.{ try grantedScope(more.record, room), more.scope orelse "", scope_writer.buffered() }));
}

fn grantedScope(path: ?[]const u8, room: *Room) error{Unreadable}![]const u8 {
    const saved = auth_file.read(path orelse return "", &room.file) catch |err| switch (err) {
        error.InvalidRecord => return "",
        else => return error.Unreadable,
    };
    const record = saved orelse return "";
    return if (record.signedOut()) "" else record.scope.slice();
}

fn discoverServer(io: std.Io, configured: []const u8, net: Net, room: *Room, arena: std.mem.Allocator, pending: *Pending) BeginError!ServerFacts {
    const server_urls = discovery.serverMetadataUrls(pending.issuer.slice()) catch return error.InvalidUrl;
    const server = for (0..server_urls.len) |index| {
        const body = get(io, server_urls.get(index), net, room) orelse continue;
        break discovery.readServer(arena, configured, pending.issuer.slice(), body) catch |err| switch (err) {
            error.InvalidMetadata => continue,
            else => |other| return other,
        };
    } else return error.NoMetadata;
    try fill(&pending.token_endpoint, server.token_endpoint);
    if (server.revocation_endpoint) |at| try fill(&pending.revocation_endpoint, at);
    try fill(&pending.authorization_endpoint, server.authorization_endpoint);
    pending.promised_iss = server.iss_in_response;
    var facts: ServerFacts = .{
        .secret_method = grant.authMethod(true, server.auth_methods),
        .registration_endpoint = .{},
        .has_registration_endpoint = server.registration_endpoint != null,
        .client_id_metadata = server.client_id_metadata,
    };
    if (server.registration_endpoint) |at| try fill(&facts.registration_endpoint, at);
    return facts;
}

fn begin(io: std.Io, configured: []const u8, client: ?grant.Client, more: More, port: u16, random: *const [2 * authorize.secret_bytes]u8, net: Net, room: *Room, pending: *Pending) BeginError!void {
    defer room.wipe();
    if (more.scope) |scope| if (!scopes.valid(scope)) return error.InvalidScope;
    pending.* = .{
        .port = port,
        .state = authorize.secret(random[0..authorize.secret_bytes]),
        .verifier = authorize.secret(random[authorize.secret_bytes..]),
    };
    var arena: std.heap.FixedBufferAllocator = .init(&room.arena);
    try discoverResource(io, configured, more, net, room, arena.allocator(), pending);
    const server = try discoverServer(io, configured, net, room, arena.allocator(), pending);

    const source: registration.Source = switch (registration.choose(client != null, .{ .client_id_metadata = server.client_id_metadata, .registration_endpoint = server.has_registration_endpoint }) orelse return error.NoRegistration) {
        .configured => .{ .configured = client.? },
        .metadata_document => .metadata_document,
        .dynamic => dynamic: {
            var request: std.Io.Writer = .fixed(&room.form);
            registration.writeRequest(&request) catch return error.TooLong;
            const fields = [_]http.Field{.{ .name = "content-type", .value = "application/json" }};
            const answer = send(io, .{ .url = server.registration_endpoint.slice(), .fields = &fields, .body = request.buffered() }, net, room) orelse return error.RegistrationRefused;
            break :dynamic .{ .registered = registration.readAnswer(arena.allocator(), answer.status, answer.body) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.RegistrationRefused,
            } };
        },
    };
    const chosen = try registration.client(source, server.secret_method);
    try fill(&pending.client_id, chosen.id);
    if (chosen.secret) |secret| try fill(&pending.client_secret, secret);
    pending.auth_method = chosen.method;
}

pub const FinishError = error{
    NotCallbackAddress,
    InvalidCallback,
    StateMismatch,
    IssuerMismatch,
    IssuerMissing,
    MissingCode,
    Declined,
    Unanswered,
    InvalidGrant,
    InvalidClient,
    Refused,
    Unavailable,
    InvalidAnswer,
    OutOfMemory,
    TooLong,
    NotStored,
};

pub fn finish(io: std.Io, pending: *Pending, received: []const u8, path: []const u8, net: Net, room: *Room, now_seconds: i64) FinishError!void {
    defer room.wipe();
    const query = try authorize.callbackQuery(pending.port, &pending.state, received);
    defer pending.wipe();
    const callback = try grant.readCallback(query, pending.issuer.slice(), pending.promised_iss, &room.decoded);
    const code = switch (callback) {
        .code => |code| code,
        .refused => return error.Declined,
    };
    room.previous = if (auth_file.read(path, &room.file) catch null) |previous| previous.* else .{ .generation = 0 };
    const form = grant.exchange(pending.client(), code, &pending.verifier, pending.port, pending.resource.slice(), &room.form, &room.authorization) catch return error.TooLong;
    var fields: [2]http.Field = undefined;
    const answer = send(io, .{ .url = pending.token_endpoint.slice(), .fields = grant_http.formFields(form, &fields), .body = form.body }, net, room) orelse return error.Unanswered;
    var arena: std.heap.FixedBufferAllocator = .init(&room.arena);
    const tokens = try grant.readTokens(arena.allocator(), answer.status, answer.body);
    auth_record.signedIn(pending.registration(), tokens, now_seconds, &room.record) catch return error.InvalidAnswer;
    _ = auth_file.signIn(path, &room.file, &room.record) catch return error.NotStored;
    if (room.previous.revocation()) |previous| _ = revoke(io, previous, net, room);
}

pub const Wait = struct {
    paste: loopback.Paste,
    cancelled: *const fn () bool,
    wait_ns: i96,
    opener: ?os.LinkOpener = null,
};

pub const Shown = union(enum) {
    link: []const u8,
    stray_paste: u16,
};

pub const Rooms = struct {
    flow: Room,
    pending: Pending,
    loop: loopback.Room,
    link: [max_link_bytes]u8,
};

pub const RunError = BeginError || FinishError || error{
    TimedOut,
    NoAnswerSource,
    LoginInterrupted,
    LinkTooLong,
    WaitFailed,
};

fn narrow(err: anyerror) RunError {
    inline for (@typeInfo(RunError).error_set.error_names.?) |name| {
        if (err == @field(anyerror, name)) return @field(RunError, name);
    }
    return error.WaitFailed;
}

pub fn run(io: std.Io, configured: []const u8, client: ?grant.Client, path: []const u8, scope: ?[]const u8, net: Net, wait: Wait, rooms: *Rooms, display: anytype) RunError!void {
    defer std.crypto.secureZero(u8, std.mem.asBytes(rooms));
    var listener = loopback.listen(io, &registration.redirect_ports);
    defer if (listener) |*server| server.deinit(io);
    const port = if (listener) |server| server.socket.address.getPort() else registration.redirect_ports[0];
    const link = try prepare(io, configured, client, .{ .scope = scope, .record = path }, port, net, rooms);
    display(Shown{ .link = link }) catch |err| return narrow(err);
    if (wait.opener) |opener| opener.open(io, link) catch {};
    return receive(io, if (listener) |*server| server else null, path, net, wait, rooms, display);
}

pub fn prepare(io: std.Io, configured: []const u8, client: ?grant.Client, more: More, port: u16, net: Net, rooms: *Rooms) RunError![]const u8 {
    var random: [2 * authorize.secret_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &random);
    std.Io.randomSecure(io, &random) catch return error.Unavailable;
    try begin(io, configured, client, more, port, &random, net, &rooms.flow, &rooms.pending);
    return try rooms.pending.link(&rooms.link);
}

pub fn receive(io: std.Io, listener: ?*std.Io.net.Server, path: []const u8, net: Net, wait: Wait, rooms: *Rooms, display: anytype) RunError!void {
    rooms.loop.open();
    defer rooms.loop.close(io);
    const judge: Judge(display) = .{ .io = io, .path = path, .net = net, .rooms = rooms };
    const arrived = loopback.wait(io, &rooms.loop, listener, wait.paste, wait.cancelled, wait.wait_ns, judge) catch |err| return narrow(err);
    switch (arrived) {
        .browser => |connection| connection.answer(io, loopback.page_signed_in),
        .pasted => {},
        .timed_out => return error.TimedOut,
        .no_answer_source => return error.NoAnswerSource,
    }
}

fn Judge(comptime display: anytype) type {
    return struct {
        io: std.Io,
        path: []const u8,
        net: Net,
        rooms: *Rooms,

        pub fn take(self: @This(), received: []const u8) FinishError!bool {
            finish(self.io, &self.rooms.pending, received, self.path, self.net, &self.rooms.flow, credentials.nowSeconds(self.io)) catch |err| switch (err) {
                error.NotCallbackAddress, error.StateMismatch => return false,
                else => return err,
            };
            return true;
        }

        pub fn stray(self: @This()) !void {
            try display(Shown{ .stray_paste = self.rooms.pending.port });
        }
    };
}

pub const SignedOut = enum {
    absent,
    revoked,
    unconfirmed,
};

pub fn signOut(io: std.Io, path: []const u8, net: Net, room: *Room) SignOutError!SignedOut {
    defer room.wipe();
    const stored = auth_file.read(path, &room.file) catch return error.Unreadable;
    const record = stored orelse return .absent;
    if (record.signedOut()) return .absent;
    const revoked = if (record.revocation()) |revocation| revoke(io, revocation, net, room) else false;
    for (0..sign_out_attempts) |_| {
        const read = auth_file.read(path, &room.file) catch return error.Unreadable;
        const current = read orelse break;
        if (current.signedOut()) break;
        _ = auth_file.change(path, &room.file, current.generation, .signed_out, credentials.nowSeconds(io)) catch |err| switch (err) {
            error.Superseded => continue,
            else => return error.NotStored,
        };
        break;
    } else return error.NotStored;
    return if (revoked) .revoked else .unconfirmed;
}

const sign_out_attempts = 3;

pub const SignOutError = error{
    Unreadable,
    NotStored,
};

fn revoke(io: std.Io, revocation: auth_record.Revocation, net: Net, room: *Room) bool {
    const form = grant.revoke(revocation.client, revocation.token, &room.form, &room.authorization) catch return false;
    var fields: [2]http.Field = undefined;
    const answer = send(io, .{ .url = revocation.endpoint, .fields = grant_http.formFields(form, &fields), .body = form.body }, net, room) orelse return false;
    return answer.status == 200;
}

fn fill(field: anytype, value: []const u8) error{TooLong}!void {
    field.set(value) catch return error.TooLong;
}

const Answer = struct { status: u16, body: []const u8 };

fn get(io: std.Io, url: []const u8, net: Net, room: *Room) ?[]const u8 {
    const answer = send(io, .{ .url = url, .method = .get, .fields = &.{}, .body = "" }, net, room) orelse return null;
    return if (answer.status == 200) answer.body else null;
}

const Outgoing = struct { url: []const u8, method: http.Method = .post, fields: []const http.Field, body: []const u8 };

fn send(io: std.Io, outgoing: Outgoing, net: Net, room: *Room) ?Answer {
    const outcome = http.exchange(io, .{
        .url = outgoing.url,
        .method = outgoing.method,
        .fields = outgoing.fields,
        .body = outgoing.body,
        .response = &room.response,
        .trust = net.trust,
        .proxy = net.proxy,
        .connect_timeout_ns = net.connect_ns,
        .total_timeout_ns = net.total_ns,
        .cancelled = net.cancelled,
    }) catch return null;
    return switch (outcome) {
        .answered => |answer| .{ .status = answer.status, .body = answer.body },
        .failed, .timed_out => null,
    };
}

const Script = @import("test_server.zig");

fn reply(buffer: []u8, status: []const u8, body: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, body.len, body }) catch unreachable;
}

const Fixture = struct {
    const not_found = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    script: Script,
    unauthorized: []const u8,
    metadata_request: []const u8,
    probes: std.atomic.Value(usize),
    texts: [6][2048]u8,
    bodies: [2][1024]u8,
    answers: [16][]const u8,
    configured: [64]u8,
    tmp: std.testing.TmpDir,
    path_buffer: [std.Io.Dir.max_path_bytes]u8,

    const Served = enum { resource, server, registered, tokens, tokens_two, revoked };
    const sign_in = [_]Served{ .resource, .server, .registered, .tokens };

    fn route(script: *Script) ?[]const u8 {
        const self: *Fixture = @fieldParentPtr("script", script);
        const request = script.request();
        if (std.mem.startsWith(u8, request, "PRI * ")) return not_found;
        if (std.mem.startsWith(u8, request, "POST /mcp ")) {
            if (std.ascii.findIgnoreCase(request, "authorization: Bearer old\r\n") != null)
                return "HTTP/1.1 403 Forbidden\r\nWWW-Authenticate: Bearer error=insufficient_scope\r\nContent-Length: 0\r\n\r\n";
            if (std.ascii.findIgnoreCase(request, "authorization: Bearer access.one\r\n") != null) {
                if (std.mem.indexOf(u8, request, "\"write_file\"") != null)
                    return "HTTP/1.1 403 Forbidden\r\nWWW-Authenticate: Bearer error=\"insufficient_scope\", scope=\"files:write\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                const result = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"complete\",\"content\":[]}}";
                return std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{result.len}) ++ result;
            }
            _ = self.probes.fetchAdd(1, .monotonic);
            if (std.ascii.findIgnoreCase(request, "authorization:") != null or std.mem.indexOf(u8, request, "tools/list") == null) return not_found;
            return self.unauthorized;
        }
        if (std.mem.startsWith(u8, request, "GET ") and !std.mem.startsWith(u8, request, self.metadata_request) and
            !std.mem.startsWith(u8, request, "GET /.well-known/oauth-authorization-server ")) return not_found;
        return null;
    }

    fn start(self: *Fixture, order: []const Served) !void {
        self.unauthorized = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
        self.metadata_request = "GET /.well-known/oauth-protected-resource/mcp ";
        self.probes = .init(0);
        self.script = .{ .reply = not_found, .route = route, .more = self.answers[1..order.len] };
        try self.script.start();
        errdefer self.script.stop();
        const port = self.script.port;
        const prm = reply(&self.texts[0], "200 OK", try std.fmt.bufPrint(&self.bodies[0], "{{\"resource\":\"http://127.0.0.1:{d}/mcp\",\"authorization_servers\":[\"http://127.0.0.1:{d}\"],\"scopes_supported\":[\"files:read\"]}}", .{ port, port }));
        const server = reply(&self.texts[1], "200 OK", try std.fmt.bufPrint(&self.bodies[1], "{{\"issuer\":\"http://127.0.0.1:{d}\",\"authorization_endpoint\":\"http://127.0.0.1:{d}/authorize\",\"token_endpoint\":\"http://127.0.0.1:{d}/token\",\"revocation_endpoint\":\"http://127.0.0.1:{d}/revoke\",\"registration_endpoint\":\"http://127.0.0.1:{d}/register\",\"code_challenge_methods_supported\":[\"S256\"],\"authorization_response_iss_parameter_supported\":true}}", .{ port, port, port, port, port }));
        const registered = reply(&self.texts[2], "201 Created", "{\"client_id\":\"client-7\"}");
        const tokens = reply(&self.texts[3], "200 OK", "{\"access_token\":\"access.one\",\"token_type\":\"Bearer\",\"expires_in\":600,\"refresh_token\":\"refresh-one\",\"scope\":\"files:read\"}");
        const tokens_two = reply(&self.texts[5], "200 OK", "{\"access_token\":\"access.two\",\"token_type\":\"Bearer\",\"refresh_token\":\"refresh-two\"}");
        const revoked = reply(&self.texts[4], "200 OK", "");
        for (order, 0..) |answer, index| {
            const bytes = switch (answer) {
                .resource => prm,
                .server => server,
                .registered => registered,
                .tokens => tokens,
                .tokens_two => tokens_two,
                .revoked => revoked,
            };
            self.answers[index] = bytes;
        }
        self.script.reply = self.answers[0];
        self.tmp = std.testing.tmpDir(.{});
        var private = try self.tmp.dir.createDirPathOpen(std.testing.io, "mcp", .{ .permissions = .fromMode(0o700) });
        private.close(std.testing.io);
    }

    fn stop(self: *Fixture) void {
        self.tmp.cleanup();
        self.script.stop();
    }

    fn url(self: *Fixture) ![]const u8 {
        return std.fmt.bufPrint(&self.configured, "http://127.0.0.1:{d}/mcp", .{self.script.port});
    }

    fn recordPath(self: *Fixture) ![]const u8 {
        var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root_len = try self.tmp.dir.realPath(std.testing.io, &root);
        return std.fmt.bufPrint(&self.path_buffer, "{s}/mcp/record", .{root[0..root_len]});
    }

    fn sent(self: *const Fixture) []const u8 {
        return self.script.request();
    }
};

test "MCP challenge directs sign-in to the advertised metadata and overrides supported scopes" {
    const gpa = std.testing.allocator;
    const fixture = try gpa.create(Fixture);
    defer gpa.destroy(fixture);
    const rooms = try gpa.create(Rooms);
    defer gpa.destroy(rooms);
    defer std.crypto.secureZero(u8, std.mem.asBytes(rooms));
    const Case = struct { header: []const u8, custom: bool = false, scope: []const u8 = "&scope=files%3Awrite", failure: ?BeginError = null };
    inline for ([_]Case{
        .{ .header = "resource_metadata=\"{s}/custom\", scope=\"files:write\"", .custom = true },
        .{ .header = "scope=\"files:write\"" },
        .{ .header = "resource_metadata=\"https://10.0.0.5/private\"", .failure = error.Unreachable },
        .{ .header = "resource_metadata=\"/relative\"", .failure = error.Unreachable },
        .{ .header = "resource_metadata=\"{s}/missing\"", .custom = true, .failure = error.NoMetadata },
        .{ .header = "resource_metadata=\"{s}/custom\"", .custom = true, .failure = error.ResourceMismatch },
        .{ .header = "resource_metadata=\"{s}/custom\"", .custom = true, .scope = "&scope=files%3Aread" },
    }) |case| {
        try fixture.start(&.{ .resource, .server });
        defer fixture.stop();
        const url = try fixture.url();
        var header: [256]u8 = undefined;
        var text: [160]u8 = undefined;
        const params = if (case.custom) try std.fmt.bufPrint(&text, case.header, .{url}) else case.header;
        fixture.unauthorized = try std.fmt.bufPrint(&header, "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Bearer {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{params});
        if (case.custom and (case.failure == null or case.failure.? != error.NoMetadata)) fixture.metadata_request = "GET /mcp/custom ";
        if (case.failure != null and case.failure.? == error.ResourceMismatch) {
            var body: [256]u8 = undefined;
            fixture.script.reply = reply(&fixture.texts[0], "200 OK", try std.fmt.bufPrint(&body, "{{\"resource\":\"{s}/\",\"authorization_servers\":[\"{s}\"]}}", .{ url, url }));
        }
        const result = prepare(std.testing.io, url, .{ .id = "test" }, .{}, 33418, .{}, rooms);
        try std.testing.expectEqual(1, fixture.probes.load(.monotonic));
        if (case.failure) |failure| try std.testing.expectError(failure, result) else try std.testing.expect(std.mem.endsWith(u8, try result, case.scope));
    }
    const oversized: [auth_record.max_scope_bytes + 1]u8 = @splat('s');
    for ([_]usize{ auth_record.max_scope_bytes, oversized.len }) |len| {
        try fixture.start(&.{ .resource, .server });
        defer fixture.stop();
        const url = try fixture.url();
        var metadata: [auth_record.max_url_bytes]u8 = @splat('m');
        @memcpy(metadata[0..url.len], url);
        metadata[url.len] = '/';
        var request: [metadata.len + 16]u8 = undefined;
        fixture.metadata_request = try std.fmt.bufPrint(&request, "GET /mcp{s} ", .{metadata[url.len..]});
        var header: [metadata.len + oversized.len + 128]u8 = undefined;
        fixture.unauthorized = try std.fmt.bufPrint(&header, "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Bearer resource_metadata=\"{s}\", scope=\"{s}\"\r\nContent-Length: 0\r\n\r\n", .{ &metadata, oversized[0..len] });
        const result = prepare(std.testing.io, url, .{ .id = "test" }, .{}, 33418, .{}, rooms);
        if (len == oversized.len) {
            try std.testing.expectError(error.TooLong, result);
        } else try std.testing.expect(std.mem.endsWith(u8, try result, "&scope=" ++ oversized[0..auth_record.max_scope_bytes].*));
    }
}

test "a sign-in finds the authorization server, registers, links the browser and stores the redeemed tokens" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fixture = try gpa.create(Fixture);
    defer gpa.destroy(fixture);
    try fixture.start(&Fixture.sign_in);
    defer fixture.stop();
    const port = fixture.script.port;
    const script = &fixture.script;

    const room = try gpa.create(Room);
    defer gpa.destroy(room);
    const pending = try gpa.create(Pending);
    defer gpa.destroy(pending);
    const random: [2 * authorize.secret_bytes]u8 = @splat(7);
    try begin(io, try fixture.url(), null, .{}, 33418, &random, .{}, room, pending);
    try std.testing.expect(std.mem.indexOf(u8, script.request(), "POST /register") != null);

    var link_buffer: [max_link_bytes]u8 = undefined;
    const link = try pending.link(&link_buffer);
    var want_start: [128]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, link, try std.fmt.bufPrint(&want_start, "http://127.0.0.1:{d}/authorize?response_type=code&client_id=client-7&", .{port})));
    for ([_][]const u8{ "&redirect_uri=http%3A%2F%2F127.0.0.1%3A33418%2Fauth%2Fcallback", "&code_challenge_method=S256", "&scope=files%3Aread", "&resource=http%3A%2F%2F127.0.0.1%3A" }) |part|
        try std.testing.expect(std.mem.indexOf(u8, link, part) != null);

    const path = try fixture.recordPath();

    var strays: [4][256]u8 = undefined;
    for ([_]struct { []const u8, anyerror }{
        .{ "/favicon.ico", error.NotCallbackAddress },
        .{ "http://localhost:33418/auth/callback?code=c", error.NotCallbackAddress },
        .{ "/auth/callback?code=c&state=other", error.StateMismatch },
        .{ "/auth/callback?code=c", error.StateMismatch },
        .{ "/auth/callback?state=x&state=y", error.StateMismatch },
        .{ try std.fmt.bufPrint(&strays[0], "/auth/callback?code=c&state={s}&state={s}", .{ &pending.state, &pending.state }), error.StateMismatch },
        .{ try std.fmt.bufPrint(&strays[1], "/auth/callback?code=c&code=d&state={s}", .{&pending.state}), error.InvalidCallback },
    }) |case| try std.testing.expectError(case[1], finish(io, pending, case[0], path, .{}, room, 1_000));

    var callback: [512]u8 = undefined;
    const received = try std.fmt.bufPrint(&callback, "/auth/callback?code=code-1&state={s}&iss=http%3A%2F%2F127.0.0.1%3A{d}", .{ &pending.state, port });
    try finish(io, pending, received, path, .{}, room, 1_000);
    const sent = fixture.sent();
    try std.testing.expect(std.mem.indexOf(u8, sent, "grant_type=authorization_code&code=code-1&code_verifier=") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "&client_id=client-7") != null);

    const stored = (try auth_file.read(path, &room.file)).?;
    try std.testing.expectEqual(auth_record.State.ready, stored.state);
    try std.testing.expectEqualStrings("access.one", stored.access_token.slice());
    try std.testing.expectEqualStrings("refresh-one", stored.refresh_token.slice());
    try std.testing.expectEqualStrings("client-7", stored.client_id.slice());
    try std.testing.expectEqual(@as(i64, 1_600), stored.expires_at);
}

const TestPerson = struct {
    var pasted: [1024]u8 = undefined;
    var pasted_len: usize = 0;
    var at: usize = 0;
    var server_port: u16 = 0;

    fn callback(buffer: []u8, link: []const u8, answer: []const u8, issuer_port: u16) ![]const u8 {
        const state_at = (std.mem.indexOf(u8, link, "&state=") orelse return error.TestUnexpectedResult) + "&state=".len;
        const state = link[state_at .. std.mem.indexOfScalarPos(u8, link, state_at, '&') orelse link.len];
        const port_at = (std.mem.indexOf(u8, link, "127.0.0.1%3A") orelse return error.TestUnexpectedResult) + "127.0.0.1%3A".len;
        const port = link[port_at .. std.mem.indexOfScalarPos(u8, link, port_at, '%') orelse return error.TestUnexpectedResult];
        return std.fmt.bufPrint(buffer, "http://127.0.0.1:{s}/auth/callback?{s}&state={s}&iss=http%3A%2F%2F127.0.0.1%3A{d}", .{ port, answer, state, issuer_port });
    }

    fn display(shown: Shown) !void {
        switch (shown) {
            .link => |link| {
                const prefix = "not it\n";
                @memcpy(pasted[0..prefix.len], prefix);
                const url = try callback(pasted[prefix.len..], link, "code=code-1", server_port);
                pasted[prefix.len + url.len] = '\n';
                pasted_len = prefix.len + url.len + 1;
                at = 0;
            },
            .stray_paste => {},
        }
    }

    fn read(buffer: []u8) ?usize {
        if (at == pasted_len) return null;
        const moved = @min(buffer.len, pasted_len - at);
        @memcpy(buffer[0..moved], pasted[at..][0..moved]);
        at += moved;
        return moved;
    }

    fn never() bool {
        return false;
    }
};

test "a whole sign-in takes the pasted callback, signing in again revokes the old token, and signing out revokes the new one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fixture = try gpa.create(Fixture);
    defer gpa.destroy(fixture);
    try fixture.start(&(Fixture.sign_in ++ [_]Fixture.Served{ .resource, .server, .registered, .tokens_two, .revoked, .revoked }));
    defer fixture.stop();
    const path = try fixture.recordPath();
    const rooms = try gpa.create(Rooms);
    defer gpa.destroy(rooms);
    TestPerson.server_port = fixture.script.port;
    TestPerson.pasted_len = 0;
    TestPerson.at = 0;

    const wait: Wait = .{ .paste = .{ .read = TestPerson.read }, .cancelled = TestPerson.never, .wait_ns = std.time.ns_per_min };
    try run(io, try fixture.url(), null, path, null, .{}, wait, rooms, TestPerson.display);
    try std.testing.expect(std.mem.indexOf(u8, fixture.sent(), "grant_type=authorization_code&code=code-1") != null);
    try std.testing.expectEqualStrings("access.one", (try auth_file.read(path, &rooms.flow.file)).?.access_token.slice());

    try run(io, try fixture.url(), null, path, null, .{}, wait, rooms, TestPerson.display);
    try std.testing.expect(std.mem.startsWith(u8, fixture.sent(), "POST /revoke"));
    try std.testing.expect(std.mem.indexOf(u8, fixture.sent(), "token=refresh-one&") != null);
    try std.testing.expectEqualStrings("access.two", (try auth_file.read(path, &rooms.flow.file)).?.access_token.slice());

    try std.testing.expectEqual(SignedOut.revoked, try signOut(io, path, .{}, &rooms.flow));
    try std.testing.expect(std.mem.startsWith(u8, fixture.sent(), "POST /revoke"));
    try std.testing.expect(std.mem.indexOf(u8, fixture.sent(), "token=refresh-two&token_type_hint=refresh_token") != null);
    const ended = (try auth_file.read(path, &rooms.flow.file)).?;
    try std.testing.expectEqual(auth_record.State.signed_out, ended.state);
    try std.testing.expectEqual(@as(usize, 0), ended.refresh_token.len);
    try std.testing.expectEqualStrings("client-7", ended.client_id.slice());
    try std.testing.expectEqual(SignedOut.absent, try signOut(io, path, .{}, &rooms.flow));
}

test "a configured client signs in without registering, and its secret goes to the token endpoint" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fixture = try gpa.create(Fixture);
    defer gpa.destroy(fixture);
    try fixture.start(&.{ .resource, .server, .tokens });
    defer fixture.stop();
    const room = try gpa.create(Room);
    defer gpa.destroy(room);
    const pending = try gpa.create(Pending);
    defer gpa.destroy(pending);
    const random: [2 * authorize.secret_bytes]u8 = @splat(3);
    try begin(io, try fixture.url(), .{ .id = "own-app", .secret = "own-secret" }, .{}, 33418, &random, .{}, room, pending);
    var link_buffer: [max_link_bytes]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, try pending.link(&link_buffer), "&client_id=own-app&") != null);

    const path = try fixture.recordPath();
    var callback: [512]u8 = undefined;
    try finish(io, pending, try std.fmt.bufPrint(&callback, "/auth/callback?code=code-1&state={s}&iss=http%3A%2F%2F127.0.0.1%3A{d}", .{ &pending.state, fixture.script.port }), path, .{}, room, 1_000);
    const sent = fixture.sent();
    try std.testing.expect(std.mem.startsWith(u8, sent, "POST /token"));
    try std.testing.expect(std.mem.indexOf(u8, sent, "Basic b3duLWFwcDpvd24tc2VjcmV0") != null or std.mem.indexOf(u8, sent, "basic b3duLWFwcDpvd24tc2VjcmV0") != null);
    const stored = (try auth_file.read(path, &room.file)).?;
    try std.testing.expectEqualStrings("own-app", stored.client().id);
    try std.testing.expectEqualStrings("own-secret", stored.client().secret.?);
}

test "MCP sign-in challenge: a refused call names its command, leaves other calls working, and --scope asks for the union" {
    const Server = @import("../server_mcp_settings.zig").Server;
    const Running = @import("Running.zig");
    const result_text = @import("result_text.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fixture = try gpa.create(Fixture);
    defer gpa.destroy(fixture);
    try fixture.start(&(Fixture.sign_in ++ [_]Fixture.Served{ .resource, .server, .registered }));
    defer fixture.stop();
    const url = try fixture.url();
    const scratch = try gpa.create(auth_file.Scratch);
    defer gpa.destroy(scratch);
    var signed: Server.SignedIn = .{ .state = undefined, .scratch = scratch, .io = io };
    try signed.state.init(std.fs.path.dirname(try fixture.recordPath()).?, url);
    defer signed.state.deinit();
    const path = signed.state.path.slice();
    const rooms = try gpa.create(Rooms);
    defer gpa.destroy(rooms);
    TestPerson.server_port = fixture.script.port;
    TestPerson.pasted_len = 0;
    TestPerson.at = 0;
    const wait: Wait = .{ .paste = .{ .read = TestPerson.read }, .cancelled = TestPerson.never, .wait_ns = std.time.ns_per_min };
    try run(io, url, null, path, null, .{}, wait, rooms, TestPerson.display);

    var transport: Transport = undefined;
    try transport.init(gpa, io, .{});
    defer transport.deinit();
    var connection = try Server.testingHttp(&transport, "docs", url, "", 10_000);
    connection.transport.http.sign_in = &signed;
    for ([_]struct { []const u8, result_text.Code }{ .{ "write_file", .failed }, .{ "read_file", .succeeded } }) |case| {
        var call: Running = undefined;
        try call.start(gpa, .{
            .target = .{ .http = connection.sendable().? },
            .client = post.rui,
            .request = .{ .call = .{ .name = case[0], .input_schema = "{\"properties\":{}}", .arguments = "{}", .caller = .{ .session_id = "s", .parent_session_id = null, .root_session_id = "s", .turn_id = "t" } } },
            .id = 1,
            .server_name = connection.name(),
            .timeout_ms = connection.timeout_ms,
        }, 0);
        defer call.deinit();
        const ended = for (0..1000) |_| {
            if (call.poll(1)) |answer| break answer;
            transport.wait(10);
        } else return error.TimedOut;
        try std.testing.expectEqual(case[1], result_text.classify(ended.ended));
        if (case[1] == .failed) {
            try std.testing.expectEqualStrings("files:write", ended.missing.?.scope.slice());
        } else try std.testing.expectEqual(null, ended.missing);
    }

    const link = try prepare(io, url, null, .{ .scope = "files:write files:read", .record = path }, 33418, .{}, rooms);
    try std.testing.expect(std.mem.endsWith(u8, link, "&scope=files%3Aread%20files%3Awrite"));
    try std.testing.expectError(error.InvalidScope, prepare(io, url, null, .{ .scope = "a\"b" }, 33418, .{}, rooms));
}

test "MCP sign-in challenge: --scope asks for what was granted, given and challenged, never the supported list, and reads the grant or stops" {
    const gpa = std.testing.allocator;
    const fixture = try gpa.create(Fixture);
    defer gpa.destroy(fixture);
    const rooms = try gpa.create(Rooms);
    defer gpa.destroy(rooms);
    defer std.crypto.secureZero(u8, std.mem.asBytes(rooms));
    var record = try auth_record.testing("old", "", 0, "http://127.0.0.1/mcp");
    try record.scope.set("files:read");
    const Saved = enum { none, granted, invalid, unsupported };
    for ([_]struct { saved: Saved, scope: ?[]const u8, challenged: bool = false, want: []const u8 = "", failure: ?BeginError = null }{
        .{ .saved = .none, .scope = null, .want = "files%3Aread" },
        .{ .saved = .none, .scope = "files:write", .want = "files%3Awrite" },
        .{ .saved = .granted, .scope = "files:write", .want = "files%3Aread%20files%3Awrite" },
        .{ .saved = .none, .scope = "files:write", .challenged = true, .want = "files%3Awrite%20mail%3Asend" },
        .{ .saved = .invalid, .scope = "files:write", .want = "files%3Awrite" },
        .{ .saved = .unsupported, .scope = "files:write", .failure = error.Unreadable },
    }) |case| {
        try fixture.start(&.{ .resource, .server });
        defer fixture.stop();
        if (case.challenged) fixture.unauthorized = "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Bearer scope=\"mail:send\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
        const path = try fixture.recordPath();
        if (case.saved != .none) {
            _ = try auth_file.signIn(path, &rooms.flow.file, &record);
            if (case.saved != .granted) {
                const file = try std.Io.Dir.cwd().openFile(std.testing.io, path, .{ .mode = .write_only });
                defer file.close(std.testing.io);
                try file.writePositionalAll(std.testing.io, if (case.saved == .invalid) "version=1\nx" else "version=9\n", 0);
            }
        }
        const result = prepare(std.testing.io, try fixture.url(), .{ .id = "test" }, .{ .scope = case.scope, .record = path }, 33418, .{}, rooms);
        if (case.failure) |failure| {
            try std.testing.expectError(failure, result);
        } else {
            var want: [128]u8 = undefined;
            try std.testing.expect(std.mem.endsWith(u8, try result, try std.fmt.bufPrint(&want, "&scope={s}", .{case.want})));
        }
    }
}

fn browserAnswer(auth: *@import("../McpAuth.zig"), url: []const u8, link: []const u8, issuer_port: u16, answer: []const u8, status: u16) !void {
    const io = std.testing.io;
    var buffer: [1024]u8 = undefined;
    const callback = try TestPerson.callback(&buffer, link, answer, issuer_port);
    var response: [1024]u8 = undefined;
    const outcome = try http.exchange(io, .{
        .url = callback,
        .method = .get,
        .fields = &.{},
        .body = "",
        .response = &response,
        .connect_timeout_ns = std.time.ns_per_s,
        .total_timeout_ns = 5 * std.time.ns_per_s,
    });
    try std.testing.expect(outcome == .answered and outcome.answered.status == status);
    const started = std.Io.Clock.Timestamp.now(io, .boot);
    while (auth.status(url) == .pending) {
        if (started.durationTo(std.Io.Clock.Timestamp.now(io, .boot)).raw.nanoseconds > std.time.ns_per_s) return error.TimedOut;
        try std.Thread.yield();
    }
}

test "Host sign-in returns a browser link, stores the callback, revokes and cancels pending work" {
    const Auth = @import("../McpAuth.zig");
    const hs = @import("../host_settings.zig");
    const gpa = std.testing.allocator;
    const Callback = struct {
        const Ip = std.Io.net.IpAddress;

        fn occupied(userdata: ?*anyopaque, address: *const Ip, options: Ip.ListenOptions) Ip.ListenError!std.Io.net.Socket {
            if (address.getPort() != 0) return error.AddressInUse;
            return std.testing.io.vtable.netListenIp(userdata, address, options);
        }

        fn isolated(userdata: ?*anyopaque, address: *const Ip, options: Ip.ListenOptions) Ip.ListenError!std.Io.net.Socket {
            std.debug.assert(std.mem.indexOfScalar(u16, &registration.redirect_ports, address.getPort()) != null);
            var local = address.*;
            local.setPort(0);
            std.debug.assert(local.eql(&.{ .ip4 = .loopback(0) }));
            return occupied(userdata, &local, options);
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.netListenIp = Callback.occupied;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    const fixture = try gpa.create(Fixture);
    defer gpa.destroy(fixture);
    const prepare_only = Fixture.sign_in[0..3].*;
    try fixture.start(&(Fixture.sign_in ++ [_]Fixture.Served{.revoked} ++ prepare_only ++ prepare_only ++ prepare_only));
    defer fixture.stop();
    const url = try fixture.url();
    var server: hs.McpServer = .{};
    try server.url.text.set(url);
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const Notifications = struct {
        endpoint: []const u8,
        calls: usize = 0,

        fn notify(raw: *anyopaque, name: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            std.debug.assert(std.mem.eql(u8, name, self.endpoint));
            self.calls += 1;
        }
    };
    var notifications: Notifications = .{ .endpoint = url };
    var auth: Auth = .{
        .init = .{ .minimal = .{ .args = .{ .vector = &.{} }, .environ = .empty }, .arena = &arena, .gpa = gpa, .io = io, .environ_map = &environment, .preopens = .empty },
        .directory = std.fs.path.dirname(try fixture.recordPath()).?,
        .on_signed_in = .{ .context = &notifications, .notify = Notifications.notify },
    };
    defer auth.deinit();
    try std.testing.expectError(error.NoAnswerSource, auth.signIn(gpa, "local", &server, null, null));
    try std.testing.expectEqual(Auth.Status.idle, auth.status(url));
    try std.testing.expectEqual(0, notifications.calls);
    const Server = @import("../server_mcp_settings.zig").Server;
    const scratch = try gpa.create(auth_file.Scratch);
    defer gpa.destroy(scratch);
    var signed: Server.SignedIn = .{ .state = undefined, .scratch = scratch, .io = io };
    try signed.state.init(auth.directory, url);
    defer signed.state.deinit();
    const path = signed.state.path.slice();
    var record = try auth_record.testing("old", "", 0, url);
    try record.resource.set(url);
    try record.issuer.set(url[0 .. url.len - "/mcp".len]);
    _ = try auth_file.signIn(path, scratch, &record);
    {
        var transport: Transport = undefined;
        try transport.init(gpa, io, .{});
        defer transport.deinit();
        var connection = try Server.testingHttp(&transport, "local", url, "", 10_000);
        connection.transport.http.sign_in = &signed;
        var poll: @import("Running.zig") = undefined;
        try poll.start(gpa, .{
            .target = .{ .http = connection.sendable().? },
            .client = post.rui,
            .request = .{ .task = .{ .method = .get, .task_id = "t" } },
            .id = 1,
            .server_name = connection.name(),
            .timeout_ms = connection.timeout_ms,
        }, 0);
        defer poll.deinit();
        for (0..1000) |_| {
            if (poll.poll(1)) |answer| {
                try std.testing.expectEqual(403, answer.ended.outcome.task_lost.refused.status);
                break;
            }
            transport.wait(10);
        } else return error.TimedOut;
    }
    try std.testing.expectEqualStrings("old", (try signed.state.load(scratch, 0)).token.bytes);
    vtable.netListenIp = Callback.isolated;
    const link = try auth.signIn(gpa, "local", &server, null, null);
    defer gpa.free(link);
    try std.testing.expectEqual(Auth.Status.pending, auth.status(url));
    try std.testing.expectError(error.InvalidScope, auth.signIn(gpa, "local", &server, "a\"b", null));
    const oversized: [auth_record.max_scope_bytes + 1]u8 = @splat('s');
    try std.testing.expectError(error.TooLong, auth.signIn(gpa, "local", &server, &oversized, null));
    try std.testing.expectEqual(Auth.Status.pending, auth.status(url));
    try browserAnswer(&auth, url, link, fixture.script.port, "code=code-1", 200);
    try std.testing.expectEqual(Auth.Status.succeeded, auth.status(url));
    try std.testing.expectEqual(SignedOut.revoked, try auth.signOut(&server, null));
    try std.testing.expectEqual(1, notifications.calls);
    try std.testing.expectEqual(Auth.Status.idle, auth.status(url));
    const denied = try auth.signIn(gpa, "local", &server, null, null);
    defer gpa.free(denied);
    try browserAnswer(&auth, url, denied, fixture.script.port, "error=access_denied", 400);
    try std.testing.expectEqual(Auth.Status.failed, auth.status(url));
    try std.testing.expectEqual(SignedOut.absent, try auth.signOut(&server, null));
    gpa.free(try auth.signIn(gpa, "local", &server, null, null));
    try std.testing.expectEqual(SignedOut.absent, try auth.signOut(&server, null));
    try std.testing.expectEqual(1, notifications.calls);
    try std.testing.expectEqual(Auth.Status.idle, auth.status(url));
    gpa.free(try auth.signIn(gpa, "local", &server, null, null));
    try std.testing.expectEqual(Auth.Status.pending, auth.status(url));
}
