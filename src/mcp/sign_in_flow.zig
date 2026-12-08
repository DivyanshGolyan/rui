//! An MCP server's browser sign-in, blocking, off the Host's loop. `begin` finds
//! where to sign in (the server's resource metadata, then its authorization
//! server's), gets a client id, and makes the link the person opens; `finish`
//! takes the browser's callback, redeems its code and stores the sign-in in the
//! server's record file, where every Host reads it. `run` is both, with the
//! browser's way back between them; `signOut` ends a stored sign-in.
const std = @import("std");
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

const response_limit = 64 * 1024;
const Url = Bounded(auth_record.max_url_bytes);
pub const max_link_bytes = 8 * 1024;

/// How the Host reaches the server and its authorization server.
pub const Net = struct {
    trust: http.Trust = .system,
    proxy: ?http.Proxy = null,
    connect_ns: u64 = 15 * std.time.ns_per_s,
    total_ns: u64 = 60 * std.time.ns_per_s,
};

/// Everything a step needs; large, so the caller keeps it off the stack.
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

/// A sign-in waiting for the browser: what `finish` needs, and the link.
pub const Pending = struct {
    // Where to sign in, with which client, for which scope: the record to store, without tokens.
    resource: Url = .{},
    issuer: Url = .{},
    client_id: Bounded(auth_record.max_client_bytes) = .{},
    client_secret: Bounded(auth_record.max_client_bytes) = .{},
    auth_method: grant.AuthMethod = .none,
    token_endpoint: Url = .{},
    revocation_endpoint: Url = .{},
    scope: Bounded(auth_record.max_scope_bytes) = .{},
    authorization_endpoint: Bounded(auth_record.max_url_bytes) = .{},
    /// The authorization server promised `iss` on its callback (RFC 9207).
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

    /// The address the person opens to sign in (RFC 6749 §4.1.1, RFC 7636 §4.3, RFC 8707).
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

pub const BeginError = discovery.MetadataError || error{
    /// No resource or authorization server metadata answered.
    NoMetadata,
    /// The authorization server offers no registration Rui can use: the person
    /// must register a client and configure its id.
    NoRegistration,
    RegistrationRefused,
    /// The configured client has a secret, but the token endpoint takes it in
    /// no way Rui sends one.
    ClientAuthUnsupported,
    InvalidUrl,
    TooLong,
};

/// Finds where `configured` (the server URL in settings) signs in and gets a
/// client (`client` when the person registered one, else Rui registers), so
/// `pending` holds the link. `scope` is what the server's 401 asked
/// for, if it said; `random` makes the state and PKCE verifier; `port` is the
/// loopback port the browser will return to.
pub fn begin(io: std.Io, configured: []const u8, client: ?grant.Client, scope: ?[]const u8, port: u16, random: *const [2 * authorize.secret_bytes]u8, net: Net, room: *Room, pending: *Pending) BeginError!void {
    defer room.wipe();
    pending.* = .{
        .port = port,
        .state = authorize.secret(random[0..authorize.secret_bytes]),
        .verifier = authorize.secret(random[authorize.secret_bytes..]),
    };
    var arena: std.heap.FixedBufferAllocator = .init(&room.arena);
    const resource_urls = discovery.resourceMetadataUrls(configured) catch return error.InvalidUrl;
    const resource = for (0..resource_urls.len) |index| {
        const body = get(io, resource_urls.get(index), net, room) orelse continue;
        break discovery.readResource(arena.allocator(), configured, body) catch |err| switch (err) {
            error.InvalidMetadata => continue,
            else => |other| return other,
        };
    } else return error.NoMetadata;

    // Each fetch reuses the response buffer the metadata's values borrow: keep
    // what later steps need before the next one.
    try fill(&pending.resource, resource.resource);
    try fill(&pending.issuer, resource.issuer);
    var scope_writer: std.Io.Writer = .fixed(&room.form);
    discovery.firstScope(&scope_writer, scope, resource.scopes_supported) catch return error.TooLong;
    try fill(&pending.scope, scope_writer.buffered());

    const server_urls = discovery.serverMetadataUrls(pending.issuer.slice()) catch return error.InvalidUrl;
    const server = for (0..server_urls.len) |index| {
        const body = get(io, server_urls.get(index), net, room) orelse continue;
        break discovery.readServer(arena.allocator(), configured, pending.issuer.slice(), body) catch |err| switch (err) {
            error.InvalidMetadata => continue,
            else => |other| return other,
        };
    } else return error.NoMetadata;
    try fill(&pending.token_endpoint, server.token_endpoint);
    if (server.revocation_endpoint) |at| try fill(&pending.revocation_endpoint, at);
    try fill(&pending.authorization_endpoint, server.authorization_endpoint);
    pending.promised_iss = server.iss_in_response;
    const secret_method = grant.authMethod(true, server.auth_methods);
    var registration_endpoint: Url = .{};
    if (server.registration_endpoint) |at| try fill(&registration_endpoint, at);

    switch (registration.choose(client != null, .{ .client_id_metadata = server.client_id_metadata, .registration_endpoint = server.registration_endpoint != null }) orelse return error.NoRegistration) {
        .configured => {
            try fill(&pending.client_id, client.?.id);
            if (client.?.secret) |secret| {
                try fill(&pending.client_secret, secret);
                pending.auth_method = secret_method orelse return error.ClientAuthUnsupported;
            }
        },
        .metadata_document => try fill(&pending.client_id, registration.document_client_id),
        .dynamic => {
            var request: std.Io.Writer = .fixed(&room.form);
            registration.writeRequest(&request) catch return error.TooLong;
            const fields = [_]http.Field{.{ .name = "content-type", .value = "application/json" }};
            const answer = send(io, .{ .url = registration_endpoint.slice(), .fields = &fields, .body = request.buffered() }, net, room) orelse return error.RegistrationRefused;
            const registered = registration.readAnswer(arena.allocator(), answer.status, answer.body) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.RegistrationRefused,
            };
            try fill(&pending.client_id, registered.client_id);
            if (registered.client_secret) |secret| {
                try fill(&pending.client_secret, secret);
                pending.auth_method = secret_method orelse return error.RegistrationRefused;
            }
        },
    }
}

