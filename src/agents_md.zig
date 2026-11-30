const std = @import("std");
const repository = @import("repository.zig");
const skills = @import("skills.zig");
const Allocator = std.mem.Allocator;

pub const file_name = "AGENTS.md";
pub const max_file_bytes = 64 * 1024;

/// Bytes are owned by the File. Oversized and non-UTF-8 files carry their size instead.
pub const Text = union(enum) {
    bytes: []const u8,
    too_large: u64,
    invalid_utf8: u64,
};

/// `path` is the canonical real path of the AGENTS.md file. `directory` is the
/// canonical directory it sits in, which is the directory it governs.
pub const File = struct {
    path: []const u8,
    directory: []const u8,
    text: Text,
};

/// Frees a slice returned by `chain`.
pub fn deinit(allocator: Allocator, files: []File) void {
    for (files) |file| freeFile(allocator, file);
    allocator.free(files);
}

/// The AGENTS.md files that govern `directory`, repository root first and
/// `directory` last. With no repository the chain is only `directory`'s own file.
/// Caller owns the slice and frees it with `deinit`.
pub fn chain(allocator: Allocator, io: std.Io, directory: []const u8) ![]File {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const canonical_directory = try repository.canonical(scratch, io, directory);
    const root = try repository.root(scratch, io, canonical_directory);
    var directories: std.ArrayList([]const u8) = .empty;
    var cursor: ?[]const u8 = canonical_directory;
    while (cursor) |current| : (cursor = std.fs.path.dirname(current)) {
        try directories.append(scratch, current);
        if (std.mem.eql(u8, current, root)) break;
    }
    var files: std.ArrayList(File) = .empty;
    errdefer {
        for (files.items) |file| freeFile(allocator, file);
        files.deinit(allocator);
    }
    var index = directories.items.len;
    while (index > 0) {
        index -= 1;
        if (try governing(allocator, scratch, io, directories.items[index])) |file| {
            try files.append(allocator, file);
        }
    }
    return files.toOwnedSlice(allocator);
}

/// The file as the model reads it, in the wording Codex uses: a heading naming the directory the file governs, then the
/// file's text inside INSTRUCTIONS tags. A file Rui would not load says so, with its size, and asks the model to read it.
pub fn render(allocator: Allocator, file: File) ![]const u8 {
    return switch (file.text) {
        .bytes => |bytes| std.fmt.allocPrint(allocator, "# AGENTS.md instructions for {s}\n\n<INSTRUCTIONS>\n{s}\n</INSTRUCTIONS>", .{ file.directory, bytes }),
        .too_large => |size| std.fmt.allocPrint(allocator, "# AGENTS.md instructions for {s}\n\n<INSTRUCTIONS>\nRui did not load {s}: it is {d} bytes, over the {d} byte limit. Read it with Bash before working in {s}.\n</INSTRUCTIONS>", .{ file.directory, file.path, size, max_file_bytes, file.directory }),
        .invalid_utf8 => |size| std.fmt.allocPrint(allocator, "# AGENTS.md instructions for {s}\n\n<INSTRUCTIONS>\nRui did not load {s}: its {d} bytes are not UTF-8 text. Read it with Bash before working in {s}.\n</INSTRUCTIONS>", .{ file.directory, file.path, size, file.directory }),
    };
}

fn freeFile(allocator: Allocator, file: File) void {
    allocator.free(file.path);
    allocator.free(file.directory);
    switch (file.text) {
        .bytes => |bytes| allocator.free(bytes),
        .too_large, .invalid_utf8 => {},
    }
}

/// A directory whose AGENTS.md cannot be opened or read is skipped, not reported.
fn governing(allocator: Allocator, scratch: Allocator, io: std.Io, directory: []const u8) !?File {
    return readGoverning(allocator, scratch, io, directory) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
}

