//! The token half of an MCP server's OAuth sign-in: reading the browser's
//! callback under the RFC 9207 issuer rule, then the token endpoint's forms
//! (code exchange, refresh, revocation) and answers, and the step-up scope.
//! Pure: it writes bodies and reads answers; the Host sends them.
const std = @import("std");
const authorize = @import("authorize.zig");

pub const AuthMethod = enum { none, client_secret_basic, client_secret_post };

pub const Client = struct {
    id: []const u8,
    secret: ?[]const u8 = null,
    method: AuthMethod = .none,
};

/// How a client authenticates at the token endpoint: a public client sends only
/// its id; a client with a secret uses Basic unless the server offers only the
/// form. Null when neither fits. `offered` is `discovery.Server.auth_methods`,
/// which already reads an absent list as `client_secret_basic` (RFC 8414 §2).
pub fn authMethod(has_secret: bool, offered: []const []const u8) ?AuthMethod {
    if (!has_secret) return .none;
    for (offered) |method| if (std.mem.eql(u8, method, "client_secret_basic")) return .client_secret_basic;
    for (offered) |method| if (std.mem.eql(u8, method, "client_secret_post")) return .client_secret_post;
    return null;
}

pub const Callback = union(enum) {
    code: []const u8,
    /// The server's `error` code, shown only once its issuer checked out.
    refused: []const u8,
};

pub const CallbackError = error{ IssuerMismatch, IssuerMissing, MissingCode, InvalidCallback };

/// Reads a callback whose address and state `authorize.callbackQuery` accepted.
/// The issuer rule (MCP 2026-07-28, RFC 9207 §2.4) comes before anything else:
/// a present `iss` must equal `issuer` byte for byte; an absent one is refused
/// only when the server promised it. Decoded values go to `out`.
pub fn readCallback(query: authorize.Query, issuer: []const u8, promised_iss: bool, out: []u8) CallbackError!Callback {
    var used: usize = 0;
    if (query.iss) |raw| {
        const iss = try decodeInto(raw, out, &used);
        if (!std.mem.eql(u8, iss, issuer)) return error.IssuerMismatch;
    } else if (promised_iss) return error.IssuerMissing;
    if (query.@"error") |raw| return .{ .refused = try decodeInto(raw, out, &used) };
    const code = try decodeInto(query.code orelse return error.MissingCode, out, &used);
    if (code.len == 0) return error.MissingCode;
    return .{ .code = code };
}

fn decodeInto(raw: []const u8, out: []u8, used: *usize) error{InvalidCallback}![]const u8 {
    const decoded = authorize.decode(raw, out[used.*..], error.InvalidCallback) catch return error.InvalidCallback;
    used.* += decoded.len;
    return decoded;
}

/// A form for the token or revocation endpoint, and the Basic credentials to send beside it, if any.
pub const Form = struct {
    body: []const u8,
    authorization: ?[]const u8,
};

pub const content_type = "application/x-www-form-urlencoded";
pub const max_authorization_bytes = 2048;

pub const FormError = error{FormTooLong};

/// The authorization-code exchange (RFC 6749 §4.1.3, RFC 7636 §4.5, RFC 8707 §2.2).
pub fn exchange(client: Client, code: []const u8, verifier: []const u8, port: u16, resource: []const u8, buffer: []u8, authorization: *[max_authorization_bytes]u8) FormError!Form {
    var writer: std.Io.Writer = .fixed(buffer);
    writeForm(&writer, client, "authorization_code", struct {
        code: []const u8,
        verifier: []const u8,
        port: u16,
        resource: []const u8,
        fn write(self: @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try authorize.param(w, "&code=", self.code);
            try authorize.param(w, "&code_verifier=", self.verifier);
            try authorize.redirectParam(w, "&redirect_uri=", self.port);
            try authorize.param(w, "&resource=", self.resource);
        }
    }{ .code = code, .verifier = verifier, .port = port, .resource = resource }) catch return error.FormTooLong;
    return .{ .body = writer.buffered(), .authorization = try basic(client, authorization) };
}

/// A refresh (RFC 6749 §6), for the same resource.
pub fn refresh(client: Client, refresh_token: []const u8, resource: []const u8, buffer: []u8, authorization: *[max_authorization_bytes]u8) FormError!Form {
    var writer: std.Io.Writer = .fixed(buffer);
    writeForm(&writer, client, "refresh_token", struct {
        token: []const u8,
        resource: []const u8,
        fn write(self: @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            try authorize.param(w, "&refresh_token=", self.token);
            try authorize.param(w, "&resource=", self.resource);
        }
    }{ .token = refresh_token, .resource = resource }) catch return error.FormTooLong;
    return .{ .body = writer.buffered(), .authorization = try basic(client, authorization) };
}