pub const FinishError = error{
    NotCallbackAddress,
    InvalidCallback,
    StateMismatch,
    IssuerMismatch,
    IssuerMissing,
    MissingCode,
    /// The person or the server declined the sign-in.
    Declined,
    /// The token endpoint did not answer; the code may still be good, but a
    /// callback is redeemed once, so the person signs in again.
    Unanswered,
    InvalidGrant,
    InvalidClient,
    Refused,
    Unavailable,
    InvalidAnswer,
    OutOfMemory,
    TooLong,
    /// The record file could not be written.
    NotStored,
};

/// Redeems the browser's callback (`received`: the request target or the whole
/// address) and stores the sign-in at `path`, replacing any there. Only this
/// attempt's callback ends `pending`; anything else is refused and it waits on.
pub fn finish(io: std.Io, pending: *Pending, received: []const u8, path: []const u8, net: Net, room: *Room, now_seconds: i64) FinishError!void {
    defer room.wipe();
    // Text that is not this attempt's callback (a stray request to the listener,
    // a wrong paste) leaves the attempt waiting; its own callback ends it.
    const query = try authorize.callbackQuery(pending.port, &pending.state, received);
    defer pending.wipe();
    const callback = try grant.readCallback(query, pending.issuer.slice(), pending.promised_iss, &room.decoded);
    const code = switch (callback) {
        .code => |code| code,
        .refused => return error.Declined,
    };
    // The sign-in this one replaces, so its token is revoked once the new one is kept.
    room.previous = if (auth_file.read(path, &room.file) catch null) |previous| previous.* else .{ .generation = 0 };
    const form = grant.exchange(pending.client(), code, &pending.verifier, pending.port, pending.resource.slice(), &room.form, &room.authorization) catch return error.TooLong;
    var fields: [2]http.Field = undefined;
    const answer = send(io, .{ .url = pending.token_endpoint.slice(), .fields = formFields(form, &fields), .body = form.body }, net, room) orelse return error.Unanswered;
    var arena: std.heap.FixedBufferAllocator = .init(&room.arena);
    const tokens = try grant.readTokens(arena.allocator(), answer.status, answer.body);
    auth_record.signedIn(pending.registration(), tokens, now_seconds, &room.record) catch return error.InvalidAnswer;
    _ = auth_file.signIn(path, &room.file, &room.record) catch return error.NotStored;
    if (room.previous.revocation()) |previous| _ = revoke(io, previous, net, room);
}

