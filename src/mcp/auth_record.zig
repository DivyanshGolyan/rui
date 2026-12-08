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
    /// The access token came from a refresh, not a sign-in: if the server refuses
    /// it, refreshing again would loop, so only a sign-in can help. Kept here so
    /// every Host and a restarted one agree.
    refreshed: bool = false,

    pub fn client(self: *const Record) grant.Client {
        return .{ .id = self.client_id.slice(), .secret = if (self.client_secret.len == 0) null else self.client_secret.slice(), .method = self.auth_method };
    }

    pub fn wipe(self: *Record) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
    }

    /// How to revoke this sign-in's token (RFC 7009), or null when it holds none
    /// or its server offers no revocation.
    pub fn revocation(self: *const Record) ?Revocation {
        if (self.state == .signed_out or self.revocation_endpoint.len == 0) return null;
        const token = if (self.refresh_token.len != 0) self.refresh_token.slice() else self.access_token.slice();
        if (token.len == 0) return null;
        return .{ .endpoint = self.revocation_endpoint.slice(), .token = token, .client = self.client() };
    }

    pub fn signedOut(self: *const Record) bool {
        return self.state == .signed_out;
    }
};

pub const Revocation = struct { endpoint: []const u8, token: []const u8, client: grant.Client };

/// Where a new sign-in's client signs in, and for what, before it holds tokens.
pub const Registration = struct {
    resource: []const u8,
    issuer: []const u8,
    client: grant.Client,
    token_endpoint: []const u8,
    revocation_endpoint: []const u8 = "",
    scope: []const u8 = "",
};

/// The record of a new sign-in: `registration`'s client holding `tokens`.
pub fn signedIn(registration: Registration, tokens: grant.Tokens, now_seconds: i64, out: *Record) Error!void {
    out.* = .{ .generation = 0 };
    const texts = [_]struct { *Bounded(max_url_bytes), []const u8 }{
        .{ &out.resource, registration.resource },
        .{ &out.issuer, registration.issuer },
        .{ &out.token_endpoint, registration.token_endpoint },
        .{ &out.revocation_endpoint, registration.revocation_endpoint },
    };
    for (texts) |field| field[0].set(field[1]) catch return error.InvalidRecord;
    out.client_id.set(registration.client.id) catch return error.InvalidRecord;
    out.client_secret.set(registration.client.secret orelse "") catch return error.InvalidRecord;
    out.auth_method = registration.client.method;
    out.scope.set(registration.scope) catch return error.InvalidRecord;
    try apply(out, 0, .{ .signed_in = tokens }, now_seconds);
}

pub const Error = error{ InvalidRecord, UnsupportedVersion, RecordTooLarge, GenerationExhausted, SignedOut, RefreshRequiresSignIn, Superseded };

/// What happened to a record; `apply` is the one place its state and tokens change.
pub const Event = union(enum) {
    /// This Host is about to send the refresh token.
    refresh_claimed,
    /// The claimed refresh is known never to have reached the server (it failed
    /// before sending, or was cancelled first), so the refresh token is unspent.
    refresh_rolled_back,
    refreshed: grant.Tokens,
    signed_in: grant.Tokens,
    signed_out,
};

fn next(state: State, event: std.meta.Tag(Event)) Error!State {
    return switch (event) {
        .refresh_claimed => switch (state) {
            .ready => .refresh_pending,
            // A claim already made, maybe by a Host that crashed after sending it: the
            // refresh token may be spent, so only a new sign-in may replace it.
            .refresh_pending => error.RefreshRequiresSignIn,
            .signed_out => error.SignedOut,
        },
        .refresh_rolled_back, .refreshed => switch (state) {
            .refresh_pending => .ready,
            .ready, .signed_out => error.Superseded,
        },
        .signed_in => .ready,
        .signed_out => .signed_out,
    };
}

/// Moves `record` on by `event` if it is still `expected_generation`, raising the
/// generation, so a writer holding an older read is refused. All or nothing: a
/// refused event leaves every field as it was.
/// A signed-in record for tests elsewhere, so they name no field.
pub fn testing(access_token: []const u8, refresh_token: []const u8, expires_at: i64, token_endpoint: []const u8) !Record {
    if (!@import("builtin").is_test) @compileError("test-only record");
    var record: Record = .{ .generation = 0, .expires_at = expires_at };
    try record.resource.set("https://mcp.example.test/mcp");
    try record.issuer.set("https://auth.example.test");
    try record.client_id.set("rui-test");
    try record.token_endpoint.set(token_endpoint);
    try record.access_token.set(access_token);
    try record.refresh_token.set(refresh_token);
    return record;
}

