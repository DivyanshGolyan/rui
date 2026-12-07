//! An MCP server's browser sign-in, blocking, off the Host's loop. `begin` finds
//! where to sign in (the server's resource metadata, then its authorization
//! server's), gets a client id, and makes the link the person opens; `finish`
//! takes the browser's callback, redeems its code and stores the sign-in in the
//! server's record file, where every Host reads it.
const std = @import("std");
const http = @import("http");
const Bounded = @import("../bounded.zig").Bounded;
const authorize = @import("../oauth/authorize.zig");
const discovery = @import("../oauth/discovery.zig");
const registration = @import("../oauth/registration.zig");
const grant = @import("../oauth/grant.zig");
const auth_file = @import("auth_file.zig");
const auth_record = @import("auth_record.zig");

const response_limit = 64 * 1024;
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

    fn wipe(self: *Room) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
    }
};

/// A sign-in waiting for the browser: what `finish` needs, and the link.
pub const Pending = struct {
    /// The sign-in to store: where, with which client, for which scope; no tokens yet.
    record: auth_record.Record,
    authorization_endpoint: Bounded(auth_record.max_url_bytes) = .{},
    /// The authorization server promised `iss` on its callback (RFC 9207).
    promised_iss: bool = false,
    port: u16,
    state: authorize.Secret,
    verifier: authorize.Secret,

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
        try authorize.param(writer, "&client_id=", self.record.client_id.slice());
        try authorize.redirectParam(writer, "&redirect_uri=", self.port);
        try authorize.param(writer, "&code_challenge=", &authorize.s256(&self.verifier));
        try writer.writeAll("&code_challenge_method=S256");
        try authorize.param(writer, "&state=", &self.state);
        try authorize.param(writer, "&resource=", self.record.resource.slice());
        if (self.record.scope.len != 0) try authorize.param(writer, "&scope=", self.record.scope.slice());
    }
};

pub const BeginError = discovery.MetadataError || error{
    /// No resource or authorization server metadata answered.
    NoMetadata,
    /// The authorization server offers no registration Rui can use: the person
    /// must register a client and configure its id.
    NoRegistration,
    RegistrationRefused,
    InvalidUrl,
    TooLong,
};

