const std = @import("std");
const private_file = @import("../private_file.zig");
const auth_record = @import("auth_record.zig");
const Record = auth_record.Record;

pub const Publication = private_file.Publication;

pub const Scratch = struct {
    record: Record,
    file: [auth_record.max_file_bytes]u8,
    encoded: [auth_record.max_file_bytes]u8,
};

const prefix = "mcp-";
pub const name_bytes = prefix.len + 2 * std.crypto.hash.sha2.Sha256.digest_length;

pub fn path(directory: []const u8, url: []const u8, buffer: []u8) error{NoSpaceLeft}![]const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(url, &digest, .{});
    return std.fmt.bufPrint(buffer, "{s}/" ++ prefix ++ "{x}", .{ directory, &digest });
}

pub fn read(file_path: []const u8, scratch: *Scratch) !?*const Record {
    const bytes = try private_file.read(io, file_path, &scratch.file) orelse return null;
    defer std.crypto.secureZero(u8, bytes);
    try auth_record.parse(bytes, &scratch.record);
    return &scratch.record;
}

pub fn change(file_path: []const u8, scratch: *Scratch, expected_generation: u64, event: auth_record.Event, now_seconds: i64) !Publication {
    const Change = struct {
        scratch: *Scratch,
        expected_generation: u64,
        event: auth_record.Event,
        now_seconds: i64,

        fn edit(self: @This(), current: ?[]const u8) !?[]const u8 {
            try auth_record.parse(current orelse return error.NotSignedIn, &self.scratch.record);
            defer self.scratch.record.wipe();
            try auth_record.apply(&self.scratch.record, self.expected_generation, self.event, self.now_seconds);
            return try auth_record.encode(&self.scratch.record, &self.scratch.encoded);
        }
    };
    defer std.crypto.secureZero(u8, &scratch.encoded);
    return private_file.edit(io, file_path, &scratch.file, Change{ .scratch = scratch, .expected_generation = expected_generation, .event = event, .now_seconds = now_seconds }, Change.edit, null);
}

pub fn signIn(file_path: []const u8, scratch: *Scratch, fresh: *Record) !Publication {
    const SignIn = struct {
        scratch: *Scratch,
        fresh: *Record,

        fn edit(self: @This(), current: ?[]const u8) !?[]const u8 {
            var previous: ?*const Record = null;
            if (current) |bytes| {
                try auth_record.parse(bytes, &self.scratch.record);
                previous = &self.scratch.record;
            }
            defer self.scratch.record.wipe();
            try auth_record.replacing(previous, self.fresh);
            return try auth_record.encode(self.fresh, &self.scratch.encoded);
        }
    };
    defer std.crypto.secureZero(u8, &scratch.encoded);
    return private_file.edit(io, file_path, &scratch.file, SignIn{ .scratch = scratch, .fresh = fresh }, SignIn.edit, null);
}

const io = std.Io.Threaded.global_single_threaded.io();

pub fn writeMalformedForTesting(file_path: []const u8) !void {
    if (!@import("builtin").is_test) @compileError("test-only MCP record fixture");
    try private_file.publish(io, file_path, "version=1\n");
}

fn testRecord(access_token: []const u8) !Record {
    return auth_record.testing(access_token, "refresh-one", 0, "https://auth.example.test/token");
}

fn testDirectory(tmp: *std.testing.TmpDir, buffer: []u8) ![]const u8 {
    var private = try tmp.dir.createDirPathOpen(io, "private", .{ .permissions = .fromMode(0o700) });
    private.close(io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &root);
    return std.fmt.bufPrint(buffer, "{s}/private", .{root[0..len]});
}