pub fn apply(record: *Record, expected_generation: u64, event: Event, now_seconds: i64) Error!void {
    if (record.generation != expected_generation) return error.Superseded;
    const state = try next(record.state, event);
    const generation = std.math.add(u64, record.generation, 1) catch return error.GenerationExhausted;
    switch (event) {
        .refreshed, .signed_in => |tokens| try fits(tokens),
        else => {},
    }
    record.state = state;
    record.generation = generation;
    switch (event) {
        .refreshed => |tokens| {
            take(record, tokens, now_seconds);
            record.refreshed = true;
        },
        .signed_in => |tokens| {
            take(record, tokens, now_seconds);
            record.refreshed = false;
        },
        // The client stays, so signing in again needs no new registration.
        .signed_out => {
            std.crypto.secureZero(u8, std.mem.asBytes(&record.access_token));
            std.crypto.secureZero(u8, std.mem.asBytes(&record.refresh_token));
            record.access_token.len = 0;
            record.refresh_token.len = 0;
            record.expires_at = 0;
            record.refreshed = false;
        },
        .refresh_claimed, .refresh_rolled_back => {},
    }
}

/// Makes `fresh`, a whole new sign-in (perhaps with a new client), the record that
/// replaces `current`: ready, one generation past it so an older writer is refused.
pub fn replacing(current: ?*const Record, fresh: *Record) Error!void {
    const after = if (current) |record| record.generation else 0;
    fresh.generation = std.math.add(u64, after, 1) catch return error.GenerationExhausted;
    fresh.state = .ready;
    fresh.refreshed = false;
    try validate(fresh);
}

/// Whether `take` can store every token as `encode` will write it.
fn fits(tokens: grant.Tokens) Error!void {
    if (tokens.access_token.len > max_token_bytes) return error.InvalidRecord;
    try printable(tokens.access_token, .required);
    if (tokens.refresh_token) |token| {
        if (token.len > max_token_bytes) return error.InvalidRecord;
        try printable(token, .optional);
    }
    if (tokens.scope) |scope| {
        if (scope.len > max_scope_bytes) return error.InvalidRecord;
        try scopeText(scope);
    }
}

/// Puts tokens `fits` accepted into `record`. A refresh that returns no refresh
/// token keeps the old one (RFC 6749 §6); one that returns no scope keeps the
/// scope asked for.
fn take(record: *Record, tokens: grant.Tokens, now_seconds: i64) void {
    record.access_token.set(tokens.access_token) catch unreachable;
    if (tokens.refresh_token) |token| record.refresh_token.set(token) catch unreachable;
    if (tokens.scope) |scope| record.scope.set(scope) catch unreachable;
    record.expires_at = if (tokens.expires_in) |seconds| now_seconds +| @as(i64, @intCast(@min(seconds, std.math.maxInt(i32)))) else 0;
}

const Field = enum { generation, state, resource, issuer, client_id, client_secret, auth_method, token_endpoint, revocation_endpoint, scope, access_token, refresh_token, expires_at, refreshed };

/// One field of a record, as the file's line for it reads and writes it.
const Value = union(enum) {
    generation: *u64,
    expires_at: *i64,
    refreshed: *bool,
    state: *State,
    auth_method: *grant.AuthMethod,
    text: struct { bytes: []u8, len: *usize },
};

fn fieldOf(record: *Record, field: Field) Value {
    return switch (field) {
        .generation => .{ .generation = &record.generation },
        .expires_at => .{ .expires_at = &record.expires_at },
        .refreshed => .{ .refreshed = &record.refreshed },
        .state => .{ .state = &record.state },
        .auth_method => .{ .auth_method = &record.auth_method },
        .resource => text(&record.resource),
        .issuer => text(&record.issuer),
        .client_id => text(&record.client_id),
        .client_secret => text(&record.client_secret),
        .token_endpoint => text(&record.token_endpoint),
        .revocation_endpoint => text(&record.revocation_endpoint),
        .scope => text(&record.scope),
        .access_token => text(&record.access_token),
        .refresh_token => text(&record.refresh_token),
    };
}

fn text(bounded: anytype) Value {
    return .{ .text = .{ .bytes = &bounded.bytes, .len = &bounded.len } };
}

pub fn encode(record: *const Record, destination: []u8) Error![]const u8 {
    try validate(record);
    var writer: std.Io.Writer = .fixed(destination);
    writeFields(&writer, record) catch return error.RecordTooLarge;
    return writer.buffered();
}

