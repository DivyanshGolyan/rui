const std = @import("std");
const repository = @import("repository.zig");
const Allocator = std.mem.Allocator;

const file_name = "AGENTS.md";
pub const max_file_bytes = 64 * 1024;

const Text = union(enum) {
    bytes: []const u8,
    too_large: u64,
    invalid_utf8: u64,
};

const File = struct {
    path: []const u8,
    directory: []const u8,
    text: Text,
};

pub fn guidance(arena: Allocator, io: std.Io, directory: []const u8, limit: usize) ![]const u8 {
    const root = try repository.root(arena, io, directory);
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    var result: std.ArrayList(u8) = .empty;
    var remaining = limit;
    var current = root;
    while (true) {
        if (try readGoverning(scratch.allocator(), io, current)) |loaded| {
            if (remaining != 0) {
                const text = try render(scratch.allocator(), loaded);
                const bytes = text.len + 1;
                if (bytes <= remaining) {
                    try result.appendSlice(arena, text);
                    try result.append(arena, '\n');
                }
                remaining -|= bytes;
            }
        }
        if (current.len == directory.len) break;
        if (!scratch.reset(.retain_capacity)) return error.OutOfMemory;
        const start = current.len + @intFromBool(current[current.len - 1] != std.fs.path.sep);
        current = directory[0 .. std.mem.indexOfScalarPos(u8, directory, start, std.fs.path.sep) orelse directory.len];
    }
    return result.items;
}

fn render(allocator: Allocator, file: File) ![]const u8 {
    return switch (file.text) {
        .bytes => |bytes| std.mem.concat(allocator, u8, &.{ "# AGENTS.md instructions for ", file.directory, "\n\n<INSTRUCTIONS>\n", bytes, "\n</INSTRUCTIONS>" }),
        .too_large => |size| std.fmt.allocPrint(allocator, "# AGENTS.md instructions for {s}\n\n<INSTRUCTIONS>\nRui did not load {s}: it is {d} bytes, over the {d} byte limit. Read it with Bash before working in {s}.\n</INSTRUCTIONS>", .{ file.directory, file.path, size, max_file_bytes, file.directory }),
        .invalid_utf8 => |size| std.fmt.allocPrint(allocator, "# AGENTS.md instructions for {s}\n\n<INSTRUCTIONS>\nRui did not load {s}: its {d} bytes are not UTF-8 text. Read it with Bash before working in {s}.\n</INSTRUCTIONS>", .{ file.directory, file.path, size, file.directory }),
    };
}

fn readGoverning(arena: Allocator, io: std.Io, directory: []const u8) !?File {
    const file_path = try std.fs.path.join(arena, &.{ directory, file_name });
    const fd = std.posix.openat(std.posix.AT.FDCWD, file_path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0) catch |err| switch (err) {
        error.FileNotFound => {
            try repository.confirmAbsent(io, file_path);
            return null;
        },
        else => return err,
    };
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return null;
    return .{
        .path = try repository.canonical(arena, io, file_path),
        .directory = directory,
        .text = try readText(arena, io, file, stat.size),
    };
}

fn readText(allocator: Allocator, io: std.Io, file: std.Io.File, size: u64) !Text {
    if (size > max_file_bytes) return .{ .too_large = size };
    const bytes = try allocator.alloc(u8, @intCast(size));
    if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.FileChanged;
    var extra: [1]u8 = undefined;
    if (try file.readPositional(io, &.{&extra}, size) != 0) return error.FileChanged;
    if (!std.unicode.utf8ValidateSlice(bytes)) return .{ .invalid_utf8 = size };
    return .{ .bytes = bytes };
}

fn fixturePath(allocator: Allocator, dir: std.Io.Dir) ![]const u8 {
    const buffer = try allocator.alloc(u8, std.fs.max_path_bytes);
    defer allocator.free(buffer);
    const length = try dir.realPath(std.testing.io, buffer);
    return allocator.dupe(u8, buffer[0..length]);
}

fn writeFixture(dir: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
    const io = std.testing.io;
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
    try dir.writeFile(io, .{ .sub_path = path, .data = bytes });
}

fn expectedFile(arena: Allocator, directory: []const u8, body: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ "# AGENTS.md instructions for ", directory, "\n\n<INSTRUCTIONS>\n", body, "\n</INSTRUCTIONS>\n" });
}

test "agents md chain returns repository root first down to the workspace" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try fixturePath(allocator, tmp.dir);
    defer allocator.free(root);
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    try writeFixture(tmp.dir, "AGENTS.md", "root rules\n");
    try writeFixture(tmp.dir, "sub/AGENTS.md", "sub rules\n");
    try tmp.dir.createDirPath(io, "sub/deeper/workspace");
    const workspace = try std.fs.path.join(allocator, &.{ root, "sub", "deeper", "workspace" });
    defer allocator.free(workspace);
    var memory: std.heap.ArenaAllocator = .init(allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const actual = try guidance(arena, io, workspace, 256 * 1024);
    const sub = try std.fs.path.join(arena, &.{ root, "sub" });
    const first = try expectedFile(arena, root, "root rules\n");
    const second = try expectedFile(arena, sub, "sub rules\n");
    try std.testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ first, second }), actual);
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
    const root = try fixturePath(allocator, dir);
    defer allocator.free(root);
    const workspace = try std.fs.path.join(allocator, &.{ root, "workspace" });
    defer allocator.free(workspace);
    if (!std.mem.eql(u8, workspace, try repository.root(allocator, io, workspace))) return error.SkipZigTest;
    try writeFixture(dir, "AGENTS.md", "ancestor rules\n");
    try writeFixture(dir, "workspace/AGENTS.md", "workspace rules\n");
    var memory: std.heap.ArenaAllocator = .init(allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const actual = try guidance(arena, io, workspace, 256 * 1024);
    try std.testing.expectEqualStrings(try expectedFile(arena, workspace, "workspace rules\n"), actual);
}

