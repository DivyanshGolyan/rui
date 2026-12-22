const std = @import("std");
const Bounded = @import("../bounded.zig").Bounded;
const isBounded = @import("../bounded.zig").isBounded;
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
    resource: Bounded(max_url_bytes) = .{},
    issuer: Bounded(max_url_bytes) = .{},
    client_id: Bounded(max_client_bytes) = .{},
    client_secret: Bounded(max_client_bytes) = .{},
    auth_method: grant.AuthMethod = .none,
    token_endpoint: Bounded(max_url_bytes) = .{},
    revocation_endpoint: Bounded(max_url_bytes) = .{},
    scope: Bounded(max_scope_bytes) = .{},
    access_token: Bounded(max_token_bytes) = .{},
    refresh_token: Bounded(max_token_bytes) = .{},
    expires_at: i64 = 0,
    refreshed: bool = false,
    required_scope: Bounded(max_scope_bytes) = .{},

    pub fn client(self: *const Record) grant.Client {
        return .{ .id = self.client_id.slice(), .secret = if (self.client_secret.len == 0) null else self.client_secret.slice(), .method = self.auth_method };
    }

    pub fn wipe(self: *Record) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
    }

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

pub const Registration = struct {
    resource: []const u8,
    issuer: []const u8,
    client: grant.Client,
    token_endpoint: []const u8,
    revocation_endpoint: []const u8 = "",
    scope: []const u8 = "",
};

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

pub const Event = union(enum) {
    scope_requested: []const u8,
    refresh_claimed,
    refresh_rolled_back,
    refreshed: grant.Tokens,
    signed_in: grant.Tokens,
    signed_out,
};

