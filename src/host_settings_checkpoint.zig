const std = @import("std");
const hs = @import("host_settings.zig");
const platform = @import("platform.zig");
const protocol = @import("protocol.zig");
const handoff = @import("host_settings_handoff.zig");
const secret_value = @import("secret_value.zig");
const store_id = @import("store_id.zig");
const private_file = @import("private_file.zig");
const publication = @import("codex_credentials.zig");

const Checksum = std.crypto.hash.sha2.Sha256;
const magic = "rui-host-checkpoint-v1\n";
const filename = "host.applied";
const max_socket_bytes = @max(platform.max_socket_path_bytes, platform.max_launch_socket_path_bytes);
const prefix_bytes = magic.len + 1 + @sizeOf(protocol.InstanceId) + @sizeOf(handoff.Digest);
const length_bytes = @sizeOf(u32);
const field_count = 4;
pub const max_bytes = prefix_bytes + field_count * length_bytes +
    protocol.max_store_bytes * 2 + max_socket_bytes + hs.max_document_bytes + Checksum.digest_length;

/// Captures the checkpoint revision before admitting the launch document.
/// A crossed start on another placement can publish first, in which case the
/// delayed candidate cannot replace its checkpoint.
pub const Pending = struct {
    path: []u8,
    previous: ?[Checksum.digest_length]u8,
    document: ?[]u8 = null,

    pub fn begin(io: std.Io, gpa: std.mem.Allocator, directory: []const u8) !Pending {
        const path = try std.fs.path.join(gpa, &.{ directory, filename });
        errdefer gpa.free(path);
        const buffer = try gpa.alloc(u8, max_bytes + 1);
        defer secret_value.wipeAndFree(gpa, buffer, .of(u8), @returnAddress());
        return .{ .path = path, .previous = revision(try private_file.read(io, path, buffer)) };
    }

    pub fn deinit(self: *Pending, gpa: std.mem.Allocator) void {
        if (self.document) |bytes| secret_value.wipeAndFree(gpa, bytes, .of(u8), @returnAddress());
        gpa.free(self.path);
        self.* = undefined;
    }

    pub fn publish(self: *const Pending, gpa: std.mem.Allocator, snapshot: Snapshot, proof: anytype, comptime reobserve: anytype) !void {
        var record = try encode(gpa, snapshot);
        defer record.deinit(gpa);
        const buffer = try gpa.alloc(u8, max_bytes + 1);
        defer secret_value.wipeAndFree(gpa, buffer, .of(u8), @returnAddress());
        const Edit = struct {
            pending: *const Pending,
            proof: @TypeOf(proof),
            bytes: []const u8,

            fn apply(ctx: @This(), current: ?[]const u8) !?[]const u8 {
                if (!std.meta.eql(ctx.pending.previous, revision(current))) return null;
                if (!reobserve(ctx.proof)) return null;
                return ctx.bytes;
            }
        };
        const context: Edit = .{ .pending = self, .proof = proof, .bytes = record.bytes };
        switch (try publication.editPrivate(self.path, buffer, context, Edit.apply, null)) {
            .committed => {},
            .unconfirmed => |cause| return cause,
        }
    }
};

fn revision(bytes: ?[]const u8) ?[Checksum.digest_length]u8 {
    const record = bytes orelse return null;
    var hash: [Checksum.digest_length]u8 = undefined;
    Checksum.hash(record, &hash, .{});
    return hash;
}

pub const Snapshot = struct {
    host_directory: []const u8,
    kind: platform.Kind,
    store: []const u8,
    socket: []const u8,
    instance: protocol.InstanceId,
    applied: handoff.Digest,
    /// Null records a launch whose selected Host directory had no settings file.
    document: ?[]const u8,

    fn validate(self: Snapshot) error{InvalidCheckpoint}!void {
        if (!validPath(self.host_directory, protocol.max_store_bytes) or
            !validPath(self.socket, max_socket_bytes)) return error.InvalidCheckpoint;
        const valid_store = switch (self.kind) {
            .sqlite => validPath(self.store, protocol.max_store_bytes),
            .mysql => store_id.valid(self.store),
        };
        if (!valid_store) return error.InvalidCheckpoint;
        if (self.document) |document| {
            if (document.len == 0 or document.len > hs.max_document_bytes) return error.InvalidCheckpoint;
        }
    }
};

pub const Owned = struct {
    bytes: []u8,

    pub fn deinit(self: *Owned, gpa: std.mem.Allocator) void {
        secret_value.wipeAndFree(gpa, self.bytes, .of(u8), @returnAddress());
        self.* = undefined;
    }
};

