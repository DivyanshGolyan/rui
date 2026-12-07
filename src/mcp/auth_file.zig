//! One MCP server's sign-in record on disk: a 0600 file in a private directory
//! beside the Host, named by the SHA-256 of the configured server URL, so one
//! server has one sign-in per Host. Every change is read, applied by
//! `auth_record` and written back under the private file's exclusive lock.
const std = @import("std");
const credentials = @import("../codex_credentials.zig");
const auth_record = @import("auth_record.zig");
const Record = auth_record.Record;

pub const Publication = credentials.PrivatePublication;

/// Room for one read and one write; large, so callers keep it off the stack.
pub const Scratch = struct {
    record: Record,
    file: [auth_record.max_file_bytes]u8,
    encoded: [auth_record.max_file_bytes]u8,
};

const prefix = "mcp-";
pub const name_bytes = prefix.len + 2 * std.crypto.hash.sha2.Sha256.digest_length;

/// The record's path for the server configured at `url`, in `directory`.
pub fn path(directory: []const u8, url: []const u8, buffer: []u8) error{NoSpaceLeft}![]const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(url, &digest, .{});
    return std.fmt.bufPrint(buffer, "{s}/" ++ prefix ++ "{x}", .{ directory, &digest });
}

/// The record at `file_path`, or null when this server was never signed in to.
pub fn read(file_path: []const u8, scratch: *Scratch) !?*const Record {
    const bytes = try credentials.readPrivate(file_path, &scratch.file) orelse return null;
    defer std.crypto.secureZero(u8, bytes);
    try auth_record.parse(bytes, &scratch.record);
    return &scratch.record;
}

/// Applies `event` to the stored record if it is still `expected_generation`.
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
    return credentials.editPrivate(file_path, &scratch.file, Change{ .scratch = scratch, .expected_generation = expected_generation, .event = event, .now_seconds = now_seconds }, Change.edit, null);
}

/// Stores `fresh`, a whole new sign-in, in place of whatever record is there.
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
    return credentials.editPrivate(file_path, &scratch.file, SignIn{ .scratch = scratch, .fresh = fresh }, SignIn.edit, null);
}

const io = std.Io.Threaded.global_single_threaded.io();

fn testRecord(access_token: []const u8) !Record {
    var record: Record = .{ .generation = 0 };
    try record.resource.set("https://mcp.example.test/mcp");
    try record.issuer.set("https://auth.example.test");
    try record.client_id.set("rui-test");
    try record.token_endpoint.set("https://auth.example.test/token");
    try record.access_token.set(access_token);
    try record.refresh_token.set("refresh-one");
    return record;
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