/// Revokes a refresh token (RFC 7009 §2.1).
pub fn revoke(client: Client, refresh_token: []const u8, buffer: []u8, authorization: *[max_authorization_bytes]u8) FormError!Form {
    var writer: std.Io.Writer = .fixed(buffer);
    (struct {
        fn write(w: *std.Io.Writer, c: Client, token: []const u8) std.Io.Writer.Error!void {
            try authorize.param(w, "token=", token);
            try w.writeAll("&token_type_hint=refresh_token");
            try clientParams(w, c);
        }
    }).write(&writer, client, refresh_token) catch return error.FormTooLong;
    return .{ .body = writer.buffered(), .authorization = try basic(client, authorization) };
}

fn writeForm(writer: *std.Io.Writer, client: Client, grant_type: []const u8, rest: anytype) std.Io.Writer.Error!void {
    try authorize.param(writer, "grant_type=", grant_type);
    try rest.write(writer);
    try clientParams(writer, client);
}

/// The client's id in the body unless Basic carries it (RFC 6749 §2.3.1).
fn clientParams(writer: *std.Io.Writer, client: Client) std.Io.Writer.Error!void {
    switch (client.method) {
        .none => try authorize.param(writer, "&client_id=", client.id),
        .client_secret_post => {
            try authorize.param(writer, "&client_id=", client.id);
            try authorize.param(writer, "&client_secret=", client.secret.?);
        },
        .client_secret_basic => {},
    }
}

/// `Basic base64(urlencode(id) ":" urlencode(secret))` (RFC 6749 §2.3.1).
fn basic(client: Client, buffer: *[max_authorization_bytes]u8) FormError!?[]const u8 {
    if (client.method != .client_secret_basic) return null;
    var pair_bytes: [max_authorization_bytes / 2]u8 = undefined;
    var pair: std.Io.Writer = .fixed(&pair_bytes);
    authorize.param(&pair, "", client.id) catch return error.FormTooLong;
    authorize.param(&pair, ":", client.secret.?) catch return error.FormTooLong;
    const encoder = std.base64.standard.Encoder;
    const prefix = "Basic ";
    if (prefix.len + encoder.calcSize(pair.buffered().len) > buffer.len) return error.FormTooLong;
    @memcpy(buffer[0..prefix.len], prefix);
    return buffer[0 .. prefix.len + encoder.encode(buffer[prefix.len..], pair.buffered()).len];
}

pub const Tokens = struct {
    access_token: []const u8,
    refresh_token: ?[]const u8,
    /// Seconds the access token lasts, when the server says.
    expires_in: ?u64,
    /// The scope granted, when it differs from the one asked (RFC 6749 §5.1).
    scope: ?[]const u8,
};

pub const TokenError = error{
    /// The code or refresh token is no longer good: sign in again (RFC 6749 §5.2).
    InvalidGrant,
    /// This client is unknown or its credentials are wrong.
    InvalidClient,
    Refused,
    /// A server failure: the same request may be tried again later.
    Unavailable,
    InvalidAnswer,
    OutOfMemory,
};

/// Reads a token endpoint's answer. Values borrow `arena`.
pub fn readTokens(arena: std.mem.Allocator, status: u16, json: []const u8) TokenError!Tokens {
    if (status >= 500 or status == 429) return error.Unavailable;
    if (status != 200) {
        const Refusal = struct { @"error": []const u8 = "" };
        const refusal = std.json.parseFromSliceLeaky(Refusal, arena, json, .{ .ignore_unknown_fields = true }) catch return error.Refused;
        if (std.mem.eql(u8, refusal.@"error", "invalid_grant")) return error.InvalidGrant;
        if (std.mem.eql(u8, refusal.@"error", "invalid_client")) return error.InvalidClient;
        return error.Refused;
    }
    const Wire = struct {
        access_token: []const u8,
        token_type: []const u8,
        refresh_token: ?[]const u8 = null,
        expires_in: ?u64 = null,
        scope: ?[]const u8 = null,
    };
    const wire = std.json.parseFromSliceLeaky(Wire, arena, json, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidAnswer,
    };
    if (wire.access_token.len == 0 or !std.ascii.eqlIgnoreCase(wire.token_type, "Bearer")) return error.InvalidAnswer;
    if (wire.refresh_token) |token| if (token.len == 0) return error.InvalidAnswer;
    return .{ .access_token = wire.access_token, .refresh_token = wire.refresh_token, .expires_in = wire.expires_in, .scope = wire.scope };
}

