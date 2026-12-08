//! The browser half of an OAuth authorization-code grant with PKCE (RFC 6749 §4.1,
//! RFC 7636) and a loopback redirect (RFC 8252 §7.3): the attempt's secrets, the
//! redirect address, the callback's query, and the pages the listener answers with.
//! Each sign-in (ChatGPT, MCP servers) decides which parameters it sends and checks.
const std = @import("std");
const url_value = @import("url");

/// Random bytes behind each secret: state, nonce, PKCE verifier.
pub const secret_bytes = 32;
pub const secret_text_len = std.base64.url_safe_no_pad.Encoder.calcSize(secret_bytes);
pub const Secret = [secret_text_len]u8;

pub fn secret(random: *const [secret_bytes]u8) Secret {
    var text: Secret = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&text, random);
    return text;
}

const Sha256 = std.crypto.hash.sha2.Sha256;
pub const challenge_len = std.base64.url_safe_no_pad.Encoder.calcSize(Sha256.digest_length);

/// The S256 code challenge of `verifier` (RFC 7636 §4.2).
pub fn s256(verifier: []const u8) [challenge_len]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(verifier, &digest, .{});
    var text: [challenge_len]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&text, &digest);
    return text;
}

pub const loopback_origin = "http://127.0.0.1:";
pub const callback_path = "/auth/callback";
pub const max_redirect_bytes = loopback_origin.len + 5 + callback_path.len;

pub fn redirectUri(port: u16, buffer: *[max_redirect_bytes]u8) []const u8 {
    std.debug.assert(port != 0);
    return std.fmt.bufPrint(buffer, loopback_origin ++ "{d}" ++ callback_path, .{port}) catch unreachable;
}

/// Writes `name` then `value` percent-encoded for a query or form body.
pub fn param(writer: *std.Io.Writer, name: []const u8, value: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(name);
    try percentEncode(writer, value);
}

pub fn redirectParam(writer: *std.Io.Writer, name: []const u8, port: u16) std.Io.Writer.Error!void {
    var address: [max_redirect_bytes]u8 = undefined;
    try param(writer, name, redirectUri(port, &address));
}

fn percentEncode(writer: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    const hex = "0123456789ABCDEF";
    for (value) |byte| switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => try writer.writeByte(byte),
        else => try writer.writeAll(&.{ '%', hex[byte >> 4], hex[byte & 15] }),
    };
}

/// The callback's parameters as received, still percent-encoded.
pub const Query = struct {
    code: ?[]const u8 = null,
    state: ?[]const u8 = null,
    client_id: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
    /// The issuer that answered (RFC 9207); each sign-in decides whether it checks it.
    iss: ?[]const u8 = null,
};

/// Reads the callback from what the listener received or the person pasted: a
/// path, or the whole address on `port`. Only this attempt's state, given once,
/// makes it this attempt's callback (anything else is `StateMismatch`, so the
/// attempt waits on); a repeated parameter in that callback is refused.
pub fn callbackQuery(port: u16, state: *const Secret, received: []const u8) error{ NotCallbackAddress, InvalidCallback, StateMismatch }!Query {
    var target = std.mem.trim(u8, received, " \t\r\n`");
    if (!std.mem.startsWith(u8, target, "/")) {
        var origin: [loopback_origin.len + 5]u8 = undefined;
        const expected = std.fmt.bufPrint(&origin, loopback_origin ++ "{d}", .{port}) catch unreachable;
        if (!std.mem.startsWith(u8, target, expected)) return error.NotCallbackAddress;
        target = target[expected.len..];
    }
    target = target[0 .. std.mem.indexOfScalar(u8, target, '#') orelse target.len];
    const question = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
    if (!std.mem.eql(u8, target[0..question], callback_path)) return error.NotCallbackAddress;

    var query: Query = .{};
    var repeated = false;
    var state_repeated = false;
    var params = std.mem.splitScalar(u8, target[@min(question + 1, target.len)..], '&');
    while (params.next()) |raw| {
        // A paste from a page that HTML-escaped the address.
        const pair = if (std.mem.startsWith(u8, raw, "amp;")) raw["amp;".len..] else raw;
        if (pair.len == 0) continue;
        const equals = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
        const value = pair[@min(equals + 1, pair.len)..];
        inline for (@typeInfo(Query).@"struct".field_names) |name| {
            if (std.mem.eql(u8, pair[0..equals], name)) {
                if (@field(query, name) != null) {
                    repeated = true;
                    state_repeated = state_repeated or std.mem.eql(u8, name, "state");
                } else @field(query, name) = value;
            }
        }
    }
    if (state_repeated or !stateMatches(query, state)) return error.StateMismatch;
    if (repeated) return error.InvalidCallback;
    return query;
}

