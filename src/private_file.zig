const std = @import("std");
const c = @import("posix");
const private_mode = @import("private_mode.zig");

pub fn openParent(io: std.Io, path: []const u8) !std.Io.Dir {
    if (!std.fs.path.isAbsolute(path)) return error.PathMustBeAbsolute;
    const basename = std.fs.path.basename(path);
    if (basename.len == 0 or basename.len > std.Io.Dir.max_name_bytes or
        std.mem.eql(u8, basename, ".") or std.mem.eql(u8, basename, ".."))
        return error.InvalidCredentialPath;
    const parent_path = std.fs.path.dirname(path) orelse return error.InvalidCredentialPath;
    var parent = try std.Io.Dir.openDirAbsolute(io, parent_path, .{ .iterate = true, .follow_symlinks = false });
    errdefer parent.close(io);
    try validateDirectory(io, parent);
    return parent;
}

pub fn read(io: std.Io, path: []const u8, buffer: []u8) !?[]u8 {
    var fixed: std.heap.FixedBufferAllocator = .init(buffer);
    return try readAlloc(io, path, fixed.allocator(), buffer.len);
}

pub fn readAlloc(io: std.Io, path: []const u8, allocator: std.mem.Allocator, capacity: usize) !?[:0]u8 {
    var parent = openParent(io, path) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer parent.close(io);
    return readAllocAt(io, parent, std.fs.path.basename(path), allocator, capacity, .private) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

pub fn readAt(io: std.Io, parent: std.Io.Dir, name: []const u8, buffer: []u8) ![]u8 {
    var fixed: std.heap.FixedBufferAllocator = .init(buffer);
    return try readAllocAt(io, parent, name, fixed.allocator(), buffer.len, .private);
}

pub const Fault = enum { write, file_sync, rename, directory_sync };

pub const Publication = union(enum) { committed, unconfirmed: anyerror };

pub const Locked = struct {
    io: std.Io,
    parent: std.Io.Dir,
    name: [std.Io.Dir.max_name_bytes]u8,
    name_len: usize,
    held: std.Io.File,

    pub fn open(io: std.Io, path: []const u8, kind: std.Io.File.Lock, reached_lock: ?*bool) !Locked {
        var parent = try openParent(io, path);
        errdefer parent.close(io);
        const basename = std.fs.path.basename(path);
        var result: Locked = .{ .io = io, .parent = parent, .name = undefined, .name_len = basename.len, .held = undefined };
        @memcpy(result.name[0..basename.len], basename);
        if (reached_lock) |reached| reached.* = true;
        result.held = try acquireLock(io, parent, basename, kind);
        return result;
    }

    pub fn close(self: *Locked) void {
        self.held.close(self.io);
        self.parent.close(self.io);
    }

    pub fn read(self: *Locked, buffer: []u8) ![]u8 {
        return readAt(self.io, self.parent, self.finalName(), buffer);
    }

    pub fn publish(self: *Locked, bytes: []const u8, mode: enum { create, replace }, fault: ?Fault, renamed: *bool) !void {
        const io = self.io;
        const final_name = self.finalName();
        if (mode == .replace) {
            if (try openValidated(io, self.parent, final_name)) |old| old.close(io);
        }
        var temp_buffer: [std.Io.Dir.max_name_bytes]u8 = undefined;
        const temp_name = try derivedName(final_name, ".tmp", &temp_buffer);
        try removeStale(io, self.parent, temp_name);
        {
            try writeTemporary(io, self.parent, temp_name, bytes, fault);
            errdefer self.parent.deleteFile(io, temp_name) catch {};
            if (fault == .rename) return error.InjectedCredentialRenameFailure;
            switch (mode) {
                .create => self.parent.renamePreserve(temp_name, self.parent, final_name, io) catch |err| switch (err) {
                    error.PathAlreadyExists => return error.PrivateDestinationOccupied,
                    else => return err,
                },
                .replace => try self.parent.rename(temp_name, self.parent, final_name, io),
            }
            renamed.* = true;
        }
        if (fault == .directory_sync) return error.InjectedCredentialDirectorySyncFailure;
        try syncDirectory(self.parent);
    }

    fn finalName(self: *const Locked) []const u8 {
        return self.name[0..self.name_len];
    }

    fn holdsFile(self: *Locked, buffer: []u8) !bool {
        const bytes = self.read(buffer) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        std.crypto.secureZero(u8, bytes);
        return true;
    }
};

fn derivedName(name: []const u8, suffix: []const u8, buffer: []u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, ".{s}{s}", .{ name, suffix });
}