pub fn encode(gpa: std.mem.Allocator, snapshot: Snapshot) !Owned {
    try snapshot.validate();
    const fields = [field_count][]const u8{
        snapshot.host_directory, snapshot.store, snapshot.socket, snapshot.document orelse "",
    };
    var size = prefix_bytes + field_count * length_bytes;
    for (fields) |field| size += field.len;
    const bytes = try gpa.alloc(u8, size + Checksum.digest_length);
    @memcpy(bytes[0..magic.len], magic);
    bytes[magic.len] = switch (snapshot.kind) {
        .sqlite => 0,
        .mysql => 1,
    };
    const identity = bytes[magic.len + 1 .. prefix_bytes];
    @memcpy(identity[0..@sizeOf(protocol.InstanceId)], &snapshot.instance);
    @memcpy(identity[@sizeOf(protocol.InstanceId)..], &snapshot.applied);
    var tail = bytes[prefix_bytes..size];
    for (fields) |field| {
        std.mem.writeInt(u32, tail[0..length_bytes], @intCast(field.len), .little);
        @memcpy(tail[length_bytes..][0..field.len], field);
        tail = tail[length_bytes + field.len ..];
    }
    Checksum.hash(bytes[0..size], bytes[size..][0..Checksum.digest_length], .{});
    return .{ .bytes = bytes };
}

/// Views the record in its private read buffer. The caller owns that buffer and
/// checks current settings admission and placement before it offers Restore.
pub fn inspect(bytes: []const u8, selected: []const u8) error{InvalidCheckpoint}!Snapshot {
    if (bytes.len < prefix_bytes + field_count * length_bytes + Checksum.digest_length or
        bytes.len > max_bytes or !std.mem.startsWith(u8, bytes, magic)) return error.InvalidCheckpoint;
    const payload = bytes[0 .. bytes.len - Checksum.digest_length];
    var checksum: [Checksum.digest_length]u8 = undefined;
    Checksum.hash(payload, &checksum, .{});
    if (!std.mem.eql(u8, &checksum, bytes[payload.len..])) return error.InvalidCheckpoint;
    const kind: platform.Kind = switch (bytes[magic.len]) {
        0 => .sqlite,
        1 => .mysql,
        else => return error.InvalidCheckpoint,
    };
    var tail = payload[prefix_bytes..];
    var fields: [field_count][]const u8 = undefined;
    for (&fields) |*field| {
        if (tail.len < length_bytes) return error.InvalidCheckpoint;
        const length = std.mem.readInt(u32, tail[0..length_bytes], .little);
        tail = tail[length_bytes..];
        if (length > tail.len) return error.InvalidCheckpoint;
        field.* = tail[0..length];
        tail = tail[length..];
    }
    if (tail.len != 0 or !std.mem.eql(u8, fields[0], selected)) return error.InvalidCheckpoint;
    const identity = bytes[magic.len + 1 .. prefix_bytes];
    const snapshot: Snapshot = .{
        .host_directory = fields[0],
        .kind = kind,
        .store = fields[1],
        .socket = fields[2],
        .instance = identity[0..@sizeOf(protocol.InstanceId)].*,
        .applied = identity[@sizeOf(protocol.InstanceId)..][0..@sizeOf(handoff.Digest)].*,
        .document = if (fields[3].len == 0) null else fields[3],
    };
    try snapshot.validate();
    return snapshot;
}

fn validPath(path: []const u8, max: usize) bool {
    return path.len <= max and std.fs.path.isAbsolute(path) and std.mem.indexOfScalar(u8, path, 0) == null;
}

test "applied Host checkpoint preserves sparse settings and exact Store placement" {
    const gpa = std.testing.allocator;
    const cases = [_]Snapshot{
        .{
            .host_directory = "/host-\xff",
            .kind = .sqlite,
            .store = "/history/moved-store",
            .socket = "/custom/interface/rui.sock",
            .instance = @splat(17),
            .applied = @splat(26),
            .document = "{ \"store\": { \"sqlite\": { \"dir\": \"/history/moved-store\" } } }\n",
        },
        .{
            .host_directory = "/database-host",
            .kind = .mysql,
            .store = "0123456789abcdef0123456789abcdef",
            .socket = "/private/mysql/rui.sock",
            .instance = @splat(29),
            .applied = @splat(31),
            .document = "{ \"store\": { \"mysql\": { \"url\": { \"env\": \"FIXTURE_DATABASE_URL\" } } } }\n",
        },
    };
    for (cases) |candidate| {
        var record = try encode(gpa, candidate);
        defer record.deinit(gpa);
        try std.testing.expectEqualDeep(candidate, try inspect(record.bytes, candidate.host_directory));
        try std.testing.expectError(error.InvalidCheckpoint, inspect(record.bytes, "/other-host"));
    }
}

