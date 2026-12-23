const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const auth_file = @import("mcp/auth_file.zig");
const auth_record = @import("mcp/auth_record.zig");
const auth_machine = @import("mcp/auth_machine.zig");

pub const max_path_bytes = std.Io.Dir.max_path_bytes;

pub const Bearer = union(enum) {
    none,
    token: struct { bytes: []const u8, generation: u64 },
    hold,
    refused: auth_machine.Reason,
};

pub const Refusal = auth_machine.Refusal;

/// The scopes refused requests of one sign-in asked for. Every connection to
/// the same server URL shares it, and the next sign-in asks for them.
pub const Requested = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    scope: auth_machine.Scope = .{},
    since: ?u64 = null,

    fn loaded(self: *Requested, generation: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.since == null) self.since = generation;
    }

    fn add(self: *Requested, generation: u64, scope: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (generation < self.since orelse return) return;
        self.scope = auth_machine.mergeScopes(&.{ self.scope.slice(), scope }) catch auth_machine.mergeScopes(&.{scope}) catch return;
    }

    pub fn clear(self: *Requested) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.scope.len = 0;
        self.since = null;
    }

    pub fn read(self: *Requested) auth_machine.Scope {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.scope;
    }
};

pub const SignIn = struct {
    path: Bounded(max_path_bytes) = .{},
    slot: auth_machine.Slot = .{},
    token: Bounded(auth_record.max_token_bytes) = .{},
    refresh: ?u64 = null,
    requested: ?*Requested = null,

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

    pub fn load(self: *SignIn, scratch: *auth_file.Scratch, now_seconds: i64) !Bearer {
        defer scratch.record.wipe();
        self.clearToken();
        const record = try auth_file.read(self.path.slice(), scratch);
        if (record) |found| {
            if (found.state != .signed_out) try self.token.set(found.access_token.slice());
        }
        self.apply(.{ .loaded = if (record) |found| auth_machine.Loaded.of(found) else null }, now_seconds);
        if (self.requested) |requested| if (self.token.len != 0) requested.loaded(self.slot.generation);
        return self.bearer(now_seconds);
    }

    fn bearer(self: *const SignIn, now_seconds: i64) Bearer {
        return switch (auth_machine.bearer(&self.slot, now_seconds)) {
            .none => .none,
            .token => |generation| .{ .token = .{ .bytes = self.token.slice(), .generation = generation } },
            .hold => .hold,
            .refused => |reason| .{ .refused = reason },
        };
    }

    pub fn refused(self: *SignIn, scratch: *auth_file.Scratch, generation: u64, refusal: Refusal, now_seconds: i64) !void {
        _ = try self.load(scratch, now_seconds);
        self.apply(switch (refusal) {
            .unauthorized => .{ .unauthorized = generation },
            .insufficient_scope => .{ .insufficient_scope = generation },
        }, now_seconds);
        if (refusal != .insufficient_scope or self.token.len == 0) return;
        const scope = refusal.insufficient_scope orelse return;
        if (scope.len > auth_record.max_scope_bytes or std.mem.indexOfAny(u8, scope, "\"\\") != null) return;
        if (self.requested) |requested| requested.add(generation, scope);
    }

    pub fn refreshEnded(self: *SignIn, scratch: *auth_file.Scratch, ended: auth_machine.Ended, now_seconds: i64) !void {
        self.apply(.{ .refresh_ended = ended }, now_seconds);
        switch (ended) {
            .refreshed, .unsent, .unknown => _ = try self.load(scratch, now_seconds),
            .refused => {},
        }
    }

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
    return auth_record.testing(access_token, "refresh-one", expires_at, "https://auth.example.test/token");
}