/// The scope for a step-up sign-in: every scope already asked for, then each
/// challenged one not among them (MCP Step-Up Authorization Flow), space-separated.
pub fn unionScope(writer: *std.Io.Writer, held: []const u8, challenged: []const u8) std.Io.Writer.Error!void {
    var first = true;
    var held_scopes = std.mem.tokenizeScalar(u8, held, ' ');
    while (held_scopes.next()) |scope| try writeScope(writer, scope, &first);
    var wanted = std.mem.tokenizeScalar(u8, challenged, ' ');
    while (wanted.next()) |scope| if (!contains(held, scope)) try writeScope(writer, scope, &first);
}

fn writeScope(writer: *std.Io.Writer, scope: []const u8, first: *bool) std.Io.Writer.Error!void {
    if (!first.*) try writer.writeByte(' ');
    first.* = false;
    try writer.writeAll(scope);
}

/// Whether the space-separated `scopes` holds `scope`.
pub fn contains(scopes: []const u8, scope: []const u8) bool {
    var each = std.mem.tokenizeScalar(u8, scopes, ' ');
    while (each.next()) |held| if (std.mem.eql(u8, held, scope)) return true;
    return false;
}

const test_issuer = "https://auth.example.test";

fn testQuery(comptime text: []const u8) !authorize.Query {
    const state: authorize.Secret = @splat('s');
    return authorize.callbackQuery(33418, &state, "/auth/callback?state=" ++ state ++ text);
}

test "a callback's issuer is checked before its code or refusal is read" {
    var out: [256]u8 = undefined;
    const Case = struct { query: authorize.Query, promised: bool, want: CallbackError!Callback };
    const iss = "&iss=https%3A%2F%2Fauth.example.test";
    for ([_]Case{
        .{ .query = try testQuery("&code=abc" ++ iss), .promised = true, .want = .{ .code = "abc" } },
        .{ .query = try testQuery("&code=abc"), .promised = true, .want = error.IssuerMissing },
        .{ .query = try testQuery("&code=abc" ++ iss), .promised = false, .want = .{ .code = "abc" } },
        .{ .query = try testQuery("&code=abc"), .promised = false, .want = .{ .code = "abc" } },
        .{ .query = try testQuery("&code=abc&iss=https%3A%2F%2Fauth.example.test%2F"), .promised = false, .want = error.IssuerMismatch },
        .{ .query = try testQuery("&code=abc&iss=https%3A%2F%2FAUTH.example.test"), .promised = false, .want = error.IssuerMismatch },
        .{ .query = try testQuery("&error=access_denied&iss=https%3A%2F%2Fevil.example.test"), .promised = false, .want = error.IssuerMismatch },
        .{ .query = try testQuery("&error=access_denied" ++ iss), .promised = true, .want = .{ .refused = "access_denied" } },
        .{ .query = try testQuery(iss), .promised = true, .want = error.MissingCode },
    }) |case| {
        const got = readCallback(case.query, test_issuer, case.promised, &out);
        if (case.want) |want| switch (want) {
            .code => |code| try std.testing.expectEqualStrings(code, (try got).code),
            .refused => |code| try std.testing.expectEqualStrings(code, (try got).refused),
        } else |err| try std.testing.expectError(err, got);
    }
}

