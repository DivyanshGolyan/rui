//! Private on-disk store for TUI draft images.
//!
//! Each TUI process owns `$HOME/.rui-drafts/<owner>/` (0700) and holds an exclusive
//! flock on that directory for its lifetime. Files are named by content digest (hex),
//! written atomically, and deleted only by `sweep` against the live set, so one owner
//! derives deletion from what is held rather than counting references.

const std = @import("std");
const c = @import("posix");

pub const directory_name = ".rui-drafts";
pub const Digest = [32]u8;
pub const owner_hex_len = 16;
pub const digest_hex_len = 2 * @sizeOf(Digest);
const temp_suffix = ".tmp";

pub const Store = struct {
    parent: std.Io.Dir,
    dir: std.Io.Dir,
    owner: [owner_hex_len]u8,

    pub fn open(io: std.Io, home: []const u8) !Store {
        const parent = try openParent(io, home, true);
        errdefer parent.close(io);
        // Another TUI's sibling sweep can lock and remove a new directory before this one locks it, so a directory
        // counts only once it is locked and its name still names it; otherwise try a fresh name.
        for (0..3) |_| {
            var random: [owner_hex_len / 2]u8 = undefined;
            try std.Io.randomSecure(io, &random);
            const owner = std.fmt.bytesToHex(random, .lower);
            try parent.createDir(io, &owner, .fromMode(0o700));
            const dir = parent.openDir(io, &owner, .{ .follow_symlinks = false, .iterate = true }) catch continue;
            if (!(tryLock(dir) catch false) or !namesDirectory(io, parent, &owner, dir)) {
                dir.close(io);
                continue;
            }
            errdefer dir.close(io);
            try validateDirectory(io, dir);
            removeSiblings(io, parent, &owner);
            return .{ .parent = parent, .dir = dir, .owner = owner };
        }
        return error.StoreBusy;
    }

    /// Keeps the locked directory open across the relaunch's exec, so its lock never lapses: another TUI's sweep of
    /// dead owners cannot take a directory whose lock is still held.
    /// Call it as the relaunch's last step that can fail: until exec, a child this TUI starts would inherit the lock.
    pub fn handOver(self: Store) !void {
        if (c.fcntl(self.dir.handle, c.F_SETFD, @as(c_int, 0)) != 0) return error.StoreHandOverFailed;
    }

    /// The locked directory's descriptor, which `handOver` keeps open across exec under the same number.
    pub fn descriptor(self: Store) std.posix.fd_t {
        return self.dir.handle;
    }

    /// Takes over the store a relaunching TUI handed over: `handle` is the inherited, still locked directory, which
    /// must still be `owner` under `home`'s store.
    pub fn inherit(io: std.Io, home: []const u8, owner: []const u8, handle: std.posix.fd_t) !Store {
        if (!validOwner(owner)) return error.InvalidStoreOwner;
        const parent = try openParent(io, home, false);
        errdefer parent.close(io);
        const dir: std.Io.Dir = .{ .handle = handle };
        try validateDirectory(io, dir);
        if (!namesDirectory(io, parent, owner, dir)) return error.StoreNotInherited;
        if (!try tryLock(dir)) return error.StoreNotInherited;
        if (c.fcntl(handle, c.F_SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) return error.StoreHandOverFailed;
        var name: [owner_hex_len]u8 = undefined;
        @memcpy(&name, owner);
        return .{ .parent = parent, .dir = dir, .owner = name };
    }

    pub fn path(self: Store, io: std.Io, buffer: []u8) ![]const u8 {
        const length = try self.dir.realPath(io, buffer);
        return buffer[0..length];
    }

    pub fn put(self: Store, io: std.Io, digest: Digest, bytes: []const u8) !void {
        const name = fileName(digest);
        const temp = tempName(digest);
        errdefer self.dir.deleteFile(io, &temp) catch {};
        var file = try self.dir.createFile(io, &temp, .{ .permissions = .fromMode(0o600) });
        defer file.close(io);
        try file.writeStreamingAll(io, bytes);
        try self.dir.rename(&temp, self.dir, &name, io);
    }

    pub fn read(self: Store, gpa: std.mem.Allocator, io: std.Io, digest: Digest) ![]u8 {
        const name = fileName(digest);
        return self.dir.readFileAlloc(io, &name, gpa, .unlimited);
    }

    /// Whether the image with `digest` is already stored. Any stat failure reads as absent, so the caller rereads it.
    pub fn has(self: Store, io: std.Io, digest: Digest) bool {
        const name = fileName(digest);
        _ = self.dir.statFile(io, &name, .{}) catch return false;
        return true;
    }

    /// Deletes every file in the owner directory that no live digest names.
    pub fn sweep(self: Store, io: std.Io, live: []const Digest) !void {
        var it = self.dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or isLive(entry.name, live)) continue;
            try self.dir.deleteFile(io, entry.name);
        }
    }

    /// Deletes all files and the owner directory, and closes the store.
    pub fn remove(self: Store, io: std.Io) !void {
        defer self.close(io);
        try emptyDirectory(io, self.dir);
        try self.parent.deleteDir(io, &self.owner);
    }

    fn close(self: Store, io: std.Io) void {
        self.dir.close(io);
        self.parent.close(io);
    }
};