fn readGoverning(allocator: Allocator, scratch: Allocator, io: std.Io, directory: []const u8) !?File {
    const file_path = try std.fs.path.join(scratch, &.{ directory, file_name });
    const fd = try std.posix.openat(std.posix.AT.FDCWD, file_path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return null;
    const path = try allocator.dupe(u8, try repository.canonical(scratch, io, file_path));
    errdefer allocator.free(path);
    const owned_directory = try allocator.dupe(u8, directory);
    errdefer allocator.free(owned_directory);
    const text = try readText(allocator, io, file, stat.size);
    return .{ .path = path, .directory = owned_directory, .text = text };
}

/// Size is checked before any read, so oversized files are never loaded.
fn readText(allocator: Allocator, io: std.Io, file: std.Io.File, size: u64) !Text {
    if (size > max_file_bytes) return .{ .too_large = size };
    const bytes = skills.readSkillBytes(allocator, io, file, @intCast(size), null) catch |err| switch (err) {
        error.InvalidUtf8 => return .{ .invalid_utf8 = size },
        else => |other| return other,
    };
    return .{ .bytes = bytes };
}

fn writeFixture(dir: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
    const io = std.testing.io;
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
    try dir.writeFile(io, .{ .sub_path = path, .data = bytes });
}

fn expectBytes(file: File, directory: []const u8, expected: []const u8) !void {
    try std.testing.expectEqualStrings(directory, file.directory);
    switch (file.text) {
        .bytes => |bytes| try std.testing.expectEqualStrings(expected, bytes),
        else => return error.TestUnexpectedResult,
    }
}

test "agents md chain returns repository root first down to the workspace" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try skills.fixturePath(allocator, tmp.dir);
    defer allocator.free(root);
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    try writeFixture(tmp.dir, "AGENTS.md", "root rules\n");
    try writeFixture(tmp.dir, "sub/AGENTS.md", "sub rules\n");
    try tmp.dir.createDirPath(io, "sub/deeper/workspace");
    const workspace = try std.fs.path.join(allocator, &.{ root, "sub", "deeper", "workspace" });
    defer allocator.free(workspace);
    const files = try chain(allocator, io, workspace);
    defer deinit(allocator, files);
    try std.testing.expectEqual(@as(usize, 2), files.len);
    const sub_directory = try std.fs.path.join(allocator, &.{ root, "sub" });
    defer allocator.free(sub_directory);
    try expectBytes(files[0], root, "root rules\n");
    try expectBytes(files[1], sub_directory, "sub rules\n");
}

test "agents md chain without a repository is only the directory's own file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var parent = try std.Io.Dir.openDirAbsolute(io, "/tmp", .{});
    defer parent.close(io);
    var random: [12]u8 = undefined;
    io.random(&random);
    const name = "rui-agents-md-".* ++ std.fmt.bytesToHex(random, .lower);
    try parent.createDir(io, &name, .fromMode(0o700));
    defer parent.deleteTree(io, &name) catch @panic("agents md fixture cleanup failed");
    var dir = try parent.openDir(io, &name, .{});
    defer dir.close(io);
    const root = try skills.fixturePath(allocator, dir);
    defer allocator.free(root);
    const workspace = try std.fs.path.join(allocator, &.{ root, "workspace" });
    defer allocator.free(workspace);
    if (!std.mem.eql(u8, workspace, try repository.root(allocator, io, workspace))) return error.SkipZigTest;
    try writeFixture(dir, "AGENTS.md", "ancestor rules\n");
    try writeFixture(dir, "workspace/AGENTS.md", "workspace rules\n");
    const files = try chain(allocator, io, workspace);
    defer deinit(allocator, files);
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try expectBytes(files[0], workspace, "workspace rules\n");
}

test "agents md chain treats a .git file as the repository root" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try skills.fixturePath(allocator, tmp.dir);
    defer allocator.free(root);
    try writeFixture(tmp.dir, ".git", "gitdir: /elsewhere/worktrees/rui\n");
    try writeFixture(tmp.dir, "AGENTS.md", "root rules\n");
    try writeFixture(tmp.dir, "sub/AGENTS.md", "sub rules\n");
    const sub = try std.fs.path.join(allocator, &.{ root, "sub" });
    defer allocator.free(sub);
    const files = try chain(allocator, io, sub);
    defer deinit(allocator, files);
    try std.testing.expectEqual(@as(usize, 2), files.len);
    try expectBytes(files[0], root, "root rules\n");
    try expectBytes(files[1], sub, "sub rules\n");
}

