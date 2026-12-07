//! One MCP server's sign-in as the Host keeps it in a private file beside it:
//! the client it signed in as, the tokens, and whether a refresh is in flight.
//! Pure: encoding, parsing and the one table for its state. Like Codex sign-in,
//! a refresh is claimed first (generation + 1, `refresh_pending`) so two Hosts
//! never spend one refresh token, and a claim a crash interrupted is never retried.
const std = @import("std");
const Bounded = @import("../bounded.zig").Bounded;
const grant = @import("../oauth/grant.zig");

pub const version = 1;
pub const max_url_bytes = 2048;
pub const max_token_bytes = 16 * 1024;
pub const max_scope_bytes = 2048;
pub const max_client_bytes = 2048;
pub const max_file_bytes = 64 * 1024;

pub const State = enum { ready, refresh_pending, signed_out };

pub const Record = struct {
    generation: u64,
    state: State = .ready,
    /// The resource the tokens are for (RFC 8707), as its metadata named it.
    resource: Bounded(max_url_bytes) = .{},
    /// The authorization server that issued the client and tokens.
    issuer: Bounded(max_url_bytes) = .{},
    client_id: Bounded(max_client_bytes) = .{},
    client_secret: Bounded(max_client_bytes) = .{},
    auth_method: grant.AuthMethod = .none,
    token_endpoint: Bounded(max_url_bytes) = .{},
    revocation_endpoint: Bounded(max_url_bytes) = .{},
    /// Every scope asked for, space-separated; a step-up adds to it.
    scope: Bounded(max_scope_bytes) = .{},
    access_token: Bounded(max_token_bytes) = .{},
    refresh_token: Bounded(max_token_bytes) = .{},
    /// Unix seconds the access token stops working; 0 when the server did not say.
    expires_at: i64 = 0,

    pub fn client(self: *const Record) grant.Client {
        return .{ .id = self.client_id.slice(), .secret = if (self.client_secret.len == 0) null else self.client_secret.slice(), .method = self.auth_method };
    }

    pub fn wipe(self: *Record) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
    }
};

pub const Error = error{ InvalidRecord, UnsupportedVersion, RecordTooLarge, GenerationExhausted, SignedOut, RefreshRequiresSignIn, Superseded };

/// What happened to a record; `apply` is the one place its state changes.
pub const Event = enum { refresh_claimed, refreshed, signed_in, signed_out };

fn next(state: State, event: Event) Error!State {
    return switch (event) {
        .refresh_claimed => switch (state) {
            .ready => .refresh_pending,
            // A claim already made, maybe by a Host that crashed after sending it: the
            // refresh token may be spent, so only a new sign-in may replace it.
            .refresh_pending => error.RefreshRequiresSignIn,
            .signed_out => error.SignedOut,
        },
        .refreshed => switch (state) {
            .refresh_pending => .ready,
            .ready, .signed_out => error.Superseded,
        },
        .signed_in => .ready,
        .signed_out => .signed_out,
    };
}

/// Moves `record` on by `event` if it is still `expected_generation`, raising the
/// generation, so a writer holding an older read is refused.
pub fn apply(record: *Record, expected_generation: u64, event: Event) Error!void {
    if (record.generation != expected_generation) return error.Superseded;
    record.state = try next(record.state, event);
    record.generation = std.math.add(u64, record.generation, 1) catch return error.GenerationExhausted;
    if (event == .signed_out) {
        // The client stays, so signing in again needs no new registration.
        std.crypto.secureZero(u8, std.mem.asBytes(&record.access_token));
        std.crypto.secureZero(u8, std.mem.asBytes(&record.refresh_token));
        record.access_token.len = 0;
        record.refresh_token.len = 0;
        record.expires_at = 0;
    }
}

/// Puts new tokens into `record` (a sign-in or a refresh answer). A refresh that
/// returns no refresh token keeps the old one (RFC 6749 §6); one that returns no
/// scope keeps the scope asked for.
pub fn take(record: *Record, tokens: grant.Tokens, now_seconds: i64) error{InvalidRecord}!void {
    record.access_token.set(tokens.access_token) catch return error.InvalidRecord;
    if (tokens.refresh_token) |token| record.refresh_token.set(token) catch return error.InvalidRecord;
    if (tokens.scope) |scope| record.scope.set(scope) catch return error.InvalidRecord;
    record.expires_at = if (tokens.expires_in) |seconds| now_seconds +| @as(i64, @intCast(@min(seconds, std.math.maxInt(i32)))) else 0;
}

