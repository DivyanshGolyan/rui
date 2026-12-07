//! Reads the Bearer challenge an OAuth-protected resource sends in
//! `WWW-Authenticate` (RFC 6750 §3): where its metadata lives (RFC 9728 §5.1),
//! the scope it asks for, and why it refused.
const std = @import("std");

pub const Refusal = enum { invalid_request, invalid_token, insufficient_scope, other };

pub const Challenge = struct {
    resource_metadata: ?[]const u8 = null,
    scope: ?[]const u8 = null,
    refusal: ?Refusal = null,
};

const Found = struct {
    resource_metadata: ?[]const u8 = null,
    scope: ?[]const u8 = null,
    refusal_text: ?[]const u8 = null,
};

pub const Error = error{ Malformed, NoSpace };

/// The first Bearer challenge in `value`, a field value or every field line of
/// it joined by ", " (RFC 9110 §5.3), or null when none is Bearer.
/// Quoted values are unescaped into `buffer`, which the result borrows.
pub fn bearer(value: []const u8, buffer: []u8) Error!?Challenge {
    var reader: Reader = .{ .text = value, .out = buffer };
    reader.skipSeparators();
    while (!reader.done()) {
        const scheme = reader.token();
        if (scheme.len == 0) return error.Malformed;
        const is_bearer = std.ascii.eqlIgnoreCase(scheme, "Bearer");
        if (reader.peek() == ' ') {
            reader.skipSpace();
            // A credential in token68 form, not params; Bearer challenges never send one.
            if (!reader.atParam()) reader.skipToken68();
        }
        var found: Found = .{};
        while (try reader.param()) |param| {
            if (!is_bearer) continue;
            const slot = if (std.ascii.eqlIgnoreCase(param.name, "resource_metadata"))
                &found.resource_metadata
            else if (std.ascii.eqlIgnoreCase(param.name, "scope"))
                &found.scope
            else if (std.ascii.eqlIgnoreCase(param.name, "error"))
                &found.refusal_text
            else
                continue;
            if (slot.* != null) return error.Malformed;
            slot.* = param.value;
        }
        if (is_bearer) return .{
            .resource_metadata = found.resource_metadata,
            .scope = found.scope,
            .refusal = if (found.refusal_text) |text| std.meta.stringToEnum(Refusal, text) orelse .other else null,
        };
        reader.skipSeparators();
    }
    return null;
}

const Param = struct { name: []const u8, value: []const u8 };

const Reader = struct {
    text: []const u8,
    at: usize = 0,
    out: []u8,
    used: usize = 0,

    fn done(self: *const Reader) bool {
        return self.at == self.text.len;
    }

    fn peek(self: *const Reader) ?u8 {
        return if (self.done()) null else self.text[self.at];
    }

    fn skipSpace(self: *Reader) void {
        while (self.peek()) |byte| if (byte == ' ' or byte == '\t') {
            self.at += 1;
        } else break;
    }

    fn skipSeparators(self: *Reader) void {
        while (self.peek()) |byte| if (byte == ' ' or byte == '\t' or byte == ',') {
            self.at += 1;
        } else break;
    }

    fn token(self: *Reader) []const u8 {
        const start = self.at;
        while (self.peek()) |byte| if (isTokenByte(byte)) {
            self.at += 1;
        } else break;
        return self.text[start..self.at];
    }

    fn skipToken68(self: *Reader) void {
        while (self.peek()) |byte| if (isTokenByte(byte) or byte == '/') {
            self.at += 1;
        } else break;
        while (self.peek() == '=') self.at += 1;
    }

    /// Whether an auth-param (`name = value`) starts here, rather than the next
    /// challenge's scheme or a token68 ending in '=' padding.
    fn atParam(self: *Reader) bool {
        const start = self.at;
        defer self.at = start;
        if (self.token().len == 0) return false;
        self.skipSpace();
        if (self.peek() != '=') return false;
        self.at += 1;
        self.skipSpace();
        const next = self.peek() orelse return false;
        return next != ',' and next != '=';
    }

    /// The current challenge's next auth-param, or null where it ends.
    fn param(self: *Reader) Error!?Param {
        const start = self.at;
        self.skipSeparators();
        if (!self.atParam()) {
            self.at = start;
            return null;
        }
        const name = self.token();
        self.skipSpace();
        self.at += 1;
        self.skipSpace();
        const value = if (self.peek() == '"') try self.quoted() else self.token();
        if (value.len == 0 and self.text[self.at - 1] != '"') return error.Malformed;
        return .{ .name = name, .value = value };
    }

    fn quoted(self: *Reader) Error![]const u8 {
        self.at += 1;
        const start = self.used;
        while (self.peek()) |byte| {
            self.at += 1;
            const kept = if (byte == '"') return self.out[start..self.used] else if (byte == '\\') escaped: {
                const next = self.peek() orelse return error.Malformed;
                self.at += 1;
                break :escaped next;
            } else byte;
            if ((kept < 0x20 and kept != '\t') or kept == 0x7f) return error.Malformed;
            if (self.used == self.out.len) return error.NoSpace;
            self.out[self.used] = kept;
            self.used += 1;
        }
        return error.Malformed;
    }
};