test "agents md chain reports files over the size limit by size instead of bytes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try skills.fixturePath(allocator, tmp.dir);
    defer allocator.free(root);
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    const oversized = try allocator.alloc(u8, max_file_bytes + 1);
    defer allocator.free(oversized);
    @memset(oversized, 'a');
    try writeFixture(tmp.dir, "AGENTS.md", oversized);
    const at_limit = try allocator.alloc(u8, max_file_bytes);
    defer allocator.free(at_limit);
    @memset(at_limit, 'b');
    try writeFixture(tmp.dir, "sub/AGENTS.md", at_limit);
    const sub = try std.fs.path.join(allocator, &.{ root, "sub" });
    defer allocator.free(sub);
    const files = try chain(allocator, io, sub);
    defer deinit(allocator, files);
    try std.testing.expectEqual(@as(usize, 2), files.len);
    switch (files[0].text) {
        .too_large => |size| try std.testing.expectEqual(@as(u64, max_file_bytes + 1), size),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(usize, max_file_bytes), files[1].text.bytes.len);
}

test "agents md chain reports invalid UTF-8 by size instead of bytes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try skills.fixturePath(allocator, tmp.dir);
    defer allocator.free(root);
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    const invalid = "bad \xff\n";
    try writeFixture(tmp.dir, "AGENTS.md", invalid);
    const files = try chain(allocator, io, root);
    defer deinit(allocator, files);
    try std.testing.expectEqual(@as(usize, 1), files.len);
    switch (files[0].text) {
        .invalid_utf8 => |size| try std.testing.expectEqual(@as(u64, invalid.len), size),
        else => return error.TestUnexpectedResult,
    }
}

test "agents md chain skips a directory named AGENTS.md" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try skills.fixturePath(allocator, tmp.dir);
    defer allocator.free(root);
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    try tmp.dir.createDirPath(io, "AGENTS.md");
    try writeFixture(tmp.dir, "sub/AGENTS.md", "sub rules\n");
    const sub = try std.fs.path.join(allocator, &.{ root, "sub" });
    defer allocator.free(sub);
    const files = try chain(allocator, io, sub);
    defer deinit(allocator, files);
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try expectBytes(files[0], sub, "sub rules\n");
}

test "agents md chain reports a symlinked file at its canonical target path" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try skills.fixturePath(allocator, tmp.dir);
    defer allocator.free(root);
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    try writeFixture(tmp.dir, "external/GUIDE.md", "linked rules\n");
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.symLink(io, "../external/GUIDE.md", "sub/AGENTS.md", .{});
    const sub = try std.fs.path.join(allocator, &.{ root, "sub" });
    defer allocator.free(sub);
    const target = try std.fs.path.join(allocator, &.{ root, "external", "GUIDE.md" });
    defer allocator.free(target);
    const files = try chain(allocator, io, sub);
    defer deinit(allocator, files);
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqualStrings(target, files[0].path);
    try expectBytes(files[0], sub, "linked rules\n");
}

test "agents md chain stops at a nested repository root" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try skills.fixturePath(allocator, tmp.dir);
    defer allocator.free(root);
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    try writeFixture(tmp.dir, "AGENTS.md", "outer rules\n");
    try writeFixture(tmp.dir, "inner/.git/HEAD", "ref: refs/heads/main\n");
    try writeFixture(tmp.dir, "inner/AGENTS.md", "inner rules\n");
    try tmp.dir.createDirPath(io, "inner/work");
    const inner = try std.fs.path.join(allocator, &.{ root, "inner" });
    defer allocator.free(inner);
    const workspace = try std.fs.path.join(allocator, &.{ root, "inner", "work" });
    defer allocator.free(workspace);
    const files = try chain(allocator, io, workspace);
    defer deinit(allocator, files);
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try expectBytes(files[0], inner, "inner rules\n");
}

test "agents md render wraps a file in Codex's wording and names a file it did not load" {
    const allocator = std.testing.allocator;
    const loaded = try render(allocator, .{ .path = "/repo/AGENTS.md", .directory = "/repo", .text = .{ .bytes = "Run the tests." } });
    defer allocator.free(loaded);
    try std.testing.expectEqualStrings("# AGENTS.md instructions for /repo\n\n<INSTRUCTIONS>\nRun the tests.\n</INSTRUCTIONS>", loaded);
    const large = try render(allocator, .{ .path = "/repo/AGENTS.md", .directory = "/repo", .text = .{ .too_large = 70000 } });
    defer allocator.free(large);
    try std.testing.expect(std.mem.indexOf(u8, large, "70000") != null);
}