const Field = enum { generation, state, resource, issuer, client_id, client_secret, auth_method, token_endpoint, revocation_endpoint, scope, access_token, refresh_token, expires_at };

pub fn encode(record: *const Record, destination: []u8) Error![]const u8 {
    try validate(record);
    var writer: std.Io.Writer = .fixed(destination);
    writeFields(&writer, record) catch return error.RecordTooLarge;
    return writer.buffered();
}

fn writeFields(writer: *std.Io.Writer, record: *const Record) std.Io.Writer.Error!void {
    try writer.print("version={d}\n", .{version});
    inline for (comptime std.enums.values(Field)) |field| {
        const value = @field(record, @tagName(field));
        try writer.writeAll(@tagName(field) ++ "=");
        switch (@TypeOf(value)) {
            u64, i64 => try writer.print("{d}", .{value}),
            State, grant.AuthMethod => try writer.writeAll(@tagName(value)),
            else => try writer.writeAll(value.slice()),
        }
        try writer.writeByte('\n');
    }
}

/// Reads a record that `encode` wrote; anything else is refused whole.
pub fn parse(bytes: []const u8, record: *Record) Error!void {
    record.* = .{ .generation = 0 };
    errdefer record.wipe();
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const head = lines.next() orelse return error.InvalidRecord;
    if (!std.mem.eql(u8, head, std.fmt.comptimePrint("version={d}", .{version}))) return error.UnsupportedVersion;
    inline for (comptime std.enums.values(Field)) |field| {
        const line = lines.next() orelse return error.InvalidRecord;
        if (!std.mem.startsWith(u8, line, @tagName(field) ++ "=")) return error.InvalidRecord;
        const text = line[@tagName(field).len + 1 ..];
        const slot = &@field(record, @tagName(field));
        switch (@TypeOf(slot.*)) {
            u64, i64 => slot.* = std.fmt.parseInt(@TypeOf(slot.*), text, 10) catch return error.InvalidRecord,
            State, grant.AuthMethod => slot.* = std.meta.stringToEnum(@TypeOf(slot.*), text) orelse return error.InvalidRecord,
            else => slot.set(text) catch return error.InvalidRecord,
        }
    }
    if (!std.mem.eql(u8, lines.next() orelse return error.InvalidRecord, "") or lines.next() != null) return error.InvalidRecord;
    try validate(record);
}

fn validate(record: *const Record) Error!void {
    try printable(record.resource.slice(), .required);
    try printable(record.issuer.slice(), .required);
    try printable(record.client_id.slice(), .required);
    try printable(record.client_secret.slice(), .optional);
    try printable(record.token_endpoint.slice(), .required);
    try printable(record.revocation_endpoint.slice(), .optional);
    try scopeText(record.scope.slice());
    if ((record.auth_method == .none) != (record.client_secret.len == 0)) return error.InvalidRecord;
    if (record.expires_at < 0) return error.InvalidRecord;
    switch (record.state) {
        .signed_out => if (record.access_token.len != 0 or record.refresh_token.len != 0 or record.expires_at != 0) return error.InvalidRecord,
        .ready, .refresh_pending => {
            try printable(record.access_token.slice(), .required);
            try printable(record.refresh_token.slice(), .optional);
        },
    }
}

/// Printable ASCII with no spaces, so each value is one line and one token.
fn printable(value: []const u8, need: enum { required, optional }) Error!void {
    if (value.len == 0 and need == .required) return error.InvalidRecord;
    for (value) |byte| if (byte < 0x21 or byte > 0x7e) return error.InvalidRecord;
}

fn scopeText(value: []const u8) Error!void {
    for (value) |byte| if (byte < 0x20 or byte > 0x7e) return error.InvalidRecord;
}

fn testRecord() !Record {
    var record: Record = .{ .generation = 1 };
    try record.resource.set("https://mcp.example.test/mcp");
    try record.issuer.set("https://auth.example.test");
    try record.client_id.set("https://ruicode.com/oauth/client.json");
    try record.token_endpoint.set("https://auth.example.test/token");
    try record.scope.set("files:read files:write");
    try record.access_token.set("access.one");
    try record.refresh_token.set("refresh-one");
    record.expires_at = 1_800_000_000;
    return record;
}

