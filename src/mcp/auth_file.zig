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

fn scopePath(file_path: []const u8, buffer: []u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{s}.scope", .{file_path});
}

pub fn saveScope(file_path: []const u8, scratch: *Scratch, generation: u64, scope: []const u8) !void {
    if (scope.len == 0 or scope.len > auth_record.max_scope_bytes) return error.InvalidScope;
    for (scope) |byte| if (byte < 0x20 or byte > 0x7e or byte == '"' or byte == '\\') return error.InvalidScope;
    var lock = try private_file.Locked.open(io, file_path, .shared, null);
    defer lock.close();
    defer scratch.record.wipe();
    const current = try read(file_path, scratch) orelse return;
    if (current.generation != generation or current.signedOut()) return;
    var name: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try private_file.publish(io, try scopePath(file_path, &name), try std.fmt.bufPrint(&scratch.encoded, "{d}\n{s}", .{ generation, scope }));
}

pub fn requiredScope(file_path: []const u8, generation: u64, buffer: []u8) !?[]const u8 {
    var name: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const bytes = try private_file.read(io, try scopePath(file_path, &name), buffer) orelse return null;
    const end = std.mem.indexOfScalar(u8, bytes, '\n') orelse return error.InvalidScope;
    if (try std.fmt.parseInt(u64, bytes[0..end], 10) != generation) return null;
    return bytes[end + 1 ..];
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

    _ = try change(file_path, scratch, 1, .refresh_claimed, 0);
    try std.testing.expectError(error.Superseded, change(file_path, scratch, 1, .{ .refreshed = .{ .access_token = "access.two", .refresh_token = null, .expires_in = null, .scope = null } }, 0));
    try std.testing.expectError(error.RefreshRequiresSignIn, change(file_path, scratch, 2, .refresh_claimed, 0));
    _ = try change(file_path, scratch, 2, .{ .refreshed = .{ .access_token = "access.two", .refresh_token = null, .expires_in = 60, .scope = null } }, 100);
    {
        const stored = (try read(file_path, scratch)).?;
        try std.testing.expectEqual(@as(u64, 3), stored.generation);
        try std.testing.expectEqual(auth_record.State.ready, stored.state);
        try std.testing.expectEqualStrings("access.two", stored.access_token.slice());
        try std.testing.expectEqualStrings("refresh-one", stored.refresh_token.slice());
        try std.testing.expectEqual(@as(i64, 160), stored.expires_at);
    }

    var again = try testRecord("access.three");
    _ = try signIn(file_path, scratch, &again);
    try std.testing.expectEqual(@as(u64, 4), (try read(file_path, scratch)).?.generation);
    _ = try change(file_path, scratch, 4, .signed_out, 0);
    try std.testing.expectEqual(@as(usize, 0), (try read(file_path, scratch)).?.access_token.len);

    var private = try tmp.dir.openDir(io, "private", .{});
    defer private.close(io);
    const file_stat = try private.statFile(io, std.fs.path.basename(file_path), .{});
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(file_stat.permissions.toMode() & 0o777)));
}