test "a server's sign-in is stored privately under its URL's digest and changes only by its generation" {
    const scratch = try std.testing.allocator.create(Scratch);
    defer std.testing.allocator.destroy(scratch);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory = try testDirectory(&tmp, &directory_buffer);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const file_path = try path(directory, "https://mcp.example.test/mcp", &path_buffer);
    var other_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try std.testing.expect(!std.mem.eql(u8, file_path, try path(directory, "https://mcp.example.test/mcp/", &other_buffer)));
    try std.testing.expectEqual(name_bytes, std.fs.path.basename(file_path).len);

    try std.testing.expectEqual(@as(?*const Record, null), try read(file_path, scratch));
    try std.testing.expectError(error.NotSignedIn, change(file_path, scratch, 0, .refresh_claimed, 0));

    var fresh = try testRecord("access.one");
    _ = try signIn(file_path, scratch, &fresh);
    {
        const stored = (try read(file_path, scratch)).?;
        try std.testing.expectEqual(@as(u64, 1), stored.generation);
        try std.testing.expectEqualStrings("access.one", stored.access_token.slice());
    }

    _ = try change(file_path, scratch, 1, .{ .scope_requested = "write" }, 0);
    _ = try change(file_path, scratch, 1, .refresh_claimed, 0);
    try std.testing.expectError(error.Superseded, change(file_path, scratch, 1, .{ .refreshed = .{ .access_token = "access.two", .refresh_token = null, .expires_in = null, .scope = null } }, 0));
    try std.testing.expectError(error.RefreshRequiresSignIn, change(file_path, scratch, 2, .refresh_claimed, 0));
    _ = try change(file_path, scratch, 2, .{ .refreshed = .{ .access_token = "access.two", .refresh_token = null, .expires_in = 60, .scope = "read" } }, 100);
    {
        const stored = (try read(file_path, scratch)).?;
        try std.testing.expectEqual(@as(u64, 3), stored.generation);
        try std.testing.expectEqual(auth_record.State.ready, stored.state);
        try std.testing.expectEqualStrings("access.two", stored.access_token.slice());
        try std.testing.expectEqualStrings("refresh-one", stored.refresh_token.slice());
        try std.testing.expectEqual(@as(i64, 160), stored.expires_at);
        try std.testing.expectEqualStrings("read", stored.scope.slice());
        try std.testing.expectEqualStrings("write", stored.required_scope.slice());
    }

    _ = try change(file_path, scratch, 3, .refresh_claimed, 0);
    _ = try change(file_path, scratch, 4, .refresh_rolled_back, 0);
    try std.testing.expectEqualStrings("write", (try read(file_path, scratch)).?.required_scope.slice());
    var again = try testRecord("access.three");
    _ = try signIn(file_path, scratch, &again);
    try std.testing.expectError(error.Superseded, change(file_path, scratch, 5, .{ .scope_requested = "stale" }, 0));
    try std.testing.expectEqual(0, (try read(file_path, scratch)).?.required_scope.len);
    _ = try change(file_path, scratch, 6, .{ .scope_requested = "write" }, 0);
    _ = try change(file_path, scratch, 6, .signed_out, 0);
    try std.testing.expectEqual(0, (try read(file_path, scratch)).?.required_scope.len);
    try std.testing.expectEqual(@as(usize, 0), (try read(file_path, scratch)).?.access_token.len);

    var private = try tmp.dir.openDir(io, "private", .{});
    defer private.close(io);
    const file_stat = try private.statFile(io, std.fs.path.basename(file_path), .{});
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(file_stat.permissions.toMode() & 0o777)));
}

test "MCP requested scopes merge overlapping refusals from the same generation in either order" {
    const scratch = try std.testing.allocator.create(Scratch);
    defer std.testing.allocator.destroy(scratch);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var name: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const file_path = try path(try testDirectory(&tmp, &directory), "https://mcp.example.test/mcp", &name);
    var fresh = try testRecord("access.one");
    const scopes = [_][]const u8{ "read write", "write list" };
    for ([_][]const u8{ "read write list", "write list read" }, 0..) |expected, i| {
        _ = try signIn(file_path, scratch, &fresh);
        _ = try change(file_path, scratch, fresh.generation, .{ .scope_requested = scopes[i] }, 0);
        _ = try change(file_path, scratch, fresh.generation, .{ .scope_requested = scopes[1 - i] }, 0);
        const full: [auth_record.max_scope_bytes]u8 = @splat('x');
        try std.testing.expectError(error.InvalidRecord, change(file_path, scratch, fresh.generation, .{ .scope_requested = &full }, 0));
        try std.testing.expectEqualStrings(expected, (try read(file_path, scratch)).?.required_scope.slice());
    }
}