test "token forms carry the verifier, redirect and resource, and the client as its method says" {
    var body: [1024]u8 = undefined;
    var authorization: [max_authorization_bytes]u8 = undefined;
    const public = try exchange(.{ .id = "https://ruicode.com/oauth/client.json" }, "c/1", "v", 33418, "https://mcp.example.test/mcp", &body, &authorization);
    try std.testing.expectEqualStrings("grant_type=authorization_code&code=c%2F1&code_verifier=v&redirect_uri=http%3A%2F%2F127.0.0.1%3A33418%2Fauth%2Fcallback" ++
        "&resource=https%3A%2F%2Fmcp.example.test%2Fmcp&client_id=https%3A%2F%2Fruicode.com%2Foauth%2Fclient.json", public.body);
    try std.testing.expectEqual(@as(?[]const u8, null), public.authorization);

    const basic_client: Client = .{ .id = "id:1", .secret = "s p", .method = .client_secret_basic };
    const refreshed = try refresh(basic_client, "r", "https://mcp.example.test/mcp", &body, &authorization);
    try std.testing.expectEqualStrings("grant_type=refresh_token&refresh_token=r&resource=https%3A%2F%2Fmcp.example.test%2Fmcp", refreshed.body);
    // base64("id%3A1:s%20p")
    try std.testing.expectEqualStrings("Basic aWQlM0ExOnMlMjBw", refreshed.authorization.?);

    const post_client: Client = .{ .id = "id", .secret = "sec", .method = .client_secret_post };
    const revoked = try revoke(post_client, "r", &body, &authorization);
    try std.testing.expectEqualStrings("token=r&token_type_hint=refresh_token&client_id=id&client_secret=sec", revoked.body);
    try std.testing.expectEqual(@as(?[]const u8, null), revoked.authorization);

    var small: [16]u8 = undefined;
    try std.testing.expectError(error.FormTooLong, exchange(.{ .id = "x" }, "c", "v", 33418, "https://mcp.example.test/mcp", &small, &authorization));
}

test "a client with a secret authenticates by Basic, else by form, else not at all" {
    try std.testing.expectEqual(AuthMethod.none, authMethod(false, &.{}).?);
    try std.testing.expectEqual(AuthMethod.client_secret_basic, authMethod(true, &.{ "client_secret_post", "client_secret_basic" }).?);
    try std.testing.expectEqual(AuthMethod.client_secret_post, authMethod(true, &.{ "none", "client_secret_post" }).?);
    try std.testing.expectEqual(@as(?AuthMethod, null), authMethod(true, &.{ "none", "private_key_jwt" }));
}

test "a token answer is a Bearer token, and each refusal says whether to sign in again or retry" {
    var memory: [2048]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    const arena = fixed.allocator();
    const full = try readTokens(arena, 200, "{\"access_token\":\"a\",\"token_type\":\"bearer\",\"refresh_token\":\"r\",\"expires_in\":3600,\"scope\":\"files:read\",\"id_token\":\"x\"}");
    try std.testing.expectEqualStrings("a", full.access_token);
    try std.testing.expectEqualStrings("r", full.refresh_token.?);
    try std.testing.expectEqual(@as(?u64, 3600), full.expires_in);
    const bare = try readTokens(arena, 200, "{\"access_token\":\"a\",\"token_type\":\"Bearer\"}");
    try std.testing.expect(bare.refresh_token == null and bare.expires_in == null and bare.scope == null);
    const Case = struct { status: u16, json: []const u8, err: TokenError };
    for ([_]Case{
        .{ .status = 400, .json = "{\"error\":\"invalid_grant\"}", .err = error.InvalidGrant },
        .{ .status = 401, .json = "{\"error\":\"invalid_client\"}", .err = error.InvalidClient },
        .{ .status = 400, .json = "{\"error\":\"invalid_scope\"}", .err = error.Refused },
        .{ .status = 400, .json = "<html>", .err = error.Refused },
        .{ .status = 503, .json = "", .err = error.Unavailable },
        .{ .status = 429, .json = "", .err = error.Unavailable },
        .{ .status = 200, .json = "{\"access_token\":\"a\",\"token_type\":\"mac\"}", .err = error.InvalidAnswer },
        .{ .status = 200, .json = "{\"access_token\":\"\",\"token_type\":\"Bearer\"}", .err = error.InvalidAnswer },
        .{ .status = 200, .json = "{\"access_token\":\"a\",\"token_type\":\"Bearer\",\"refresh_token\":\"\"}", .err = error.InvalidAnswer },
        .{ .status = 200, .json = "{\"token_type\":\"Bearer\"}", .err = error.InvalidAnswer },
    }) |case| try std.testing.expectError(case.err, readTokens(arena, case.status, case.json));
}

test "a step-up asks for every scope already asked for plus the challenged ones" {
    var buffer: [128]u8 = undefined;
    const Case = struct { held: []const u8, challenged: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .held = "files:read", .challenged = "files:write", .want = "files:read files:write" },
        .{ .held = "files:read repo", .challenged = "repo files:write  files:read", .want = "files:read repo files:write" },
        .{ .held = "", .challenged = "a b", .want = "a b" },
        .{ .held = "a", .challenged = "", .want = "a" },
    }) |case| {
        var writer: std.Io.Writer = .fixed(&buffer);
        try unionScope(&writer, case.held, case.challenged);
        try std.testing.expectEqualStrings(case.want, writer.buffered());
    }
}