/// How the person's answer may arrive besides the browser's own return.
pub const Wait = struct {
    paste: loopback.Paste,
    cancelled: *const fn () bool,
    wait_ns: i96,
    /// Opens the link in the person's browser, where there is one.
    opener: ?os.LinkOpener = null,
};

/// What `run` shows the person while it waits.
pub const Shown = union(enum) {
    link: []const u8,
    /// A pasted line that was not the address the browser ended on; it names
    /// the port that address starts with.
    stray_paste: u16,
};

/// Everything one whole sign-in holds; large and secret, so the caller keeps
/// it off the stack, and `run` wipes it as it ends.
pub const Rooms = struct {
    flow: Room,
    pending: Pending,
    loop: loopback.Room,
    link: [max_link_bytes]u8,
};

pub const RunError = BeginError || FinishError || error{
    TimedOut,
    /// Input ended and nothing listens, so no answer can arrive.
    NoAnswerSource,
    LoginInterrupted,
    LinkTooLong,
    /// Waiting for the answer failed: the listener or the paste could not be read.
    WaitFailed,
};

/// `err` as the `RunError` it is, or `WaitFailed` for the wait's own failures.
fn narrow(err: anyerror) RunError {
    inline for (@typeInfo(RunError).error_set.error_names.?) |name| {
        if (err == @field(anyerror, name)) return @field(RunError, name);
    }
    return error.WaitFailed;
}

/// Signs in to the server at `configured` and stores the sign-in at `path`:
/// shows the link, then waits for the browser to return to the listener or
/// for the person to paste the address it ended on.
pub fn run(io: std.Io, configured: []const u8, client: ?grant.Client, path: []const u8, net: Net, wait: Wait, rooms: *Rooms, display: anytype) RunError!void {
    defer std.crypto.secureZero(u8, std.mem.asBytes(rooms));
    var listener = loopback.listen(io, &registration.redirect_ports);
    defer if (listener) |*server| server.deinit(io);
    // With no listener the person pastes, so any registered port serves.
    const port = if (listener) |server| server.socket.address.getPort() else registration.redirect_ports[0];
    var random: [2 * authorize.secret_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &random);
    std.Io.randomSecure(io, &random) catch return error.Unavailable;
    try begin(io, configured, client, null, port, &random, net, &rooms.flow, &rooms.pending);
    const link = try rooms.pending.link(&rooms.link);
    display(Shown{ .link = link }) catch |err| return narrow(err);
    if (wait.opener) |opener| opener.open(io, link) catch {};
    rooms.loop.open();
    defer rooms.loop.close(io);
    const judge: Judge(display) = .{ .io = io, .path = path, .net = net, .rooms = rooms };
    const arrived = loopback.wait(io, &rooms.loop, if (listener) |*server| server else null, wait.paste, wait.cancelled, wait.wait_ns, judge) catch |err| return narrow(err);
    switch (arrived) {
        .browser => |connection| connection.answer(io, loopback.page_signed_in),
        .pasted => {},
        .timed_out => return error.TimedOut,
        .no_answer_source => return error.NoAnswerSource,
    }
}

/// Redeems the first address that is this attempt's callback; others are strays.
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
    /// No sign-in was stored.
    absent,
    /// The authorization server confirmed the token is revoked.
    revoked,
    /// The tokens are gone here, but the server offers no revocation or did not
    /// confirm it, so they may stay valid there until they expire.
    unconfirmed,
};

/// Ends the sign-in stored at `path`: asks the authorization server to revoke
/// its token (RFC 7009), then keeps only the client, so the next sign-in
/// reuses it. A Host that refreshes meanwhile only moves the record on, so
/// signing out retries on its newer generation.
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
    /// The record file could not be read.
    Unreadable,
    /// The record file could not be changed; the tokens are still there.
    NotStored,
};