fn next(state: State, event: std.meta.Tag(Event)) Error!State {
    return switch (event) {
        .scope_requested => if (state == .signed_out) error.SignedOut else state,
        .refresh_claimed => switch (state) {
            .ready => .refresh_pending,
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
    const generation = if (event == .scope_requested) record.generation else std.math.add(u64, record.generation, 1) catch return error.GenerationExhausted;
    switch (event) {
        .scope_requested => |scope| {
            if (scope.len == 0 or scope.len > max_scope_bytes) return error.InvalidRecord;
            try requiredScopeText(scope);
            record.required_scope = try mergeScopes(&.{ record.required_scope.slice(), scope });
        },
        .refreshed, .signed_in => |tokens| {
            try fits(tokens);
            take(record, tokens, now_seconds);
            record.refreshed = event == .refreshed;
            if (event == .signed_in) record.required_scope.len = 0;
        },
        .signed_out => {
            std.crypto.secureZero(u8, std.mem.asBytes(&record.access_token));
            std.crypto.secureZero(u8, std.mem.asBytes(&record.refresh_token));
            record.access_token.len = 0;
            record.refresh_token.len = 0;
            record.expires_at = 0;
            record.refreshed = false;
            record.required_scope.len = 0;
        },
        .refresh_claimed, .refresh_rolled_back => {},
    }
    record.state = state;
    record.generation = generation;
}

pub fn replacing(current: ?*const Record, fresh: *Record) Error!void {
    const after = if (current) |record| record.generation else 0;
    fresh.generation = std.math.add(u64, after, 1) catch return error.GenerationExhausted;
    fresh.state = .ready;
    fresh.refreshed = false;
    fresh.required_scope.len = 0;
    try validate(fresh);
}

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

/// RFC 6749 §6: a refresh may return no refresh token, and then the old one
/// stays. One that returns no scope keeps the scope asked for.
fn take(record: *Record, tokens: grant.Tokens, now_seconds: i64) void {
    record.access_token.set(tokens.access_token) catch unreachable;
    if (tokens.refresh_token) |token| record.refresh_token.set(token) catch unreachable;
    if (tokens.scope) |scope| record.scope.set(scope) catch unreachable;
    record.expires_at = if (tokens.expires_in) |seconds| now_seconds +| @as(i64, @intCast(@min(seconds, std.math.maxInt(i32)))) else 0;
}

const Field = enum { generation, state, resource, issuer, client_id, client_secret, auth_method, token_endpoint, revocation_endpoint, scope, access_token, refresh_token, expires_at, refreshed, required_scope };

comptime {
    if (@typeInfo(Record).@"struct".field_names.len != std.enums.values(Field).len) @compileError("every Record field has a line");
}

fn writeValue(writer: *std.Io.Writer, value: anytype) std.Io.Writer.Error!void {
    const T = @TypeOf(value.*);
    if (comptime isBounded(T)) return writer.writeAll(value.slice());
    switch (@typeInfo(T)) {
        .int => try writer.print("{d}", .{value.*}),
        .bool => try writer.writeAll(if (value.*) "yes" else "no"),
        .@"enum" => try writer.print("{t}", .{value.*}),
        else => @compileError("no line form for " ++ @typeName(T)),
    }
}

fn readValue(content: []const u8, value: anytype) Error!void {
    const T = @TypeOf(value.*);
    if (comptime isBounded(T)) return value.set(content) catch error.InvalidRecord;
    value.* = switch (@typeInfo(T)) {
        .int => std.fmt.parseInt(T, content, 10) catch return error.InvalidRecord,
        .bool => if (std.mem.eql(u8, content, "yes")) true else if (std.mem.eql(u8, content, "no")) false else return error.InvalidRecord,
        .@"enum" => std.meta.stringToEnum(T, content) orelse return error.InvalidRecord,
        else => @compileError("no line form for " ++ @typeName(T)),
    };
}

pub fn encode(record: *const Record, destination: []u8) Error![]const u8 {
    try validate(record);
    var writer: std.Io.Writer = .fixed(destination);
    writeFields(&writer, record) catch return error.RecordTooLarge;
    return writer.buffered();
}

fn writeFields(writer: *std.Io.Writer, record: *const Record) std.Io.Writer.Error!void {
    try writer.print("version={d}\n", .{version});
    inline for (comptime std.enums.values(Field)) |field| {
        if (field == .required_scope and record.required_scope.len == 0) return;
        const name = @tagName(field);
        try writer.writeAll(name ++ "=");
        try writeValue(writer, &@field(record, name));
        try writer.writeByte('\n');
    }
}

pub fn parse(bytes: []const u8, record: *Record) Error!void {
    record.* = .{ .generation = 0 };
    errdefer record.wipe();
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const head = lines.next() orelse return error.InvalidRecord;
    if (!std.mem.eql(u8, head, std.fmt.comptimePrint("version={d}", .{version}))) return error.UnsupportedVersion;
    inline for (comptime std.enums.values(Field)) |field| {
        if (field != .required_scope or lines.rest().len != 0) {
            const line = lines.next() orelse return error.InvalidRecord;
            const name = @tagName(field);
            const read, const content = splitLine(line) orelse return error.InvalidRecord;
            if (!std.mem.eql(u8, read, name)) return error.InvalidRecord;
            try readValue(content, &@field(record, name));
        }
    }
    if (!std.mem.eql(u8, lines.next() orelse return error.InvalidRecord, "") or lines.next() != null) return error.InvalidRecord;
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
    try requiredScopeText(record.required_scope.slice());
    if ((record.auth_method == .none) != (record.client_secret.len == 0)) return error.InvalidRecord;
    if (record.expires_at < 0) return error.InvalidRecord;
    switch (record.state) {
        .signed_out => if (record.required_scope.len != 0 or record.access_token.len != 0 or record.refresh_token.len != 0 or record.expires_at != 0 or record.refreshed) return error.InvalidRecord,
        .ready, .refresh_pending => {
            try printable(record.access_token.slice(), .required);
            try printable(record.refresh_token.slice(), .optional);
        },
    }
}

fn printable(value: []const u8, need: enum { required, optional }) Error!void {
    if (value.len == 0 and need == .required) return error.InvalidRecord;
    for (value) |byte| if (byte < 0x21 or byte > 0x7e) return error.InvalidRecord;
}

fn scopeText(value: []const u8) Error!void {
    for (value) |byte| if (byte < 0x20 or byte > 0x7e) return error.InvalidRecord;
}

fn requiredScopeText(value: []const u8) Error!void {
    try scopeText(value);
    for (value) |byte| if (byte == '"' or byte == '\\') return error.InvalidRecord;
}

pub fn mergeScopes(groups: []const []const u8) Error!Bounded(max_scope_bytes) {
    var merged: Bounded(max_scope_bytes) = .{};
    var scopes: std.Io.Writer = .fixed(&merged.bytes);
    for (groups) |group| {
        var tokens = std.mem.tokenizeScalar(u8, group, ' ');
        while (tokens.next()) |token| {
            if (grant.contains(scopes.buffered(), token)) continue;
            if (scopes.end != 0) scopes.writeByte(' ') catch return error.InvalidRecord;
            scopes.writeAll(token) catch return error.InvalidRecord;
        }
    }
    try scopeText(scopes.buffered());
    merged.len = scopes.end;
    return merged;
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
    try std.testing.expect(std.mem.endsWith(u8, bytes, "refreshed=no\n"));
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
        .scope_requested => .{ .scope_requested = "write" },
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
        record.refreshed = state != .signed_out;
        if (state == .signed_out) {
            record.access_token.len = 0;
            record.refresh_token.len = 0;
            record.expires_at = 0;
        } else try record.required_scope.set("list");
        const before = record;
        const event = testEvent(tag);
        const want: Error!State = switch (tag) {
            .scope_requested => if (state == .signed_out) error.SignedOut else state,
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
            try std.testing.expectEqual(@as(u64, if (tag == .scope_requested) 1 else 2), record.generation);
            try std.testing.expectEqualStrings("https://ruicode.com/oauth/client.json", record.client_id.slice());
            try std.testing.expectEqualStrings(switch (tag) {
                .scope_requested => "list write",
                .signed_in, .signed_out => "",
                .refresh_claimed, .refresh_rolled_back, .refreshed => "list",
            }, record.required_scope.slice());
            try std.testing.expectEqual(switch (tag) {
                .refreshed => true,
                .signed_in, .signed_out => false,
                .scope_requested, .refresh_claimed, .refresh_rolled_back => before.refreshed,
            }, record.refreshed);
            switch (tag) {
                .signed_out => try std.testing.expect(record.access_token.len == 0 and record.refresh_token.len == 0),
                .refreshed, .signed_in => try std.testing.expectEqualStrings("access.two", record.access_token.slice()),
                .scope_requested, .refresh_claimed, .refresh_rolled_back => try std.testing.expectEqualStrings(before.access_token.slice(), record.access_token.slice()),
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
    try fresh.required_scope.set("old");
    try replacing(&current, &fresh);
    try std.testing.expectEqual(@as(u64, 8), fresh.generation);
    try std.testing.expect(!fresh.refreshed);
    try std.testing.expectEqual(0, fresh.required_scope.len);
    try std.testing.expectEqual(State.ready, fresh.state);
    current.generation = std.math.maxInt(u64);
    try std.testing.expectError(error.GenerationExhausted, replacing(&current, &fresh));
    fresh.access_token.len = 0;
    try std.testing.expectError(error.InvalidRecord, replacing(null, &fresh));
}