const token_bytes = "!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

fn isTokenByte(byte: u8) bool {
    return std.mem.indexOfScalar(u8, token_bytes, byte) != null;
}

test "the first Bearer challenge gives its metadata, scope and refusal" {
    var buffer: [256]u8 = undefined;
    const Case = struct { value: []const u8, want: ?Challenge };
    const metadata = "https://mcp.example.test/.well-known/oauth-protected-resource";
    for ([_]Case{
        .{ .value = "Bearer resource_metadata=\"" ++ metadata ++ "\"", .want = .{ .resource_metadata = metadata } },
        .{ .value = "bearer  error=\"insufficient_scope\" , scope=\"files:read files:write\",resource_metadata=\"" ++ metadata ++ "\"", .want = .{ .resource_metadata = metadata, .scope = "files:read files:write", .refusal = .insufficient_scope } },
        .{ .value = "Bearer error=invalid_token", .want = .{ .refusal = .invalid_token } },
        .{ .value = "Bearer error=\"temporarily_unavailable\"", .want = .{ .refusal = .other } },
        .{ .value = "Bearer", .want = .{} },
        .{ .value = "Bearer realm=\"a \\\"b\\\" c\", scope=\"s\"", .want = .{ .scope = "s" } },
        .{ .value = "Basic realm=\"x\", charset=UTF-8, Bearer scope=\"s\"", .want = .{ .scope = "s" } },
        .{ .value = "Negotiate abc+/def==, Bearer scope=\"s\"", .want = .{ .scope = "s" } },
        .{ .value = "Basic realm=\"x\"", .want = null },
        .{ .value = "", .want = null },
        .{ .value = "Bearer scope=\"a\", Bearer scope=\"b\"", .want = .{ .scope = "a" } },
    }) |case| {
        const got = try bearer(case.value, &buffer);
        if (case.want) |want| {
            const challenge = got orelse return error.TestExpectedChallenge;
            try expectOptional(want.resource_metadata, challenge.resource_metadata);
            try expectOptional(want.scope, challenge.scope);
            try std.testing.expectEqual(want.refusal, challenge.refusal);
        } else try std.testing.expectEqual(@as(?Challenge, null), got);
    }
}

test "a malformed or oversized Bearer challenge is refused, never half read" {
    var small: [4]u8 = undefined;
    try std.testing.expectError(error.NoSpace, bearer("Bearer scope=\"files:read\"", &small));
    var buffer: [64]u8 = undefined;
    for ([_][]const u8{
        "Bearer scope=\"unterminated",
        "Bearer scope=\"a\", scope=\"b\"",
        "Bearer scope=\"bad\x01byte\"",
        "=x",
    }) |value| {
        if (bearer(value, &buffer)) |_| return error.TestExpectedError else |_| {}
    }
}

fn expectOptional(want: ?[]const u8, got: ?[]const u8) !void {
    if (want) |text| try std.testing.expectEqualStrings(text, got orelse return error.TestExpectedValue) else try std.testing.expectEqual(@as(?[]const u8, null), got);
}
