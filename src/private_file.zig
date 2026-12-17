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