fn writeFields(writer: *std.Io.Writer, record: *const Record) std.Io.Writer.Error!void {
    try writer.print("version={d}\n", .{version});
    for (std.enums.values(Field)) |field| {
        try writer.print("{t}=", .{field});
        // Read only: `fieldOf` serves parse too, which writes through it.
        switch (fieldOf(@constCast(record), field)) {
            .generation => |number| try writer.print("{d}", .{number.*}),
            .expires_at => |number| try writer.print("{d}", .{number.*}),
            .refreshed => |flag| try writer.writeAll(if (flag.*) "yes" else "no"),
            .state => |state| try writer.print("{t}", .{state.*}),
            .auth_method => |method| try writer.print("{t}", .{method.*}),
            .text => |bounded| try writer.writeAll(bounded.bytes[0..bounded.len.*]),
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
    for (std.enums.values(Field)) |field| {
        const line = lines.next() orelse return error.InvalidRecord;
        const name, const content = splitLine(line) orelse return error.InvalidRecord;
        if (std.meta.stringToEnum(Field, name) != field) return error.InvalidRecord;
        switch (fieldOf(record, field)) {
            .generation => |number| number.* = std.fmt.parseInt(u64, content, 10) catch return error.InvalidRecord,
            .expires_at => |number| number.* = std.fmt.parseInt(i64, content, 10) catch return error.InvalidRecord,
            .refreshed => |flag| flag.* = if (std.mem.eql(u8, content, "yes")) true else if (std.mem.eql(u8, content, "no")) false else return error.InvalidRecord,
            .state => |state| state.* = std.meta.stringToEnum(State, content) orelse return error.InvalidRecord,
            .auth_method => |method| method.* = std.meta.stringToEnum(grant.AuthMethod, content) orelse return error.InvalidRecord,
            .text => |bounded| {
                if (content.len > bounded.bytes.len) return error.InvalidRecord;
                @memcpy(bounded.bytes[0..content.len], content);
                bounded.len.* = content.len;
            },
        }
    }
    if (!std.mem.eql(u8, lines.next() orelse return error.InvalidRecord, "") or lines.next() != null) return error.InvalidRecord;
    // Every text field is printable ASCII, so also valid UTF-8, as Bounded keeps it.
    try validate(record);
}

fn splitLine(line: []const u8) ?struct { []const u8, []const u8 } {
    const equals = std.mem.indexOfScalar(u8, line, '=') orelse return null;
    return .{ line[0..equals], line[equals + 1 ..] };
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
        .signed_out => if (record.access_token.len != 0 or record.refresh_token.len != 0 or record.expires_at != 0 or record.refreshed) return error.InvalidRecord,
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
        .{ .from = "refreshed=no\n", .to = "refreshed=no\nextra=1\n", .err = error.InvalidRecord },
        .{ .from = "refreshed=no", .to = "refreshed=1", .err = error.InvalidRecord },
        .{ .from = "issuer=", .to = "resource=", .err = error.InvalidRecord },
    }) |case| {
        const at = std.mem.indexOf(u8, bytes, case.from).?;
        const edited = try std.fmt.bufPrint(&broken, "{s}{s}{s}", .{ bytes[0..at], case.to, bytes[at + case.from.len ..] });
        try std.testing.expectError(case.err, parse(edited, &back));
    }
}

const test_tokens: grant.Tokens = .{ .access_token = "access.two", .refresh_token = "refresh-two", .expires_in = 60, .scope = null };

fn testEvent(tag: std.meta.Tag(Event)) Event {
    return switch (tag) {
        .refresh_claimed => .refresh_claimed,
        .refresh_rolled_back => .refresh_rolled_back,
        .refreshed => .{ .refreshed = test_tokens },
        .signed_in => .{ .signed_in = test_tokens },
        .signed_out => .signed_out,
    };
}

