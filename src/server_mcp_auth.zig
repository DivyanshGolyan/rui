//! The Host's sign-in for one HTTP MCP server configured without a token: the
//! decision table's slot, the record file it reads, and the access token a
//! request carries. Lives on the Host loop; the refresh itself runs on the auth
//! worker (`mcp/auth_refresh.zig`), and the browser sign-in in a command.
const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const auth_file = @import("mcp/auth_file.zig");
const auth_record = @import("mcp/auth_record.zig");
const auth_machine = @import("mcp/auth_machine.zig");

pub const max_path_bytes = std.Io.Dir.max_path_bytes;

pub const Bearer = union(enum) {
    /// No sign-in: send without Authorization.
    none,
    token: struct { bytes: []const u8, generation: u64 },
    /// A refresh is out or due: do not send now; the caller says "try again".
    hold,
    refused: auth_machine.Reason,
};

/// How the server answered a request that carried `generation`'s token.
pub const Refusal = enum { unauthorized, insufficient_scope };

pub const SignIn = struct {
    path: Bounded(max_path_bytes) = .{},
    slot: auth_machine.Slot = .{},
    /// The access token of `slot.generation`, read with it.
    token: Bounded(auth_record.max_token_bytes) = .{},
    /// The generation to refresh once the auth worker is free; null when none is due.
    refresh: ?u64 = null,

    /// A sign-in for the server configured at `url`, kept in `directory`.
    pub fn init(self: *SignIn, directory: []const u8, url: []const u8) error{NoSpaceLeft}!void {
        self.* = .{};
        var buffer: [max_path_bytes]u8 = undefined;
        self.path.set(try auth_file.path(directory, url, &buffer)) catch return error.NoSpaceLeft;
    }

    pub fn deinit(self: *SignIn) void {
        self.clearToken();
    }

    fn clearToken(self: *SignIn) void {
        std.crypto.secureZero(u8, std.mem.asBytes(&self.token));
        self.token.len = 0;
    }

    /// Reads the record file again, so a sign-in, sign-out or another Host's
    /// refresh takes effect. A file that cannot be read counts as no sign-in.
    pub fn load(self: *SignIn, scratch: *auth_file.Scratch, now_seconds: i64) void {
        const record = auth_file.read(self.path.slice(), scratch) catch null;
        defer scratch.record.wipe();
        // A token from before a sign-out or a removed file must not stay in memory.
        self.clearToken();
        if (record) |found| {
            if (found.state != .signed_out) self.token.set(found.access_token.slice()) catch self.clearToken();
        }
        self.apply(.{ .loaded = if (record) |found| auth_machine.Loaded.of(found) else null }, now_seconds);
    }

    pub fn bearer(self: *const SignIn, now_seconds: i64) Bearer {
        return switch (auth_machine.bearer(&self.slot, now_seconds)) {
            .none => .none,
            .token => |generation| .{ .token = .{ .bytes = self.token.slice(), .generation = generation } },
            .hold => .hold,
            .refused => |reason| .{ .refused = reason },
        };
    }

    /// The server refused `generation`'s token. The file is read first: a newer
    /// sign-in there makes the refusal stale.
    pub fn refused(self: *SignIn, scratch: *auth_file.Scratch, generation: u64, refusal: Refusal, now_seconds: i64) void {
        self.load(scratch, now_seconds);
        self.apply(switch (refusal) {
            .unauthorized => .{ .unauthorized = generation },
            .insufficient_scope => .{ .insufficient_scope = generation },
        }, now_seconds);
    }

    /// This Host's refresh ended; the token it stored is read from the file.
    pub fn refreshEnded(self: *SignIn, scratch: *auth_file.Scratch, ended: auth_machine.Ended, now_seconds: i64) void {
        self.apply(.{ .refresh_ended = ended }, now_seconds);
        switch (ended) {
            .refreshed, .unsent, .unknown => self.load(scratch, now_seconds),
            .refused => {},
        }
    }

    /// The refresh to hand the auth worker, once.
    pub fn takeRefresh(self: *SignIn) ?u64 {
        defer self.refresh = null;
        return self.refresh;
    }

    fn apply(self: *SignIn, event: auth_machine.Event, now_seconds: i64) void {
        switch (auth_machine.step(&self.slot, event, now_seconds)) {
            .none => {},
            .refresh => self.refresh = self.slot.generation,
        }
    }
};