/// Finds where `configured` (the server URL in settings) signs in and gets a
/// client, so `pending` holds the link. `scope` is what the server's 401 asked
/// for, if it said; `random` makes the state and PKCE verifier; `port` is the
/// loopback port the browser will return to.
pub fn begin(io: std.Io, configured: []const u8, scope: ?[]const u8, port: u16, random: *const [2 * authorize.secret_bytes]u8, net: Net, room: *Room, pending: *Pending) BeginError!void {
    defer room.wipe();
    pending.* = .{
        .record = .{ .generation = 0 },
        .port = port,
        .state = authorize.secret(random[0..authorize.secret_bytes]),
        .verifier = authorize.secret(random[authorize.secret_bytes..]),
    };
    var arena: std.heap.FixedBufferAllocator = .init(&room.arena);
    const record = &pending.record;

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
    try fill(&record.resource, resource.resource);
    try fill(&record.issuer, resource.issuer);
    var scope_writer: std.Io.Writer = .fixed(&room.form);
    discovery.firstScope(&scope_writer, scope, resource.scopes_supported) catch return error.TooLong;
    try fill(&record.scope, scope_writer.buffered());

    const server_urls = discovery.serverMetadataUrls(record.issuer.slice()) catch return error.InvalidUrl;
    const server = for (0..server_urls.len) |index| {
        const body = get(io, server_urls.get(index), net, room) orelse continue;
        break discovery.readServer(arena.allocator(), configured, record.issuer.slice(), body) catch |err| switch (err) {
            error.InvalidMetadata => continue,
            else => |other| return other,
        };
    } else return error.NoMetadata;
    try fill(&record.token_endpoint, server.token_endpoint);
    if (server.revocation_endpoint) |at| try fill(&record.revocation_endpoint, at);
    try fill(&pending.authorization_endpoint, server.authorization_endpoint);
    pending.promised_iss = server.iss_in_response;
    const secret_method = grant.authMethod(true, server.auth_methods);
    var registration_endpoint: Bounded(auth_record.max_url_bytes) = .{};
    if (server.registration_endpoint) |at| try fill(&registration_endpoint, at);

    switch (registration.choose(false, .{ .client_id_metadata = server.client_id_metadata, .registration_endpoint = server.registration_endpoint != null }) orelse return error.NoRegistration) {
        .configured => unreachable,
        .metadata_document => try fill(&record.client_id, registration.document_client_id),
        .dynamic => {
            var request: std.Io.Writer = .fixed(&room.form);
            registration.writeRequest(&request) catch return error.TooLong;
            const fields = [_]http.Field{.{ .name = "content-type", .value = "application/json" }};
            const answer = send(io, .{ .url = registration_endpoint.slice(), .fields = &fields, .body = request.buffered() }, net, room) orelse return error.RegistrationRefused;
            const registered = registration.readAnswer(arena.allocator(), answer.status, answer.body) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.RegistrationRefused,
            };
            try fill(&record.client_id, registered.client_id);
            if (registered.client_secret) |secret| {
                try fill(&record.client_secret, secret);
                record.auth_method = secret_method orelse return error.RegistrationRefused;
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
    const callback = try grant.readCallback(query, pending.record.issuer.slice(), pending.promised_iss, &room.decoded);
    const code = switch (callback) {
        .code => |code| code,
        .refused => return error.Declined,
    };
    const record = &pending.record;
    const form = grant.exchange(record.client(), code, &pending.verifier, pending.port, record.resource.slice(), &room.form, &room.authorization) catch return error.TooLong;
    var fields_buffer: [2]http.Field = undefined;
    fields_buffer[0] = .{ .name = "content-type", .value = grant.content_type };
    var fields: []const http.Field = fields_buffer[0..1];
    if (form.authorization) |value| {
        fields_buffer[1] = .{ .name = "authorization", .value = value };
        fields = fields_buffer[0..2];
    }
    const answer = send(io, .{ .url = record.token_endpoint.slice(), .fields = fields, .body = form.body }, net, room) orelse return error.Unanswered;
    var arena: std.heap.FixedBufferAllocator = .init(&room.arena);
    const tokens = try grant.readTokens(arena.allocator(), answer.status, answer.body);
    try fill(&record.access_token, tokens.access_token);
    if (tokens.refresh_token) |token| try fill(&record.refresh_token, token);
    if (tokens.scope) |granted| try fill(&record.scope, granted);
    record.expires_at = if (tokens.expires_in) |seconds| now_seconds +| @as(i64, @intCast(@min(seconds, std.math.maxInt(i32)))) else 0;
    _ = auth_file.signIn(path, &room.file, record) catch return error.NotStored;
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

test "a sign-in finds the authorization server, registers, links the browser and stores the redeemed tokens" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // Every exchange first tries HTTP/2 prior knowledge, which the HTTP/1.1
    // answer turns down, so each answer is served twice.
    const not_found = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    var answers: [9][]const u8 = undefined;
    answers[0] = not_found;
    var script: Script = .{ .reply = not_found, .more = &answers };
    try script.start();
    defer script.stop();
    const port = script.port;

    var texts: [4][2048]u8 = undefined;
    var bodies: [2][1024]u8 = undefined;
    const prm = reply(&texts[0], "200 OK", try std.fmt.bufPrint(&bodies[0], "{{\"resource\":\"http://127.0.0.1:{d}/mcp\",\"authorization_servers\":[\"http://127.0.0.1:{d}\"],\"scopes_supported\":[\"files:read\"]}}", .{ port, port }));
    const server = reply(&texts[1], "200 OK", try std.fmt.bufPrint(&bodies[1], "{{\"issuer\":\"http://127.0.0.1:{d}\",\"authorization_endpoint\":\"http://127.0.0.1:{d}/authorize\",\"token_endpoint\":\"http://127.0.0.1:{d}/token\",\"registration_endpoint\":\"http://127.0.0.1:{d}/register\",\"code_challenge_methods_supported\":[\"S256\"],\"authorization_response_iss_parameter_supported\":true}}", .{ port, port, port, port }));
    const registered = reply(&texts[2], "201 Created", "{\"client_id\":\"client-7\"}");
    const tokens = reply(&texts[3], "200 OK", "{\"access_token\":\"access.one\",\"token_type\":\"Bearer\",\"expires_in\":600,\"refresh_token\":\"refresh-one\",\"scope\":\"files:read\"}");
    // The resource's metadata is not under its path, so its root is tried.
    answers[1] = prm;
    answers[2] = prm;
    answers[3] = server;
    answers[4] = server;
    answers[5] = registered;
    answers[6] = registered;
    answers[7] = tokens;
    answers[8] = tokens;

    const room = try gpa.create(Room);
    defer gpa.destroy(room);
    const pending = try gpa.create(Pending);
    defer gpa.destroy(pending);
    var configured: [64]u8 = undefined;
    const random: [2 * authorize.secret_bytes]u8 = @splat(7);
    try begin(io, try std.fmt.bufPrint(&configured, "http://127.0.0.1:{d}/mcp", .{port}), null, 33418, &random, .{}, room, pending);
    try std.testing.expect(std.mem.indexOf(u8, script.seen[0..script.seen_len], "POST /register") != null);

    var link_buffer: [max_link_bytes]u8 = undefined;
    const link = try pending.link(&link_buffer);
    var want_start: [128]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, link, try std.fmt.bufPrint(&want_start, "http://127.0.0.1:{d}/authorize?response_type=code&client_id=client-7&", .{port})));
    for ([_][]const u8{ "&redirect_uri=http%3A%2F%2F127.0.0.1%3A33418%2Fauth%2Fcallback", "&code_challenge_method=S256", "&scope=files%3Aread", "&resource=http%3A%2F%2F127.0.0.1%3A" }) |part|
        try std.testing.expect(std.mem.indexOf(u8, link, part) != null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(io, "mcp", .{ .permissions = .fromMode(0o700) });
    private.close(io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/mcp/record", .{root[0..root_len]});

    // Text that is not this attempt's callback is refused before anything is
    // sent, and the attempt still takes its own.
    try std.testing.expectError(error.StateMismatch, finish(io, pending, "/auth/callback?code=c&state=other", path, .{}, room, 1_000));
    try std.testing.expectError(error.NotCallbackAddress, finish(io, pending, "/favicon.ico", path, .{}, room, 1_000));

    var callback: [512]u8 = undefined;
    const received = try std.fmt.bufPrint(&callback, "/auth/callback?code=code-1&state={s}&iss=http%3A%2F%2F127.0.0.1%3A{d}", .{ &pending.state, port });
    try finish(io, pending, received, path, .{}, room, 1_000);
    const sent = script.seen[0..script.seen_len];
    try std.testing.expect(std.mem.indexOf(u8, sent, "grant_type=authorization_code&code=code-1&code_verifier=") != null);
    try std.testing.expect(std.mem.indexOf(u8, sent, "&client_id=client-7") != null);

    const stored = (try auth_file.read(path, &room.file)).?;
    try std.testing.expectEqual(auth_record.State.ready, stored.state);
    try std.testing.expectEqualStrings("access.one", stored.access_token.slice());
    try std.testing.expectEqualStrings("refresh-one", stored.refresh_token.slice());
    try std.testing.expectEqualStrings("client-7", stored.client_id.slice());
    try std.testing.expectEqual(@as(i64, 1_600), stored.expires_at);
}