fn expectUnchanged(before: *const Record, after: *const Record) !void {
    var a: [max_file_bytes]u8 = undefined;
    var b: [max_file_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(try encode(before, &a), try encode(after, &b));
}

test "a record's state moves only by its table, every move needs the generation read, and a refused move changes nothing" {
    for (std.enums.values(State)) |state| for (std.enums.values(std.meta.Tag(Event))) |tag| {
        var record = try testRecord();
        record.state = state;
        // Starts as a refresh's tokens, so a sign-in visibly clears the mark.
        record.refreshed = state != .signed_out;
        if (state == .signed_out) {
            record.access_token.len = 0;
            record.refresh_token.len = 0;
            record.expires_at = 0;
        }
        const before = record;
        const event = testEvent(tag);
        const want: Error!State = switch (tag) {
            .refresh_claimed => switch (state) {
                .ready => .refresh_pending,
                .refresh_pending => error.RefreshRequiresSignIn,
                .signed_out => error.SignedOut,
            },
            .refresh_rolled_back, .refreshed => if (state == .refresh_pending) .ready else error.Superseded,
            .signed_in => .ready,
            .signed_out => .signed_out,
        };
        try std.testing.expectError(error.Superseded, apply(&record, 0, event, 1_000));
        try expectUnchanged(&before, &record);
        if (want) |state_after| {
            try apply(&record, 1, event, 1_000);
            try std.testing.expectEqual(state_after, record.state);
            try std.testing.expectEqual(@as(u64, 2), record.generation);
            try std.testing.expectEqualStrings("https://ruicode.com/oauth/client.json", record.client_id.slice());
            try std.testing.expectEqual(switch (tag) {
                .refreshed => true,
                .signed_in, .signed_out => false,
                .refresh_claimed, .refresh_rolled_back => before.refreshed,
            }, record.refreshed);
            switch (tag) {
                .signed_out => try std.testing.expect(record.access_token.len == 0 and record.refresh_token.len == 0),
                .refreshed, .signed_in => try std.testing.expectEqualStrings("access.two", record.access_token.slice()),
                .refresh_claimed, .refresh_rolled_back => try std.testing.expectEqualStrings(before.access_token.slice(), record.access_token.slice()),
            }
        } else |err| {
            try std.testing.expectError(err, apply(&record, 1, event, 1_000));
            try expectUnchanged(&before, &record);
        }
    };
}

test "tokens the file cannot hold are refused whole" {
    var long: [max_token_bytes + 1]u8 = @splat('a');
    const Case = grant.Tokens;
    for ([_]Case{
        .{ .access_token = "", .refresh_token = null, .expires_in = null, .scope = null },
        .{ .access_token = &long, .refresh_token = null, .expires_in = null, .scope = null },
        .{ .access_token = "access.two", .refresh_token = &long, .expires_in = null, .scope = null },
        .{ .access_token = "access.two", .refresh_token = "a\nb", .expires_in = null, .scope = null },
        .{ .access_token = "access.two", .refresh_token = null, .expires_in = null, .scope = long[0 .. max_scope_bytes + 1] },
        .{ .access_token = "access.two", .refresh_token = null, .expires_in = null, .scope = "a\nb" },
    }) |tokens| {
        var record = try testRecord();
        record.state = .refresh_pending;
        const before = record;
        try std.testing.expectError(error.InvalidRecord, apply(&record, 1, .{ .refreshed = tokens }, 1_000));
        try expectUnchanged(&before, &record);
    }
}

test "new tokens replace the old, keeping a refresh token and scope the answer left out" {
    var record = try testRecord();
    try apply(&record, 1, .{ .signed_in = .{ .access_token = "access.two", .refresh_token = null, .expires_in = 3600, .scope = null } }, 1_000);
    try std.testing.expectEqualStrings("access.two", record.access_token.slice());
    try std.testing.expectEqualStrings("refresh-one", record.refresh_token.slice());
    try std.testing.expectEqualStrings("files:read files:write", record.scope.slice());
    try std.testing.expectEqual(@as(i64, 4_600), record.expires_at);
    try apply(&record, 2, .{ .signed_in = .{ .access_token = "access.three", .refresh_token = "refresh-two", .expires_in = null, .scope = "files:read" } }, 2_000);
    try std.testing.expectEqualStrings("refresh-two", record.refresh_token.slice());
    try std.testing.expectEqualStrings("files:read", record.scope.slice());
    try std.testing.expectEqual(@as(i64, 0), record.expires_at);
}

test "a new sign-in replaces any record one generation past it" {
    var fresh = try testRecord();
    try replacing(null, &fresh);
    try std.testing.expectEqual(@as(u64, 1), fresh.generation);
    var current = try testRecord();
    current.generation = 7;
    current.state = .refresh_pending;
    fresh.refreshed = true;
    try replacing(&current, &fresh);
    try std.testing.expectEqual(@as(u64, 8), fresh.generation);
    try std.testing.expect(!fresh.refreshed);
    try std.testing.expectEqual(State.ready, fresh.state);
    current.generation = std.math.maxInt(u64);
    try std.testing.expectError(error.GenerationExhausted, replacing(&current, &fresh));
    fresh.access_token.len = 0;
    try std.testing.expectError(error.InvalidRecord, replacing(null, &fresh));
}