fn initTestSignIn(sign_in: *SignIn, tmp: *std.testing.TmpDir) !void {
    var private = try tmp.dir.createDirPathOpen(io, "mcp", .{ .permissions = .fromMode(0o700) });
    private.close(io);
    var root: [max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var directory_buffer: [max_path_bytes]u8 = undefined;
    const directory = try std.fmt.bufPrint(&directory_buffer, "{s}/mcp", .{root[0..root_len]});

    try sign_in.init(directory, "https://mcp.example.test/mcp");
}

test "MCP scope requests leave the private sign-in unchanged" {
    const scratch = try std.testing.allocator.create(auth_file.Scratch);
    defer std.testing.allocator.destroy(scratch);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sign_in: SignIn = undefined;
    try initTestSignIn(&sign_in, &tmp);
    defer sign_in.deinit();
    const path = sign_in.path.slice();
    var fresh = try testRecord("access.one", 0);
    _ = try auth_file.signIn(path, scratch, &fresh);
    const generation = (try sign_in.load(scratch, 0)).token.generation;
    try sign_in.refused(scratch, generation, .{ .insufficient_scope = "write" }, 0);
    const bytes = (try @import("private_file.zig").read(io, path, &scratch.file)).?;
    try std.testing.expectEqualStrings(try auth_record.encode(&fresh, &scratch.encoded), bytes);
}

test "MCP scope requests from before refresh survive claim, completion and rollback" {
    const scratch = try std.testing.allocator.create(auth_file.Scratch);
    defer std.testing.allocator.destroy(scratch);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fresh = try testRecord("access.one", 0);
    for ([_]auth_record.Event{ .refresh_rolled_back, .{ .refreshed = .{ .access_token = "access.two", .refresh_token = null, .expires_in = null, .scope = null } } }) |event| {
        var sign_in: SignIn = undefined;
        try initTestSignIn(&sign_in, &tmp);
        defer sign_in.deinit();
        var requested: Requested = .{ .io = io };
        sign_in.requested = &requested;
        const path = sign_in.path.slice();
        _ = try auth_file.signIn(path, scratch, &fresh);
        const generation = (try sign_in.load(scratch, 0)).token.generation;
        try sign_in.refused(scratch, generation, .unauthorized, 0);
        _ = try auth_file.change(path, scratch, sign_in.takeRefresh().?, .refresh_claimed, 0);
        try sign_in.refused(scratch, generation, .{ .insufficient_scope = "write" }, 0);
        _ = try auth_file.change(path, scratch, generation + 1, event, 0);
        const loaded = auth_machine.Loaded.of((try auth_file.read(path, scratch)).?);
        try sign_in.refreshEnded(scratch, @import("mcp/refresh_outcome.zig").ended(event, loaded), 0);
        try sign_in.refused(scratch, generation, .{ .insufficient_scope = "read write" }, 0);
        try std.testing.expectEqualStrings("write read", requested.read().slice());

        _ = try auth_file.signIn(path, scratch, &fresh);
        requested.clear();
        try sign_in.refused(scratch, generation + 1, .{ .insufficient_scope = "late" }, 0);
        try std.testing.expectEqual(0, requested.read().len);
        const replacement = (try sign_in.load(scratch, 0)).token.generation;
        try sign_in.refused(scratch, replacement, .{ .insufficient_scope = "admin" }, 0);
        try std.testing.expectEqualStrings("admin", requested.read().slice());
    }
}

test "MCP requested scopes that no longer fit give way to the newest request" {
    var requested: Requested = .{ .io = io, .since = 1 };
    const first: [auth_record.max_scope_bytes - 2]u8 = @splat('a');
    requested.add(1, &first);
    requested.add(1, "b");
    try std.testing.expectEqual(auth_record.max_scope_bytes, requested.read().len);
    requested.add(1, "b");
    try std.testing.expectEqual(auth_record.max_scope_bytes, requested.read().len);
    requested.add(1, "c");
    try std.testing.expectEqualStrings("c", requested.read().slice());
}

test "a server's sign-in follows its record file: token, refusal, refresh and sign-out" {
    const gpa = std.testing.allocator;
    const scratch = try gpa.create(auth_file.Scratch);
    defer gpa.destroy(scratch);
    const sign_in = try gpa.create(SignIn);
    defer gpa.destroy(sign_in);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try initTestSignIn(sign_in, &tmp);
    defer sign_in.deinit();
    try std.testing.expectEqual(Bearer.none, try sign_in.load(scratch, 0));

    var fresh = try testRecord("access.one", 1_000);
    _ = try auth_file.signIn(sign_in.path.slice(), scratch, &fresh);
    const first = (try sign_in.load(scratch, 0)).token;
    try std.testing.expectEqualStrings("access.one", first.bytes);
    try std.testing.expectEqual(@as(u64, 1), first.generation);

    try sign_in.refused(scratch, first.generation, .unauthorized, 0);
    try std.testing.expectEqual(Bearer.hold, sign_in.bearer(0));
    const generation = sign_in.takeRefresh().?;
    try std.testing.expectEqual(@as(?u64, null), sign_in.takeRefresh());
    _ = try auth_file.change(sign_in.path.slice(), scratch, generation, .refresh_claimed, 0);
    _ = try auth_file.change(sign_in.path.slice(), scratch, generation + 1, .{ .refreshed = .{ .access_token = "access.two", .refresh_token = null, .expires_in = 600, .scope = null } }, 0);
    const record = (try auth_file.read(sign_in.path.slice(), scratch)).?;
    try sign_in.refreshEnded(scratch, .{ .refreshed = auth_machine.Loaded.of(record) }, 0);
    const second = sign_in.bearer(0).token;
    try std.testing.expectEqualStrings("access.two", second.bytes);
    try std.testing.expectEqual(@as(u64, 3), second.generation);

    try sign_in.refused(scratch, second.generation, .unauthorized, 0);
    try std.testing.expectEqual(Bearer{ .refused = .refused }, sign_in.bearer(0));
    try std.testing.expectEqual(@as(?u64, null), sign_in.takeRefresh());

    var again = try testRecord("access.three", 1_000);
    _ = try auth_file.signIn(sign_in.path.slice(), scratch, &again);
    _ = try sign_in.load(scratch, 950);
    try std.testing.expectEqual(@as(?u64, 4), sign_in.takeRefresh());

    _ = try auth_file.change(sign_in.path.slice(), scratch, 4, .signed_out, 0);
    try sign_in.refreshEnded(scratch, .unknown, 0);
    try std.testing.expectEqual(Bearer.none, sign_in.bearer(0));
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&sign_in.token), 0));
}

test "a removed record file leaves the sign-in with no token and wiped token bytes" {
    const gpa = std.testing.allocator;
    const scratch = try gpa.create(auth_file.Scratch);
    defer gpa.destroy(scratch);
    const sign_in = try gpa.create(SignIn);
    defer gpa.destroy(sign_in);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try initTestSignIn(sign_in, &tmp);
    defer sign_in.deinit();
    var fresh = try testRecord("access.one", 1_000);
    _ = try auth_file.signIn(sign_in.path.slice(), scratch, &fresh);
    try std.testing.expectEqualStrings("access.one", (try sign_in.load(scratch, 0)).token.bytes);

    try std.Io.Dir.deleteFileAbsolute(io, sign_in.path.slice());
    try std.testing.expectEqual(Bearer.none, try sign_in.load(scratch, 0));
    try std.testing.expectEqual(@as(usize, 0), sign_in.token.len);
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&sign_in.token), 0));
}