test "agents md chain treats a .git file as the repository root" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try fixturePath(allocator, tmp.dir);
    defer allocator.free(root);
    try writeFixture(tmp.dir, ".git", "gitdir: /elsewhere/worktrees/rui\n");
    try writeFixture(tmp.dir, "AGENTS.md", "root rules\n");
    try writeFixture(tmp.dir, "sub/AGENTS.md", "sub rules\n");
    const sub = try std.fs.path.join(allocator, &.{ root, "sub" });
    defer allocator.free(sub);
    var memory: std.heap.ArenaAllocator = .init(allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const actual = try guidance(arena, io, sub, 256 * 1024);
    const first = try expectedFile(arena, root, "root rules\n");
    const second = try expectedFile(arena, sub, "sub rules\n");
    try std.testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ first, second }), actual);
}

test "agents md chain reports files over the size limit by size instead of bytes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try fixturePath(allocator, tmp.dir);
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
    var memory: std.heap.ArenaAllocator = .init(allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const actual = try guidance(arena, io, sub, 256 * 1024);
    const warning = try std.fmt.allocPrint(arena, "Rui did not load {s}/AGENTS.md: it is 65537 bytes, over the 65536 byte limit. Read it with Bash before working in {s}.", .{ root, root });
    const first = try expectedFile(arena, root, warning);
    const second = try expectedFile(arena, sub, at_limit);
    try std.testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ first, second }), actual);
}

test "agents md chain reports invalid UTF-8 by size instead of bytes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try fixturePath(allocator, tmp.dir);
    defer allocator.free(root);
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    const invalid = "bad \xff\n";
    try writeFixture(tmp.dir, "AGENTS.md", invalid);
    var memory: std.heap.ArenaAllocator = .init(allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const actual = try guidance(arena, io, root, 256 * 1024);
    const warning = try std.fmt.allocPrint(arena, "Rui did not load {s}/AGENTS.md: its {d} bytes are not UTF-8 text. Read it with Bash before working in {s}.", .{ root, invalid.len, root });
    try std.testing.expectEqualStrings(try expectedFile(arena, root, warning), actual);
}

test "agents md chain skips a directory named AGENTS.md" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try fixturePath(allocator, tmp.dir);
    defer allocator.free(root);
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    try tmp.dir.createDirPath(io, "AGENTS.md");
    try writeFixture(tmp.dir, "sub/AGENTS.md", "sub rules\n");
    const sub = try std.fs.path.join(allocator, &.{ root, "sub" });
    defer allocator.free(sub);
    var memory: std.heap.ArenaAllocator = .init(allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const actual = try guidance(arena, io, sub, 256 * 1024);
    try std.testing.expectEqualStrings(try expectedFile(arena, sub, "sub rules\n"), actual);
}

test "agents md chain reports a symlinked file at its canonical target path" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try fixturePath(allocator, tmp.dir);
    defer allocator.free(root);
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    try writeFixture(tmp.dir, "external/GUIDE.md", "linked rules\n");
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.symLink(io, "../external/GUIDE.md", "sub/AGENTS.md", .{});
    const sub = try std.fs.path.join(allocator, &.{ root, "sub" });
    defer allocator.free(sub);
    const target = try std.fs.path.join(allocator, &.{ root, "external", "GUIDE.md" });
    defer allocator.free(target);
    var memory: std.heap.ArenaAllocator = .init(allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const actual = try guidance(arena, io, sub, 256 * 1024);
    try std.testing.expectEqualStrings(try expectedFile(arena, sub, "linked rules\n"), actual);
    try writeFixture(tmp.dir, "external/GUIDE.md", "\xff");
    const warning = try guidance(arena, io, sub, 4096);
    try std.testing.expect(std.mem.indexOf(u8, warning, target) != null);
}