fn acquireLock(io: std.Io, parent: std.Io.Dir, basename: []const u8, kind: std.Io.File.Lock) !std.Io.File {
    var buffer: [std.Io.Dir.max_name_bytes]u8 = undefined;
    const name = try derivedName(basename, ".lock", &buffer);
    const file = while (true) {
        break parent.openFile(io, name, .{
            .mode = .read_write,
            .allow_directory = false,
            .follow_symlinks = false,
            .lock = kind,
        }) catch |err| switch (err) {
            error.FileNotFound => parent.createFile(io, name, .{
                .read = true,
                .truncate = false,
                .exclusive = true,
                .lock = kind,
                .permissions = .fromMode(0o600),
            }) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => continue,
                else => return create_err,
            },
            else => return err,
        };
    };
    errdefer file.close(io);
    try validateFile(io, file);
    return file;
}

fn openValidated(io: std.Io, parent: std.Io.Dir, name: []const u8) !?std.Io.File {
    const file = parent.openFile(io, name, .{
        .allow_directory = false,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    errdefer file.close(io);
    try validateFile(io, file);
    return file;
}

fn removeStale(io: std.Io, parent: std.Io.Dir, name: []const u8) !void {
    const stale = try openValidated(io, parent, name) orelse return;
    defer stale.close(io);
    try parent.deleteFile(io, name);
}

pub fn createDraft(io: std.Io, arena: std.mem.Allocator, target: []const u8, bytes: []const u8) ![]const u8 {
    var parent = try openParent(io, target);
    defer parent.close(io);
    var random: [16]u8 = undefined;
    try std.Io.randomSecure(io, &random);
    const name = try std.fmt.allocPrint(arena, ".edit-{s}-{s}", .{ std.fmt.bytesToHex(random, .lower), std.fs.path.basename(target) });
    const path = try std.fs.path.join(arena, &.{ std.fs.path.dirname(target).?, name });
    try writeTemporary(io, parent, name, bytes, null);
    return path;
}

fn writeTemporary(io: std.Io, parent: std.Io.Dir, name: []const u8, bytes: []const u8, fault: ?Fault) !void {
    const file = try parent.createFile(io, name, .{
        .read = true,
        .exclusive = true,
        .permissions = .fromMode(0o600),
    });
    errdefer parent.deleteFile(io, name) catch {};
    defer file.close(io);
    if (fault == .write) {
        try file.writeStreamingAll(io, bytes[0..@min(4, bytes.len)]);
        return error.InjectedCredentialWriteFailure;
    }
    try file.writeStreamingAll(io, bytes);
    if (fault == .file_sync) return error.InjectedCredentialFileSyncFailure;
    try file.sync(io);
}

pub fn create(io: std.Io, path: []const u8, bytes: []const u8, buffer: []u8, published: *bool, fault: ?Fault) !bool {
    var locked = try Locked.open(io, path, .exclusive, null);
    defer locked.close();
    if (try locked.holdsFile(buffer)) return false;
    locked.publish(bytes, .create, fault, published) catch |err| switch (err) {
        error.PrivateDestinationOccupied => {
            if (try locked.holdsFile(buffer)) return false;
            return error.FileNotFound;
        },
        else => return err,
    };
    return true;
}

pub fn publish(io: std.Io, path: []const u8, bytes: []const u8) !void {
    var locked = try Locked.open(io, path, .exclusive, null);
    defer locked.close();
    var renamed = false;
    return locked.publish(bytes, .replace, null, &renamed);
}

pub fn syncDirectory(directory: std.Io.Dir) !void {
    if (std.c.fsync(directory.handle) != 0) return error.DirectorySyncFailed;
}

pub fn edit(io: std.Io, path: []const u8, buffer: []u8, context: anytype, comptime change: anytype, fault: ?Fault) !Publication {
    var locked = try Locked.open(io, path, .exclusive, null);
    defer locked.close();
    const current = locked.read(buffer) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (current) |bytes| std.crypto.secureZero(u8, bytes);
    if (try change(context, current)) |replacement| {
        var renamed = false;
        locked.publish(replacement, .replace, fault, &renamed) catch |err| {
            if (renamed) return .{ .unconfirmed = err };
            return err;
        };
    }
    return .committed;
}

pub fn appendJournalLine(io: std.Io, dir: std.Io.Dir, comptime stem: []const u8, line: []const u8, buffer: []u8) !void {
    const records = stem ++ ".jsonl";
    const pending = stem ++ ".tmp";
    if (line.len == 0 or line.len >= buffer.len or std.mem.indexOfScalar(u8, line, '\n') != line.len - 1) return error.InvalidJournalLine;
    try validateJournalDirectory(io, dir);
    const lock: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
    for (0..50) |_| {
        if (try lock.tryLock(io, .exclusive)) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.LogBusy;
    defer lock.unlock(io);

    var previous = try readJournalAt(io, dir, records, buffer);
    while (previous.len + line.len >= buffer.len) {
        const end = std.mem.indexOfScalar(u8, previous, '\n') orelse return error.InvalidLog;
        previous = previous[end + 1 ..];
    }

    dir.deleteFile(io, pending) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    const file = try dir.createFile(io, pending, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer file.close(io);
    try validateJournalFile(io, file);
    try file.writeStreamingAll(io, previous);
    try file.writeStreamingAll(io, line);
    try dir.rename(pending, dir, records, io);
}

fn readJournalAt(io: std.Io, dir: std.Io.Dir, name: []const u8, buffer: []u8) ![]const u8 {
    var fixed: std.heap.FixedBufferAllocator = .init(buffer);
    const previous = readAllocAt(io, dir, name, fixed.allocator(), buffer.len, .journal) catch |err| switch (err) {
        error.FileNotFound => return "",
        else => return err,
    };
    if (previous.len != 0 and previous[previous.len - 1] != '\n') return error.InvalidLog;
    return previous;
}

fn readAllocAt(io: std.Io, parent: std.Io.Dir, name: []const u8, allocator: std.mem.Allocator, capacity: usize, policy: Policy) ![:0]u8 {
    const file: std.Io.File = .{ .handle = try std.posix.openat(parent.handle, name, .{
        .ACCMODE = .RDONLY,
        .NONBLOCK = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0), .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const stat = try fileStat(io, file, policy);
    if (stat.size >= capacity) return error.CredentialFileTooLarge;
    return readSized(io, file, @intCast(stat.size), allocator);
}

fn readSized(io: std.Io, file: std.Io.File, size: usize, allocator: std.mem.Allocator) ![:0]u8 {
    const bytes = try allocator.alloc(u8, size + 1);
    errdefer @import("secret_value.zig").wipeAndFree(allocator, bytes, .of(u8), @returnAddress());
    const count = try file.readPositionalAll(io, bytes, 0);
    if (count != size) return error.CredentialFileChanged;
    bytes[count] = 0;
    return bytes[0..count :0];
}

pub fn validateDirectory(io: std.Io, dir: std.Io.Dir) !void {
    _ = try directoryStat(io, dir);
}

fn validateJournalDirectory(io: std.Io, dir: std.Io.Dir) !void {
    const stat = try directoryStat(io, dir);
    if (stat.permissions.toMode() & 0o7777 != 0o700) return error.InsecureJournalDirectory;
}

fn directoryStat(io: std.Io, dir: std.Io.Dir) !std.Io.File.Stat {
    const stat = try dir.stat(io);
    if (stat.kind != .directory or !private_mode.keepsOthersOut(stat.permissions.toMode()))
        return error.InsecureCredentialDirectory;
    try validateOwner(dir.handle);
    return stat;
}

pub fn validateFile(io: std.Io, file: std.Io.File) !void {
    _ = try fileStat(io, file, .private);
}

fn validateJournalFile(io: std.Io, file: std.Io.File) !void {
    _ = try fileStat(io, file, .journal);
}

const Policy = enum { private, journal };

fn fileStat(io: std.Io, file: std.Io.File, policy: Policy) !std.Io.File.Stat {
    const stat = try file.stat(io);
    if (stat.kind != .file or !private_mode.keepsOthersOut(stat.permissions.toMode()))
        return error.InsecureCredentialFile;
    try validateOwner(file.handle);
    if (policy == .journal and (stat.permissions.toMode() & 0o7777 != 0o600 or stat.nlink != 1)) return error.InsecureJournalFile;
    return stat;
}

fn validateOwner(handle: anytype) !void {
    if (!@import("os").supported) return error.UnsupportedPlatform;
    var stat: c.struct_stat = undefined;
    if (c.fstat(handle, &stat) != 0) return error.StatFailed;
    try validateUid(stat.st_uid);
}

fn validateUid(uid: @TypeOf(c.geteuid())) !void {
    if (uid != c.geteuid()) return error.NotOwnedByCurrentUser;
}

test "private file read detects growth and shrinkage and wipes the attempted read" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "secret", .{ .read = true });
    defer file.close(io);
    try file.writeStreamingAll(io, "secret");
    for ([_]usize{ 5, 7 }) |size| {
        var storage: [8]u8 = @splat(0xa5);
        var fixed: std.heap.FixedBufferAllocator = .init(&storage);
        try std.testing.expectError(error.CredentialFileChanged, readSized(io, file, size, fixed.allocator()));
        try std.testing.expect(std.mem.allEqual(u8, storage[0 .. size + 1], 0));
    }
}

test "private file storage includes one byte beyond the document even when empty" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "document", .{ .permissions = .fromMode(0o600) });
    defer file.close(io);
    for ([_][]const u8{ "", "{}" }) |document| {
        try file.writeStreamingAll(io, document);
        var bytes: [3]u8 = undefined;
        try std.testing.expectError(error.CredentialFileTooLarge, readAt(io, tmp.dir, "document", bytes[0..document.len]));
        const result = try readAt(io, tmp.dir, "document", bytes[0 .. document.len + 1]);
        try std.testing.expectEqualStrings(document, result);
        try std.testing.expectEqual(@as(u8, 0), bytes[document.len]);
    }
}

test "stall journal adds exact modes and a single link to private file validation" {
    if (!@import("os").supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try std.testing.expectError(error.NotOwnedByCurrentUser, validateUid(c.geteuid() +% 1));
    try tmp.dir.setPermissions(io, .fromMode(0o500));
    try validateDirectory(io, tmp.dir);
    try std.testing.expectError(error.InsecureJournalDirectory, validateJournalDirectory(io, tmp.dir));
    try tmp.dir.setPermissions(io, .fromMode(0o700));
    try validateJournalDirectory(io, tmp.dir);
    const file = try tmp.dir.createFile(io, "record", .{ .permissions = .fromMode(0o600) });
    defer file.close(io);
    try validateJournalFile(io, file);
    try std.testing.expectError(error.InsecureCredentialFile, validateJournalFile(io, .{ .handle = tmp.dir.handle, .flags = .{ .nonblocking = false } }));
    try std.testing.expectError(error.InsecureCredentialDirectory, validateJournalDirectory(io, .{ .handle = file.handle }));
    try file.setPermissions(io, .fromMode(0o644));
    try std.testing.expectError(error.InsecureCredentialFile, validateJournalFile(io, file));
    try file.setPermissions(io, .fromMode(0o400));
    try validateFile(io, file);
    try std.testing.expectError(error.InsecureJournalFile, validateJournalFile(io, file));
    try file.setPermissions(io, .fromMode(0o600));
    try tmp.dir.hardLink("record", tmp.dir, "second", io, .{});
    try validateFile(io, file);
    try std.testing.expectError(error.InsecureJournalFile, validateJournalFile(io, file));
}

test "stall journal append keeps whole lines up to the exact byte limit" {
    if (!@import("os").supported) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.setPermissions(io, .fromMode(0o700));
    var buffer: [7]u8 = undefined;
    for ([_][]const u8{ "", "1", "1\n2\n", "123456\n" }) |invalid|
        try std.testing.expectError(error.InvalidJournalLine, appendJournalLine(io, tmp.dir, "sample", invalid, &buffer));
    for ([_][]const u8{ "1\n", "234\n" }) |line| try appendJournalLine(io, tmp.dir, "sample", line, &buffer);
    try std.testing.expectEqualStrings("1\n234\n", try tmp.dir.readFile(io, "sample.jsonl", &buffer));
    try appendJournalLine(io, tmp.dir, "sample", "5\n", &buffer);
    try std.testing.expectEqualStrings("234\n5\n", try tmp.dir.readFile(io, "sample.jsonl", &buffer));
}

fn testPath(tmp: *std.testing.TmpDir, name: []const u8, buffer: []u8) ![]const u8 {
    const io = std.testing.io;
    var private = try tmp.dir.createDirPathOpen(io, "private", .{
        .permissions = .fromMode(0o700),
        .open_options = .{ .iterate = true },
    });
    private.close(io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &root);
    return std.fmt.bufPrint(buffer, "{s}/private/{s}", .{ root[0..len], name });
}

test "a private file created once is never replaced" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(&tmp, "host-id", &path_buffer);
    var buffer: [128]u8 = undefined;
    var published = false;
    try std.testing.expect(try create(io, path, "first\n", &buffer, &published, null));
    try std.testing.expect(!try create(io, path, "second\n", &buffer, &published, null));
    try std.testing.expectEqualStrings("first\n", (try read(io, path, &buffer)).?);
    try std.testing.expectEqual(@as(u16, 0o600), (try tmp.dir.statFile(io, "private/host-id", .{})).permissions.toMode() & 0o777);
}

test "private creation preserves a destination that appears after the absence check" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(&tmp, "host.json.bak", &path_buffer);
    var locked = try Locked.open(io, path, .exclusive, null);
    defer locked.close();
    var buffer: [128]u8 = undefined;
    try std.testing.expectError(error.FileNotFound, locked.read(&buffer));

    const independent = try locked.parent.createFile(io, locked.finalName(), .{
        .exclusive = true,
        .permissions = .fromMode(0o600),
    });
    defer independent.close(io);
    try independent.writeStreamingAll(io, "independent backup\n");

    var published = false;
    try std.testing.expectError(error.PrivateDestinationOccupied, locked.publish("new backup\n", .create, null, &published));
    try std.testing.expect(!published);
    try std.testing.expectEqualStrings("independent backup\n", try locked.read(&buffer));
    try std.testing.expectError(error.FileNotFound, locked.parent.access(io, ".host.json.bak.tmp", .{}));
}

test "private backup creation distinguishes precommit failure from sync uncertainty" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(&tmp, "host.json.bak", &path_buffer);
    const document = "{\"store\":{\"sqlite\":{\"dir\":\"/moved/store\"}},\"key\":\"file:/private/key\",";
    var buffer: [128]u8 = undefined;
    var published = false;
    inline for (.{
        .{ Fault.write, error.InjectedCredentialWriteFailure },
        .{ Fault.file_sync, error.InjectedCredentialFileSyncFailure },
        .{ Fault.rename, error.InjectedCredentialRenameFailure },
    }) |case| {
        try std.testing.expectError(case[1], create(io, path, document, &buffer, &published, case[0]));
        try std.testing.expect(!published);
        try std.testing.expectEqual(null, try read(io, path, &buffer));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "private/.host.json.bak.tmp", .{}));
    }
    try std.testing.expectError(error.InjectedCredentialDirectorySyncFailure, create(io, path, document, &buffer, &published, .directory_sync));
    try std.testing.expect(published);
    try std.testing.expect(!try create(io, path, "other settings", &buffer, &published, null));
    try std.testing.expectEqualStrings(document, (try read(io, path, &buffer)).?);
    try std.testing.expectEqual(@as(u16, 0o600), (try tmp.dir.statFile(io, "private/host.json.bak", .{})).permissions.toMode() & 0o777);
}