test "a record reads back exactly as written, and nothing else reads" {
    var record = try testRecord();
    var buffer: [max_file_bytes]u8 = undefined;
    const bytes = try encode(&record, &buffer);
    var back: Record = undefined;
    try parse(bytes, &back);
    try std.testing.expectEqualStrings(bytes, try encode(&back, buffer[bytes.len..]));
    try std.testing.expectEqualStrings("files:read files:write", back.scope.slice());

    var broken: [max_file_bytes]u8 = undefined;
    const Case = struct { from: []const u8, to: []const u8, err: Error };
    for ([_]Case{
        .{ .from = "version=1", .to = "version=2", .err = error.UnsupportedVersion },
        .{ .from = "state=ready", .to = "state=odd", .err = error.InvalidRecord },
        .{ .from = "generation=1", .to = "generation=x", .err = error.InvalidRecord },
        .{ .from = "access_token=access.one", .to = "access_token=", .err = error.InvalidRecord },
        .{ .from = "access_token=access.one", .to = "access_token=a b", .err = error.InvalidRecord },
        .{ .from = "auth_method=none", .to = "auth_method=client_secret_basic", .err = error.InvalidRecord },
        .{ .from = "expires_at=1800000000\n", .to = "expires_at=1800000000\nextra=1\n", .err = error.InvalidRecord },
        .{ .from = "issuer=", .to = "resource=", .err = error.InvalidRecord },
    }) |case| {
        const at = std.mem.indexOf(u8, bytes, case.from).?;
        const edited = try std.fmt.bufPrint(&broken, "{s}{s}{s}", .{ bytes[0..at], case.to, bytes[at + case.from.len ..] });
        try std.testing.expectError(case.err, parse(edited, &back));
    }
}

test "a record's state moves only by its table, and every move needs the generation read" {
    const all_states = std.enums.values(State);
    const all_events = std.enums.values(Event);
    for (all_states) |state| for (all_events) |event| {
        var record = try testRecord();
        record.state = state;
        if (state == .signed_out) {
            record.access_token.len = 0;
            record.refresh_token.len = 0;
            record.expires_at = 0;
        }
        const want: Error!State = switch (event) {
            .refresh_claimed => switch (state) {
                .ready => .refresh_pending,
                .refresh_pending => error.RefreshRequiresSignIn,
                .signed_out => error.SignedOut,
            },
            .refreshed => if (state == .refresh_pending) .ready else error.Superseded,
            .signed_in => .ready,
            .signed_out => .signed_out,
        };
        try std.testing.expectError(error.Superseded, apply(&record, 0, event));
        if (want) |state_after| {
            try apply(&record, 1, event);
            try std.testing.expectEqual(state_after, record.state);
            try std.testing.expectEqual(@as(u64, 2), record.generation);
            if (event == .signed_out) {
                try std.testing.expect(record.access_token.len == 0 and record.refresh_token.len == 0);
                try std.testing.expectEqualStrings("https://ruicode.com/oauth/client.json", record.client_id.slice());
            }
        } else |err| {
            try std.testing.expectError(err, apply(&record, 1, event));
            try std.testing.expectEqual(@as(u64, 1), record.generation);
        }
    };
}

test "new tokens replace the old, keeping a refresh token and scope the answer left out" {
    var record = try testRecord();
    try take(&record, .{ .access_token = "access.two", .refresh_token = null, .expires_in = 3600, .scope = null }, 1_000);
    try std.testing.expectEqualStrings("access.two", record.access_token.slice());
    try std.testing.expectEqualStrings("refresh-one", record.refresh_token.slice());
    try std.testing.expectEqualStrings("files:read files:write", record.scope.slice());
    try std.testing.expectEqual(@as(i64, 4_600), record.expires_at);
    try take(&record, .{ .access_token = "access.three", .refresh_token = "refresh-two", .expires_in = null, .scope = "files:read" }, 2_000);
    try std.testing.expectEqualStrings("refresh-two", record.refresh_token.slice());
    try std.testing.expectEqualStrings("files:read", record.scope.slice());
    try std.testing.expectEqual(@as(i64, 0), record.expires_at);
}