test "agents md chain stops at a nested repository root" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try fixturePath(allocator, tmp.dir);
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
    var memory: std.heap.ArenaAllocator = .init(allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const actual = try guidance(arena, io, workspace, 256 * 1024);
    try std.testing.expectEqualStrings(try expectedFile(arena, inner, "inner rules\n"), actual);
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

test "agents md guidance resolves .. after a symlinked directory where Bash does, not lexically" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try writeFixture(tmp.dir, "w/.git/HEAD", "ref: refs/heads/main\n");
    try writeFixture(tmp.dir, "w/target/AGENTS.md", "lexical rules");
    try writeFixture(tmp.dir, "other/.git/HEAD", "ref: refs/heads/main\n");
    try writeFixture(tmp.dir, "other/target/AGENTS.md", "real rules");
    try tmp.dir.createDirPath(io, "other/sub");
    try tmp.dir.symLink(io, "../other/sub", "w/link", .{});
    const root = try fixturePath(arena, tmp.dir);
    const place = try std.fs.path.join(arena, &.{ root, "w/link/../target" });
    const canonical = try repository.canonical(arena, io, place);
    const target = try std.fs.path.join(arena, &.{ root, "other/target" });
    try std.testing.expectEqualStrings(try expectedFile(arena, target, "real rules"), try guidance(arena, io, canonical, 4096));
}

test "agents md guidance charges complete files including their final newline" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = std.testing.io;
    const root = try fixturePath(arena, tmp.dir);
    const sub = try std.fs.path.join(arena, &.{ root, "sub" });
    try writeFixture(tmp.dir, ".git", "");
    try writeFixture(tmp.dir, "AGENTS.md", "first");
    try writeFixture(tmp.dir, "sub/AGENTS.md", "second");
    const first = try expectedFile(arena, root, "first");
    const second = try expectedFile(arena, sub, "second");
    const both = try std.mem.concat(arena, u8, &.{ first, second });
    try std.testing.expectEqualStrings(both, try guidance(arena, io, sub, both.len));
    try std.testing.expectEqualStrings(first, try guidance(arena, io, sub, both.len - 1));
    try std.testing.expectEqualStrings(first, try guidance(arena, io, sub, first.len));
    try std.testing.expectEqualStrings("", try guidance(arena, io, sub, first.len - 1));
    try writeFixture(tmp.dir, "sub/AGENTS.md", "edited");
    const edited = try expectedFile(arena, sub, "edited");
    try std.testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ first, edited }), try guidance(arena, io, sub, both.len));

    try tmp.dir.deleteFile(io, "sub/AGENTS.md");
    try tmp.dir.symLink(io, "missing", "sub/AGENTS.md", .{});
    for ([_]usize{ 0, first.len - 1, first.len }) |limit| {
        try std.testing.expectError(error.FileNotFound, guidance(arena, io, sub, limit));
    }
}

test "agents md lookup failures are not missing files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = std.testing.io;
    const root = try fixturePath(arena, tmp.dir);
    try tmp.dir.symLink(io, "missing", ".git", .{});
    try std.testing.expectError(error.FileNotFound, guidance(arena, io, root, 4096));
    try tmp.dir.deleteFile(io, ".git");
    try tmp.dir.symLink(io, ".git", ".git", .{});
    try std.testing.expectError(error.SymLinkLoop, guidance(arena, io, root, 4096));
    try tmp.dir.deleteFile(io, ".git");
    try writeFixture(tmp.dir, ".git", "");
    try tmp.dir.symLink(io, file_name, file_name, .{});
    try std.testing.expectError(error.SymLinkLoop, guidance(arena, io, root, 4096));
}

test "agents md guidance skips a symlink to a FIFO without a writer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = std.testing.io;
    const root = try fixturePath(arena, tmp.dir);
    try writeFixture(tmp.dir, ".git", "");
    try std.testing.expectEqual(@as(c_int, 0), @import("posix").mkfifoat(tmp.dir.handle, "fifo", 0o600));
    try tmp.dir.symLink(io, "fifo", "AGENTS.md", .{});
    try std.testing.expectEqualStrings("", try guidance(arena, io, root, 4096));
}

test "agents md reads the opened descriptor and rejects growth and shrinkage" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = std.testing.io;
    const original = "\xef\xbb\xbf雪\r\n";
    try writeFixture(tmp.dir, file_name, original);
    const file = try tmp.dir.openFile(io, file_name, .{});
    defer file.close(io);
    try tmp.dir.rename(file_name, tmp.dir, "saved", io);
    try writeFixture(tmp.dir, file_name, "other");
    try std.testing.expectEqualStrings(original, (try readText(arena, io, file, original.len)).bytes);
    try writeFixture(tmp.dir, "saved", original ++ "extra");
    try std.testing.expectError(error.FileChanged, readText(arena, io, file, original.len));
    try writeFixture(tmp.dir, "saved", "short");
    try std.testing.expectError(error.FileChanged, readText(arena, io, file, original.len));
    try writeFixture(tmp.dir, "saved", "");
    try std.testing.expectEqualStrings("", (try readText(arena, io, file, 0)).bytes);
}

test "agents md guidance propagates allocation failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixture(tmp.dir, ".git", "");
    try writeFixture(tmp.dir, file_name, "rules");
    const root = try fixturePath(std.testing.allocator, tmp.dir);
    defer std.testing.allocator.free(root);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(allocator: Allocator, directory: []const u8) !void {
            var memory: std.heap.ArenaAllocator = .init(allocator);
            defer memory.deinit();
            const text = try guidance(memory.allocator(), std.testing.io, directory, 4096);
            try std.testing.expect(text.len > 0);
        }
    }.check, .{root});
}