/// Percent-decodes `value` into `out`; each sign-in judges which bytes it accepts.
pub fn decode(value: []const u8, out: []u8, comptime refusal: anyerror) @TypeOf(refusal)![]u8 {
    return url_value.percentDecode(value, out, .space) orelse return refusal;
}

/// Whether the callback's state, decoded, is this attempt's.
fn stateMatches(query: Query, expected: *const Secret) bool {
    var state: Secret = undefined;
    const sent = decode(query.state orelse return false, &state, error.StateMismatch) catch return false;
    return std.mem.eql(u8, sent, expected);
}

pub const max_request_line_bytes = 8 * 1024;

test "the S256 challenge is RFC 7636's example" {
    const verifier_bytes = [_]u8{ 116, 24, 223, 180, 151, 153, 224, 37, 79, 250, 96, 125, 216, 173, 187, 186, 22, 212, 37, 77, 105, 214, 191, 240, 91, 88, 5, 88, 83, 132, 141, 121 };
    const verifier = secret(&verifier_bytes);
    try std.testing.expectEqualStrings("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", &verifier);
    try std.testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", &s256(&verifier));
}

test "a callback's query comes from a path or this port's address, each parameter once" {
    const state: Secret = @splat('s');
    const got = try callbackQuery(1455, &state, " `http://127.0.0.1:1455/auth/callback?code=c%2B&amp;state=" ++ state ++ "#frag` \n");
    try std.testing.expectEqualStrings("c%2B", got.code.?);
    try std.testing.expectEqual(@as(?[]const u8, null), got.client_id);
    try std.testing.expectEqualStrings("access_denied", (try callbackQuery(1455, &state, "/auth/callback?error=access_denied&state=" ++ state)).@"error".?);
    for ([_][]const u8{ "http://127.0.0.1:1456/auth/callback?code=c", "http://localhost:1455/auth/callback?code=c", "/other?code=c" }) |elsewhere|
        try std.testing.expectError(error.NotCallbackAddress, callbackQuery(1455, &state, elsewhere));
    try std.testing.expectError(error.InvalidCallback, callbackQuery(1455, &state, "/auth/callback?code=a&code=b&state=" ++ state));
    // Without this attempt's state, once, nothing is judged: the attempt waits on.
    for ([_][]const u8{ "/auth/callback?code=a&code=b", "/auth/callback?state=x&state=y", "/auth/callback?code=c&state=" ++ state ++ "&state=" ++ state }) |stray|
        try std.testing.expectError(error.StateMismatch, callbackQuery(1455, &state, stray));
    try std.testing.expectEqualStrings("x", (try callbackQuery(1455, &state, "/auth/callback?code=c&iss=x&state=" ++ state)).iss.?);
    try std.testing.expectError(error.InvalidCallback, callbackQuery(1455, &state, "/auth/callback?code=c&iss=x&iss=y&state=" ++ state));
    for ([_][]const u8{ "/auth/callback?code=c", "/auth/callback?code=c&state=t", "/auth/callback?code=c&state=" ++ state ++ "s" }) |forged|
        try std.testing.expectError(error.StateMismatch, callbackQuery(1455, &state, forged));
    var decoded: [8]u8 = undefined;
    try std.testing.expectEqualStrings("c+", try decode(got.code.?, &decoded, error.Bad));
    try std.testing.expectError(error.Bad, decode("%zz", &decoded, error.Bad));
}