/// Asks the authorization server to revoke a token (RFC 7009 §2); true when it confirmed.
fn revoke(io: std.Io, revocation: auth_record.Revocation, net: Net, room: *Room) bool {
    const form = grant.revoke(revocation.client, revocation.token, &room.form, &room.authorization) catch return false;
    var fields: [2]http.Field = undefined;
    const answer = send(io, .{ .url = revocation.endpoint, .fields = formFields(form, &fields), .body = form.body }, net, room) orelse return false;
    return answer.status == 200;
}

/// The header fields that carry a form to a token or revocation endpoint.
fn formFields(form: grant.Form, buffer: *[2]http.Field) []const http.Field {
    buffer[0] = .{ .name = "content-type", .value = grant.content_type };
    const value = form.authorization orelse return buffer[0..1];
    buffer[1] = .{ .name = "authorization", .value = value };
    return buffer[0..2];
}

fn fill(field: anytype, value: []const u8) error{TooLong}!void {
    field.set(value) catch return error.TooLong;
}

const Answer = struct { status: u16, body: []const u8 };

/// A metadata document's body, or null when this address has none.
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

/// A server that signs in by dynamic registration and revokes: its resource
/// metadata, its authorization server's, the registration, the tokens and the
/// revocation, in that order. Every exchange first tries HTTP/2 prior
/// knowledge, which the HTTP/1.1 answer turns down, so each answer is served twice.
const Fixture = struct {
    const not_found = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    script: Script,
    texts: [6][2048]u8,
    bodies: [2][1024]u8,
    answers: [1 + 2 * 16][]const u8,
    configured: [64]u8,
    tmp: std.testing.TmpDir,
    path_buffer: [std.Io.Dir.max_path_bytes]u8,

    const Served = enum { resource, server, registered, tokens, tokens_two, revoked };
    const sign_in = [_]Served{ .resource, .server, .registered, .tokens };

    /// Serves `order`, each answer twice.
    fn start(self: *Fixture, order: []const Served) !void {
        self.answers[0] = not_found;
        self.script = .{ .reply = not_found, .more = self.answers[0 .. 1 + 2 * order.len] };
        try self.script.start();
        errdefer self.script.stop();
        const port = self.script.port;
        const prm = reply(&self.texts[0], "200 OK", try std.fmt.bufPrint(&self.bodies[0], "{{\"resource\":\"http://127.0.0.1:{d}/mcp\",\"authorization_servers\":[\"http://127.0.0.1:{d}\"],\"scopes_supported\":[\"files:read\"]}}", .{ port, port }));
        const server = reply(&self.texts[1], "200 OK", try std.fmt.bufPrint(&self.bodies[1], "{{\"issuer\":\"http://127.0.0.1:{d}\",\"authorization_endpoint\":\"http://127.0.0.1:{d}/authorize\",\"token_endpoint\":\"http://127.0.0.1:{d}/token\",\"revocation_endpoint\":\"http://127.0.0.1:{d}/revoke\",\"registration_endpoint\":\"http://127.0.0.1:{d}/register\",\"code_challenge_methods_supported\":[\"S256\"],\"authorization_response_iss_parameter_supported\":true}}", .{ port, port, port, port, port }));
        const registered = reply(&self.texts[2], "201 Created", "{\"client_id\":\"client-7\"}");
        const tokens = reply(&self.texts[3], "200 OK", "{\"access_token\":\"access.one\",\"token_type\":\"Bearer\",\"expires_in\":600,\"refresh_token\":\"refresh-one\",\"scope\":\"files:read\"}");
        const tokens_two = reply(&self.texts[5], "200 OK", "{\"access_token\":\"access.two\",\"token_type\":\"Bearer\",\"refresh_token\":\"refresh-two\"}");
        const revoked = reply(&self.texts[4], "200 OK", "");
        // The resource's metadata is not under its path, so its root is tried first.
        for (order, 0..) |answer, index| {
            const bytes = switch (answer) {
                .resource => prm,
                .server => server,
                .registered => registered,
                .tokens => tokens,
                .tokens_two => tokens_two,
                .revoked => revoked,
            };
            self.answers[1 + 2 * index] = bytes;
            self.answers[2 + 2 * index] = bytes;
        }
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
    try begin(io, try fixture.url(), null, null, 33418, &random, .{}, room, pending);
    try std.testing.expect(std.mem.indexOf(u8, script.request(), "POST /register") != null);

    var link_buffer: [max_link_bytes]u8 = undefined;
    const link = try pending.link(&link_buffer);
    var want_start: [128]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, link, try std.fmt.bufPrint(&want_start, "http://127.0.0.1:{d}/authorize?response_type=code&client_id=client-7&", .{port})));
    for ([_][]const u8{ "&redirect_uri=http%3A%2F%2F127.0.0.1%3A33418%2Fauth%2Fcallback", "&code_challenge_method=S256", "&scope=files%3Aread", "&resource=http%3A%2F%2F127.0.0.1%3A" }) |part|
        try std.testing.expect(std.mem.indexOf(u8, link, part) != null);

    const path = try fixture.recordPath();

    // Text that is not this attempt's callback is refused before anything is
    // sent, and the attempt still takes its own.
    var strays: [4][256]u8 = undefined;
    for ([_]struct { []const u8, anyerror }{
        .{ "/favicon.ico", error.NotCallbackAddress },
        .{ "http://localhost:33418/auth/callback?code=c", error.NotCallbackAddress },
        .{ "/auth/callback?code=c&state=other", error.StateMismatch },
        .{ "/auth/callback?code=c", error.StateMismatch },
        .{ "/auth/callback?state=x&state=y", error.StateMismatch },
        .{ try std.fmt.bufPrint(&strays[0], "/auth/callback?code=c&state={s}&state={s}", .{ &pending.state, &pending.state }), error.StateMismatch },
        // This attempt's state with a repeated code is refused, and the attempt is left whole.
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

/// Pastes this attempt's callback, after a stray line, once the link is shown.
const TestPerson = struct {
    var pasted: [1024]u8 = undefined;
    var pasted_len: usize = 0;
    var at: usize = 0;
    var server_port: u16 = 0;

    fn display(shown: Shown) !void {
        switch (shown) {
            .link => |link| {
                const state_at = (std.mem.indexOf(u8, link, "&state=") orelse return error.TestUnexpectedResult) + "&state=".len;
                const state = link[state_at .. std.mem.indexOfScalarPos(u8, link, state_at, '&') orelse link.len];
                const port_at = (std.mem.indexOf(u8, link, "127.0.0.1%3A3341") orelse return error.TestUnexpectedResult) + "127.0.0.1%3A".len;
                const port = link[port_at..][0..5];
                pasted_len = (try std.fmt.bufPrint(&pasted, "not it\nhttp://127.0.0.1:{s}/auth/callback?code=code-1&state={s}&iss=http%3A%2F%2F127.0.0.1%3A{d}\n", .{ port, state, server_port })).len;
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
    try run(io, try fixture.url(), null, path, .{}, wait, rooms, TestPerson.display);
    try std.testing.expect(std.mem.indexOf(u8, fixture.sent(), "grant_type=authorization_code&code=code-1") != null);
    try std.testing.expectEqualStrings("access.one", (try auth_file.read(path, &rooms.flow.file)).?.access_token.slice());

    try run(io, try fixture.url(), null, path, .{}, wait, rooms, TestPerson.display);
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
    try begin(io, try fixture.url(), .{ .id = "own-app", .secret = "own-secret" }, null, 33418, &random, .{}, room, pending);
    var link_buffer: [max_link_bytes]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, try pending.link(&link_buffer), "&client_id=own-app&") != null);

    const path = try fixture.recordPath();
    var callback: [512]u8 = undefined;
    try finish(io, pending, try std.fmt.bufPrint(&callback, "/auth/callback?code=code-1&state={s}&iss=http%3A%2F%2F127.0.0.1%3A{d}", .{ &pending.state, fixture.script.port }), path, .{}, room, 1_000);
    const sent = fixture.sent();
    try std.testing.expect(std.mem.startsWith(u8, sent, "POST /token"));
    // client_secret_basic: base64("own-app:own-secret").
    try std.testing.expect(std.mem.indexOf(u8, sent, "Basic b3duLWFwcDpvd24tc2VjcmV0") != null or std.mem.indexOf(u8, sent, "basic b3duLWFwcDpvd24tc2VjcmV0") != null);
    const stored = (try auth_file.read(path, &room.file)).?;
    try std.testing.expectEqualStrings("own-app", stored.client().id);
    try std.testing.expectEqualStrings("own-secret", stored.client().secret.?);
}