test "each replacement failure leaves only a complete old or new file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(&tmp, "auth", &path_buffer);
    try publish(io, path, "old document");
    inline for (.{
        .{ Fault.write, error.InjectedCredentialWriteFailure },
        .{ Fault.file_sync, error.InjectedCredentialFileSyncFailure },
        .{ Fault.rename, error.InjectedCredentialRenameFailure },
        .{ Fault.directory_sync, error.InjectedCredentialDirectorySyncFailure },
    }) |case| {
        var locked = try Locked.open(io, path, .exclusive, null);
        var renamed = false;
        try std.testing.expectError(case[1], locked.publish("new document", .replace, case[0], &renamed));
        locked.close();
        try std.testing.expectEqual(case[0] == .directory_sync, renamed);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "private/.auth.tmp", .{}));
        var observed: [64]u8 = undefined;
        try std.testing.expectEqualStrings(if (case[0] == .directory_sync) "new document" else "old document", (try read(io, path, &observed)).?);
    }
}

test "private document edit distinguishes callback key sync from document rename uncertainty" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(&tmp, "host.json", &path_buffer);
    var buffer: [128]u8 = undefined;
    const Edit = struct {
        fn replace(_: void, current: ?[]const u8) !?[]const u8 {
            try std.testing.expectEqualStrings("old", current.?);
            return "new";
        }
        fn keySync(_: void, _: ?[]const u8) !?[]const u8 {
            return error.DirectorySyncFailed;
        }
    };
    try publish(io, path, "old");
    try std.testing.expectError(error.DirectorySyncFailed, edit(io, path, &buffer, {}, Edit.keySync, null));
    try std.testing.expectEqualStrings("old", (try read(io, path, &buffer)).?);
    for ([_]Fault{ .write, .file_sync, .rename }) |fault| {
        const result = edit(io, path, &buffer, {}, Edit.replace, fault);
        if (result) |_| return error.TestExpectedError else |_| {}
        try std.testing.expectEqualStrings("old", (try read(io, path, &buffer)).?);
    }
    const uncertain = try edit(io, path, &buffer, {}, Edit.replace, .directory_sync);
    try std.testing.expectEqual(error.InjectedCredentialDirectorySyncFailure, uncertain.unconfirmed);
    try std.testing.expectEqualStrings("new", (try read(io, path, &buffer)).?);
}

test "private document edits hold one lock across concurrent read modify and publication" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(&tmp, "host.json", &path_buffer);
    try publish(io, path, "0");
    const Worker = struct {
        path: []const u8,
        bytes: [32]u8 = undefined,
        failure: ?anyerror = null,
        fn change(self: *@This(), current: ?[]const u8) !?[]const u8 {
            const value = try std.fmt.parseInt(u32, current.?, 10);
            return try std.fmt.bufPrint(&self.bytes, "{d}", .{value + 1});
        }
        fn run(self: *@This()) void {
            var read_buffer: [32]u8 = undefined;
            for (0..20) |_| {
                _ = edit(std.testing.io, self.path, &read_buffer, self, change, null) catch |err| {
                    self.failure = err;
                    return;
                };
            }
        }
    };
    var workers = [_]Worker{ .{ .path = path }, .{ .path = path } };
    var threads: [2]std.Thread = undefined;
    for (&workers, &threads) |*worker, *thread| thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
    for (threads) |thread| thread.join();
    for (workers) |worker| try std.testing.expectEqual(@as(?anyerror, null), worker.failure);
    var result: [32]u8 = undefined;
    try std.testing.expectEqualStrings("40", (try read(io, path, &result)).?);
}