test "applied Host checkpoint distinguishes absent settings and rejects incomplete records" {
    const gpa = std.testing.allocator;
    var candidate: Snapshot = .{
        .host_directory = "/selected-host",
        .kind = .sqlite,
        .store = "/existing-history",
        .socket = "/private/interface/rui.sock",
        .instance = @splat(1),
        .applied = @splat(2),
        .document = null,
    };
    var record = try encode(gpa, candidate);
    defer record.deinit(gpa);
    try std.testing.expectEqualDeep(candidate, try inspect(record.bytes, candidate.host_directory));
    for (0..record.bytes.len) |end| {
        try std.testing.expectError(error.InvalidCheckpoint, inspect(record.bytes[0..end], candidate.host_directory));
    }
    record.bytes[magic.len] = 2;
    const payload = record.bytes[0 .. record.bytes.len - Checksum.digest_length];
    Checksum.hash(payload, record.bytes[payload.len..][0..Checksum.digest_length], .{});
    try std.testing.expectError(error.InvalidCheckpoint, inspect(record.bytes, candidate.host_directory));
    candidate.document = "";
    try std.testing.expectError(error.InvalidCheckpoint, encode(gpa, candidate));
}

test "applied Host checkpoint enforces the saved settings byte bound" {
    const gpa = std.testing.allocator;
    const document = try gpa.alloc(u8, hs.max_document_bytes + 1);
    defer gpa.free(document);
    @memset(document, ' ');
    @memcpy(document[0..2], "{}");
    var candidate: Snapshot = .{
        .host_directory = "/selected-host",
        .kind = .sqlite,
        .store = "/selected-host",
        .socket = "/private/interface/rui.sock",
        .instance = @splat(1),
        .applied = @splat(2),
        .document = document[0..hs.max_document_bytes],
    };
    var record = try encode(gpa, candidate);
    defer record.deinit(gpa);
    const decoded = try inspect(record.bytes, candidate.host_directory);
    try std.testing.expectEqualSlices(u8, candidate.document.?, decoded.document.?);
    const last_source_byte = record.bytes.len - Checksum.digest_length - 1;
    record.bytes[last_source_byte] = '\t';
    try std.testing.expectError(error.InvalidCheckpoint, inspect(record.bytes, candidate.host_directory));
    candidate.document = document;
    try std.testing.expectError(error.InvalidCheckpoint, encode(gpa, candidate));
}

test "applied Host checkpoint advances only with current revision and renewed proof" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var host = try tmp.dir.createDirPathOpen(io, "host", .{ .permissions = .fromMode(0o700) });
    defer host.close(io);
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const directory = path[0..try host.realPath(io, &path)];
    const proof = struct {
        fn observe(verified: bool) bool {
            return verified;
        }
    }.observe;
    var first = try Pending.begin(io, gpa, directory);
    defer first.deinit(gpa);
    var delayed = try Pending.begin(io, gpa, directory);
    defer delayed.deinit(gpa);
    var snapshot: Snapshot = .{
        .host_directory = directory,
        .kind = .sqlite,
        .store = "/history/first",
        .socket = "/first/rui.sock",
        .instance = @splat(1),
        .applied = @splat(2),
        .document = "{}",
    };
    try first.publish(gpa, snapshot, false, proof);
    try std.testing.expectError(error.FileNotFound, host.statFile(io, filename, .{}));
    try first.publish(gpa, snapshot, true, proof);
    snapshot.instance = @splat(3);
    snapshot.store = "/history/later";
    snapshot.socket = "/later/rui.sock";
    try delayed.publish(gpa, snapshot, true, proof);
    const buffer = try gpa.alloc(u8, max_bytes + 1);
    defer secret_value.wipeAndFree(gpa, buffer, .of(u8), @returnAddress());
    const unchanged = try inspect((try private_file.read(io, first.path, buffer)).?, directory);
    try std.testing.expectEqualStrings("/history/first", unchanged.store);
    try std.testing.expectEqual(@as(protocol.InstanceId, @splat(1)), unchanged.instance);
    var later = try Pending.begin(io, gpa, directory);
    defer later.deinit(gpa);
    try later.publish(gpa, snapshot, true, proof);
    try std.testing.expectEqualDeep(snapshot, try inspect((try private_file.read(io, later.path, buffer)).?, directory));
}