const io = std.Io.Threaded.global_single_threaded.io();

fn testRecord(access_token: []const u8, expires_at: i64) !auth_record.Record {
    var record: auth_record.Record = .{ .generation = 0, .expires_at = expires_at };
    try record.resource.set("https://mcp.example.test/mcp");
    try record.issuer.set("https://auth.example.test");
    try record.client_id.set("rui-test");
    try record.token_endpoint.set("https://auth.example.test/token");
    try record.access_token.set(access_token);
    try record.refresh_token.set("refresh-one");
    return record;
}

test "a server's sign-in follows its record file: token, refusal, refresh and sign-out" {
    const gpa = std.testing.allocator;
    const scratch = try gpa.create(auth_file.Scratch);
    defer gpa.destroy(scratch);
    const sign_in = try gpa.create(SignIn);
    defer gpa.destroy(sign_in);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(io, "mcp", .{ .permissions = .fromMode(0o700) });
    private.close(io);
    var root: [max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var directory_buffer: [max_path_bytes]u8 = undefined;
    const directory = try std.fmt.bufPrint(&directory_buffer, "{s}/mcp", .{root[0..root_len]});

    try sign_in.init(directory, "https://mcp.example.test/mcp");
    defer sign_in.deinit();
    sign_in.load(scratch, 0);
    try std.testing.expectEqual(Bearer.none, sign_in.bearer(0));

    // The CLI signs in; the next read sends its token.
    var fresh = try testRecord("access.one", 1_000);
    _ = try auth_file.signIn(sign_in.path.slice(), scratch, &fresh);
    sign_in.load(scratch, 0);
    const first = sign_in.bearer(0).token;
    try std.testing.expectEqualStrings("access.one", first.bytes);
    try std.testing.expectEqual(@as(u64, 1), first.generation);

    // A 401 asks for one refresh; the worker's answer brings the new token.
    sign_in.refused(scratch, first.generation, .unauthorized, 0);
    try std.testing.expectEqual(Bearer.hold, sign_in.bearer(0));
    const generation = sign_in.takeRefresh().?;
    try std.testing.expectEqual(@as(?u64, null), sign_in.takeRefresh());
    _ = try auth_file.change(sign_in.path.slice(), scratch, generation, .refresh_claimed, 0);
    _ = try auth_file.change(sign_in.path.slice(), scratch, generation + 1, .{ .refreshed = .{ .access_token = "access.two", .refresh_token = null, .expires_in = 600, .scope = null } }, 0);
    const record = (try auth_file.read(sign_in.path.slice(), scratch)).?;
    sign_in.refreshEnded(scratch, .{ .refreshed = auth_machine.Loaded.of(record) }, 0);
    const second = sign_in.bearer(0).token;
    try std.testing.expectEqualStrings("access.two", second.bytes);
    try std.testing.expectEqual(@as(u64, 3), second.generation);

    // Refused again after a refresh: only a sign-in helps.
    sign_in.refused(scratch, second.generation, .unauthorized, 0);
    try std.testing.expectEqual(Bearer{ .refused = .refused }, sign_in.bearer(0));
    try std.testing.expectEqual(@as(?u64, null), sign_in.takeRefresh());

    // A token near expiry is refreshed at the next read.
    var again = try testRecord("access.three", 1_000);
    _ = try auth_file.signIn(sign_in.path.slice(), scratch, &again);
    sign_in.load(scratch, 950);
    try std.testing.expectEqual(@as(?u64, 4), sign_in.takeRefresh());

    // Signing out sends no token.
    _ = try auth_file.change(sign_in.path.slice(), scratch, 4, .signed_out, 0);
    sign_in.refreshEnded(scratch, .unknown, 0);
    try std.testing.expectEqual(Bearer.none, sign_in.bearer(0));
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&sign_in.token), 0));
}