fn openParent(io: std.Io, home: []const u8, create: bool) !std.Io.Dir {
    if (!std.fs.path.isAbsolute(home)) return error.InvalidStoreHome;
    var home_dir = try std.Io.Dir.cwd().openDir(io, home, .{});
    defer home_dir.close(io);
    if (create) home_dir.createDir(io, directory_name, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const parent = try home_dir.openDir(io, directory_name, .{ .follow_symlinks = false, .iterate = true });
    errdefer parent.close(io);
    try validateDirectory(io, parent);
    return parent;
}

fn validateDirectory(io: std.Io, dir: std.Io.Dir) !void {
    const stat = try dir.stat(io);
    if (stat.kind != .directory or stat.permissions.toMode() & 0o777 != 0o700) return error.InsecureStore;
    var owner_stat: c.struct_stat = undefined;
    if (c.fstat(dir.handle, &owner_stat) != 0) return error.StoreStatFailed;
    if (owner_stat.st_uid != c.geteuid()) return error.StoreNotOwned;
}

/// `flock` rejects the O_PATH descriptor that `openDir` returns unless `.iterate` is set.
fn tryLock(dir: std.Io.Dir) !bool {
    return @import("platform.zig").lockExclusive(dir.handle);
}

/// Removes owner directories whose lock can be taken, i.e. whose process is gone.
fn namesDirectory(io: std.Io, parent: std.Io.Dir, name: []const u8, dir: std.Io.Dir) bool {
    const named = parent.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
    const held = dir.stat(io) catch return false;
    return named.kind == .directory and named.inode == held.inode;
}

fn removeSiblings(io: std.Io, parent: std.Io.Dir, own: []const u8) void {
    var it = parent.iterate();
    while (it.next(io) catch return) |entry| {
        if (entry.kind != .directory or !validOwner(entry.name) or std.mem.eql(u8, entry.name, own)) continue;
        removeSibling(io, parent, entry.name) catch {};
    }
}

fn removeSibling(io: std.Io, parent: std.Io.Dir, name: []const u8) !void {
    const dir = try parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = true });
    defer dir.close(io);
    try validateDirectory(io, dir);
    if (!try tryLock(dir)) return;
    try emptyDirectory(io, dir);
    try parent.deleteDir(io, name);
}

fn emptyDirectory(io: std.Io, dir: std.Io.Dir) !void {
    var it = dir.iterate();
    while (try it.next(io)) |entry| try dir.deleteFile(io, entry.name);
}

fn validOwner(name: []const u8) bool {
    if (name.len != owner_hex_len) return false;
    for (name) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// The name of the file holding the image with `digest`.
pub fn fileName(digest: Digest) [digest_hex_len]u8 {
    return std.fmt.bytesToHex(digest, .lower);
}

fn tempName(digest: Digest) [digest_hex_len + temp_suffix.len]u8 {
    var name: [digest_hex_len + temp_suffix.len]u8 = undefined;
    const hex = fileName(digest);
    @memcpy(name[0..digest_hex_len], &hex);
    @memcpy(name[digest_hex_len..], temp_suffix);
    return name;
}

fn isLive(name: []const u8, live: []const Digest) bool {
    for (live) |digest| {
        const hex = fileName(digest);
        if (std.mem.eql(u8, &hex, name)) return true;
    }
    return false;
}

fn digestOf(bytes: []const u8) Digest {
    var out: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

test "draft store writes private files and sweeps only unnamed ones" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home_length = try tmp.dir.realPath(io, &home_buffer);
    const home = home_buffer[0..home_length];

    const store = try Store.open(io, home);
    const owner = store.owner;
    const one = digestOf("first image");
    const two = digestOf("second image");
    try store.put(io, one, "first image");
    try store.put(io, two, "second image");

    const one_name = fileName(one);
    const stat = try store.dir.statFile(io, &one_name, .{});
    try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
    const read_back = try store.read(gpa, io, two);
    defer gpa.free(read_back);
    try std.testing.expectEqualStrings("second image", read_back);

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const owner_path = try store.path(io, &path_buffer);
    try std.testing.expect(std.mem.endsWith(u8, owner_path, &owner));

    try store.sweep(io, &.{one});
    try std.testing.expectError(error.FileNotFound, store.read(gpa, io, two));
    const kept = try store.read(gpa, io, one);
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("first image", kept);

    try store.remove(io);
    const parent = try tmp.dir.openDir(io, directory_name, .{});
    defer parent.close(io);
    try std.testing.expectError(error.FileNotFound, parent.statFile(io, &owner, .{}));
}

test "draft store keeps live owners and handed-over stores, and removes dead siblings" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home_length = try tmp.dir.realPath(io, &home_buffer);
    const home = home_buffer[0..home_length];

    try tmp.dir.createDir(io, directory_name, .fromMode(0o700));
    const parent = try tmp.dir.openDir(io, directory_name, .{});
    defer parent.close(io);
    const dead_name = "0123456789abcdef";
    try parent.createDir(io, dead_name, .fromMode(0o700));
    const dead = try parent.openDir(io, dead_name, .{});
    (try dead.createFile(io, "image", .{})).close(io);
    dead.close(io);

    const first = try Store.open(io, home);
    const owner = first.owner;
    try first.put(io, @splat(7), "kept");
    const second = try Store.open(io, home);
    defer second.close(io);
    try std.testing.expectError(error.FileNotFound, parent.statFile(io, dead_name, .{}));

    // A relaunch hands the still locked directory over: a third TUI opening meanwhile keeps it, and the new process
    // takes it over with its files.
    try first.handOver();
    const handle = first.descriptor();
    first.parent.close(io);
    const third = try Store.open(io, home);
    defer third.close(io);
    const inherited = try Store.inherit(io, home, &owner, handle);
    defer inherited.close(io);
    const kept = try inherited.read(std.testing.allocator, io, @splat(7));
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("kept", kept);
    // The second TUI's live directory is not this owner's to take.
    try std.testing.expectError(error.StoreNotInherited, Store.inherit(io, home, &second.owner, handle));
    try std.testing.expectError(error.InvalidStoreOwner, Store.inherit(io, home, "../escape", handle));
}
