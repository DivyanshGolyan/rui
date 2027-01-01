const std = @import("std");
const repository = @import("repository.zig");
const skills = @import("skills.zig");
const store = @import("store.zig");
const Allocator = std.mem.Allocator;

pub const file_name = "AGENTS.md";
pub const max_file_bytes = 64 * 1024;

pub const Text = union(enum) {
    bytes: []const u8,
    too_large: u64,
    invalid_utf8: u64,
    removed,
};

pub const File = struct {
    path: []const u8,
    directory: []const u8,
    text: Text,
};

pub fn changed(arena: Allocator, scratch_allocator: Allocator, io: std.Io, database: *store.Store, session: []const u8) !?[]const store.AgentsMdCandidate {
    const latest = database.readAgentsMdLatest(arena, session) catch |err| switch (err) {
        error.SessionNotFound => return null,
        else => return err,
    };
    return try changedSince(arena, scratch_allocator, io, latest);
}

pub fn changedSince(arena: Allocator, scratch_allocator: Allocator, io: std.Io, latest: []const store.AgentsMdLatest) ![]const store.AgentsMdCandidate {
    var scratch: std.heap.ArenaAllocator = .init(scratch_allocator);
    defer scratch.deinit();
    var found: std.ArrayList(store.AgentsMdCandidate) = .empty;
    var remaining: usize = store.AgentsMdCandidate.door_bytes;
    for (latest) |capture| {
        if (remaining == 0) break;
        _ = scratch.reset(.retain_capacity);
        const text = try reread(scratch.allocator(), io, capture.directory) orelse continue;
        if (capture.holds(text)) continue;
        if (found.items.len != 0 and text.len > remaining) break;
        remaining -|= text.len;
        try found.append(arena, .{ .directory = capture.directory, .text = try arena.dupe(u8, text) });
    }
    return found.items;
}

fn reread(arena: Allocator, io: std.Io, directory: []const u8) !?[]const u8 {
    const file = readGoverning(arena, io, directory, .skip) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.FileNotFound, error.NotDir => null,
        else => return null,
    } orelse File{ .path = try std.fs.path.join(arena, &.{ directory, file_name }), .directory = directory, .text = .removed };
    return try render(arena, file);
}

fn directoryChain(arena: Allocator, io: std.Io, directory: []const u8, missing: repository.Missing) ![]const []const u8 {
    const root = try repository.findRoot(arena, io, directory, missing);
    var directories: std.ArrayList([]const u8) = .empty;
    var cursor: ?[]const u8 = directory;
    while (cursor) |current| : (cursor = std.fs.path.dirname(current)) {
        try directories.append(arena, current);
        if (std.mem.eql(u8, current, root)) break;
    }
    std.mem.reverse([]const u8, directories.items);
    return directories.items;
}

pub fn guidance(arena: Allocator, io: std.Io, directory: []const u8, limit: usize) ![]const u8 {
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    var result: std.ArrayList(u8) = .empty;
    var remaining = limit;
    for (try directoryChain(arena, io, directory, .verify)) |current| {
        if (!scratch.reset(.retain_capacity)) return error.OutOfMemory;
        const loaded = readGoverning(scratch.allocator(), io, current, .verify) catch |err| switch (err) {
            error.SkillFileChanged => return error.FileChanged,
            else => return err,
        } orelse continue;
        if (remaining == 0) continue;
        const text = try render(scratch.allocator(), loaded);
        if (text.len < remaining) {
            try result.appendSlice(arena, text);
            try result.append(arena, '\n');
        }
        remaining -|= text.len + 1;
    }
    return result.items;
}

pub fn render(allocator: Allocator, file: File) ![]const u8 {
    return switch (file.text) {
        .bytes => |bytes| std.mem.concat(allocator, u8, &.{ "# AGENTS.md instructions for ", file.directory, "\n\n<INSTRUCTIONS>\n", bytes, "\n</INSTRUCTIONS>" }),
        .too_large => |size| std.fmt.allocPrint(allocator, "# AGENTS.md instructions for {s}\n\n<INSTRUCTIONS>\nRui did not load {s}: it is {d} bytes, over the {d} byte limit. Read it with Bash before working in {s}.\n</INSTRUCTIONS>", .{ file.directory, file.path, size, max_file_bytes, file.directory }),
        .invalid_utf8 => |size| std.fmt.allocPrint(allocator, "# AGENTS.md instructions for {s}\n\n<INSTRUCTIONS>\nRui did not load {s}: its {d} bytes are not UTF-8 text. Read it with Bash before working in {s}.\n</INSTRUCTIONS>", .{ file.directory, file.path, size, file.directory }),
        .removed => std.fmt.allocPrint(allocator, "# AGENTS.md instructions for {s}\n\n<INSTRUCTIONS>\n{s} was removed. Its earlier instructions for {s} no longer apply.\n</INSTRUCTIONS>", .{ file.directory, file.path, file.directory }),
    };
}

fn governing(arena: Allocator, io: std.Io, directory: []const u8) Allocator.Error!?File {
    return readGoverning(arena, io, directory, .skip) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

fn readGoverning(arena: Allocator, io: std.Io, directory: []const u8, missing: repository.Missing) !?File {
    const opened = try openGoverning(arena, io, directory, missing) orelse return null;
    defer opened.file.close(io);
    return .{ .path = try repository.canonical(arena, io, opened.path), .directory = directory, .text = try readText(arena, io, opened.file, opened.size) };
}

const Opened = struct { file: std.Io.File, path: []const u8, size: u64 };

fn openGoverning(arena: Allocator, io: std.Io, directory: []const u8, missing: repository.Missing) !?Opened {
    const file_path = try std.fs.path.join(arena, &.{ directory, file_name });
    const fd = std.posix.openat(std.posix.AT.FDCWD, file_path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0) catch |err| switch (err) {
        error.FileNotFound => {
            try missing.check(io, file_path);
            return null;
        },
        else => return err,
    };
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    errdefer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) {
        file.close(io);
        return null;
    }
    return .{ .file = file, .path = file_path, .size = stat.size };
}

fn readText(allocator: Allocator, io: std.Io, file: std.Io.File, size: u64) !Text {
    if (size > max_file_bytes) return .{ .too_large = size };
    const bytes = skills.readSkillBytes(allocator, io, file, @intCast(size), null) catch |err| switch (err) {
        error.InvalidUtf8 => return .{ .invalid_utf8 = size },
        else => |other| return other,
    };
    return .{ .bytes = bytes };
}

fn chain(arena: Allocator, io: std.Io, directory: []const u8) ![]const File {
    var files: std.ArrayList(File) = .empty;
    for (try directoryChain(arena, io, directory, .skip)) |each| {
        if (try governing(arena, io, each)) |file| try files.append(arena, file);
    }
    return files.items;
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
    var memory: std.heap.ArenaAllocator = .init(allocator);
    defer memory.deinit();
    const files = try chain(memory.allocator(), io, workspace);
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
    var memory: std.heap.ArenaAllocator = .init(allocator);
    defer memory.deinit();
    const files = try chain(memory.allocator(), io, workspace);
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
    var memory: std.heap.ArenaAllocator = .init(allocator);
    defer memory.deinit();
    const files = try chain(memory.allocator(), io, sub);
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
    var memory: std.heap.ArenaAllocator = .init(allocator);
    defer memory.deinit();
    const files = try chain(memory.allocator(), io, sub);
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
    var memory: std.heap.ArenaAllocator = .init(allocator);
    defer memory.deinit();
    const files = try chain(memory.allocator(), io, root);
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
    var memory: std.heap.ArenaAllocator = .init(allocator);
    defer memory.deinit();
    const files = try chain(memory.allocator(), io, sub);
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
    var memory: std.heap.ArenaAllocator = .init(allocator);
    defer memory.deinit();
    const files = try chain(memory.allocator(), io, sub);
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
    var memory: std.heap.ArenaAllocator = .init(allocator);
    defer memory.deinit();
    const files = try chain(memory.allocator(), io, workspace);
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

test "agents md guidance resolves .. after a symlinked directory" {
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
    const root = try skills.fixturePath(arena, tmp.dir);
    const place = try std.fs.path.join(arena, &.{ root, "w/link/../target" });
    const canonical = try repository.canonical(arena, io, place);
    const target = try std.fs.path.join(arena, &.{ root, "other/target" });
    try std.testing.expectEqualStrings(try expectedFile(arena, target, "real rules"), try guidance(arena, io, canonical, 4096));
}

test "agents md changed re-reads captured files: edited ones and removed ones come back, unchanged ones do not" {
    const wire_request = @import("wire_request.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    try writeFixture(tmp.dir, "AGENTS.md", "root rules");
    try writeFixture(tmp.dir, "sub/AGENTS.md", "sub rules");
    try writeFixture(tmp.dir, "gone/AGENTS.md", "gone rules");
    const root = try skills.fixturePath(arena, tmp.dir);
    const sub = try std.fs.path.join(arena, &.{ root, "sub" });
    const gone = try std.fs.path.join(arena, &.{ root, "gone" });

    var database: store.Store = undefined;
    try store.testingStoreWith(&.{ .engine = .sqlite }, &database, &tmp, io, .{});
    defer database.close() catch unreachable;
    var create = try store.testingCompleteConfiguration("agents-changed", "", root, "model-a");
    const session = (try database.configure(&create, .{})).accepted.session;
    try std.testing.expectEqual(@as(usize, 0), (try changed(arena, std.testing.allocator, io, &database, session.slice())).?.len);
    try store.testing.captureAgentsMd(&database, session.slice(), root, try expectedText(arena, root, "root rules"));
    try store.testing.captureAgentsMd(&database, session.slice(), sub, try expectedText(arena, sub, "sub rules"));
    try store.testing.captureAgentsMd(&database, session.slice(), gone, try expectedText(arena, gone, "gone rules"));
    try std.testing.expectEqual(@as(usize, 0), (try changed(arena, std.testing.allocator, io, &database, session.slice())).?.len);

    try writeFixture(tmp.dir, "sub/AGENTS.md", "sub rules, edited");
    try tmp.dir.deleteFile(io, "gone/AGENTS.md");
    const edits = (try changed(arena, std.testing.allocator, io, &database, session.slice())).?;
    try std.testing.expectEqual(@as(usize, 2), edits.len);
    try std.testing.expectEqualStrings(sub, edits[0].directory);
    try std.testing.expect(std.mem.indexOf(u8, edits[0].text, "sub rules, edited") != null);
    try std.testing.expectEqualStrings(gone, edits[1].directory);
    try std.testing.expect(std.mem.indexOf(u8, edits[1].text, "was removed. Its earlier instructions for ") != null);

    var reload: wire_request.ConfigureCommand = .{ .session = session, .reload_skills = true };
    try reload.key.set("agents-changed-reload");
    const capture: store.CapturedSkill = .{ .reload = .{ .catalog = .{ .entries = &.{} }, .agents_md = edits } };
    try std.testing.expect(try database.configureWithCapturedSkills(&reload, null, null, &capture, std.testing.allocator, .{}) == .accepted);
    try std.testing.expectEqual(@as(usize, 0), (try changed(arena, std.testing.allocator, io, &database, session.slice())).?.len);
    try std.testing.expectEqual(null, try changed(arena, std.testing.allocator, io, &database, "zzzzzz"));
}

test "agents md changed omits a captured file it cannot read and keeps the others" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    try writeFixture(tmp.dir, "sub/AGENTS.md", "sub rules");
    try writeFixture(tmp.dir, "gone/AGENTS.md", "gone rules");
    const root = try skills.fixturePath(arena, tmp.dir);
    const sub = try std.fs.path.join(arena, &.{ root, "sub" });
    const gone = try std.fs.path.join(arena, &.{ root, "gone" });

    var database: store.Store = undefined;
    try store.testingStoreWith(&.{ .engine = .sqlite }, &database, &tmp, io, .{});
    defer database.close() catch unreachable;
    var create = try store.testingCompleteConfiguration("agents-unreadable", "", root, "model-a");
    const session = (try database.configure(&create, .{})).accepted.session;
    try store.testing.captureAgentsMd(&database, session.slice(), sub, try expectedText(arena, sub, "sub rules"));
    try store.testing.captureAgentsMd(&database, session.slice(), gone, try expectedText(arena, gone, "gone rules"));

    // POSIX: a self-referential symlink fails to open with ELOOP.
    try tmp.dir.deleteFile(io, "sub/AGENTS.md");
    try tmp.dir.symLink(io, "AGENTS.md", "sub/AGENTS.md", .{});
    try tmp.dir.deleteFile(io, "gone/AGENTS.md");
    const edits = (try changed(arena, std.testing.allocator, io, &database, session.slice())).?;
    try std.testing.expectEqual(@as(usize, 1), edits.len);
    try std.testing.expectEqualStrings(gone, edits[0].directory);
    try std.testing.expect(std.mem.indexOf(u8, edits[0].text, "was removed. Its earlier instructions for ") != null);
}

test "agents md changed keeps an unreadable file's earlier text, so restoring that text leaves nothing to reload" {
    const wire_request = @import("wire_request.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    try writeFixture(tmp.dir, "sub/AGENTS.md", "sub rules");
    try writeFixture(tmp.dir, "gone/AGENTS.md", "gone rules");
    const root = try skills.fixturePath(arena, tmp.dir);
    const sub = try std.fs.path.join(arena, &.{ root, "sub" });
    const gone = try std.fs.path.join(arena, &.{ root, "gone" });

    var database: store.Store = undefined;
    try store.testingStoreWith(&.{ .engine = .sqlite }, &database, &tmp, io, .{});
    defer database.close() catch unreachable;
    var create = try store.testingCompleteConfiguration("agents-restored", "", root, "model-a");
    const session = (try database.configure(&create, .{})).accepted.session;
    try store.testing.captureAgentsMd(&database, session.slice(), sub, try expectedText(arena, sub, "sub rules"));
    try store.testing.captureAgentsMd(&database, session.slice(), gone, try expectedText(arena, gone, "gone rules"));

    try writeFixture(tmp.dir, "sub/AGENTS.md", "sub rules, edited");
    try tmp.dir.deleteFile(io, "gone/AGENTS.md");
    try tmp.dir.deleteFile(io, "sub/AGENTS.md");
    try tmp.dir.symLink(io, "AGENTS.md", "sub/AGENTS.md", .{});
    const edits = (try changed(arena, std.testing.allocator, io, &database, session.slice())).?;
    try std.testing.expectEqual(@as(usize, 1), edits.len);
    try std.testing.expectEqualStrings(gone, edits[0].directory);

    var reload: wire_request.ConfigureCommand = .{ .session = session, .reload_skills = true };
    try reload.key.set("agents-restored-reload");
    const capture: store.CapturedSkill = .{ .reload = .{ .catalog = .{ .entries = &.{} }, .agents_md = edits } };
    try std.testing.expect(try database.configureWithCapturedSkills(&reload, null, null, &capture, std.testing.allocator, .{}) == .accepted);

    try tmp.dir.deleteFile(io, "sub/AGENTS.md");
    try writeFixture(tmp.dir, "sub/AGENTS.md", "sub rules");
    try std.testing.expectEqual(@as(usize, 0), (try changed(arena, std.testing.allocator, io, &database, session.slice())).?.len);
}

test "agents md changed holds one file at a time and charges only changed files to the byte limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    const size = 48 * 1024;
    const body = try arena.alloc(u8, size);
    @memset(body, 'r');
    var places: [16][]const u8 = undefined;
    for (&places, 0..) |*place, index| {
        const name = try std.fmt.allocPrint(arena, "d{d}", .{index});
        try writeFixture(tmp.dir, try std.fs.path.join(arena, &.{ name, "AGENTS.md" }), body);
        place.* = try std.fs.path.join(arena, &.{ try skills.fixturePath(arena, tmp.dir), name });
    }
    var database: store.Store = undefined;
    try store.testingStoreWith(&.{ .engine = .sqlite }, &database, &tmp, io, .{});
    defer database.close() catch unreachable;
    var create = try store.testingCompleteConfiguration("agents-scratch", "", try skills.fixturePath(arena, tmp.dir), "model-a");
    const session = (try database.configure(&create, .{})).accepted.session;
    for (places) |directory| try store.testing.captureAgentsMd(&database, session.slice(), directory, try expectedText(arena, directory, body));

    var kept: skills.TestHighWaterAllocator = .{ .child = std.testing.allocator };
    var result: std.heap.ArenaAllocator = .init(kept.allocator());
    defer result.deinit();
    var scratch: skills.TestHighWaterAllocator = .{ .child = std.testing.allocator };
    try std.testing.expectEqual(@as(usize, 0), (try changed(result.allocator(), scratch.allocator(), io, &database, session.slice())).?.len);
    try std.testing.expect(scratch.peak < places.len * size / 2);
    try std.testing.expect(kept.peak < size);
    try std.testing.expectEqual(@as(usize, 0), scratch.live);

    try writeFixture(tmp.dir, "d14/AGENTS.md", "small edit");
    try writeFixture(tmp.dir, "d15/AGENTS.md", "another small edit");
    try std.testing.expectEqual(@as(usize, 2), (try changed(arena, std.testing.allocator, io, &database, session.slice())).?.len);
    @memset(body, 's');
    for (0..8) |index| try writeFixture(tmp.dir, try std.fmt.allocPrint(arena, "d{d}/AGENTS.md", .{index}), body);
    const edits = (try changed(arena, std.testing.allocator, io, &database, session.slice())).?;
    try std.testing.expect(edits.len > 1 and edits.len < 8);
}

test "agents md reload includes an exact fit and defers the first file over budget" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    const paths = [_][]const u8{ "AGENTS.md", "a/AGENTS.md", "a/b/AGENTS.md", "a/b/c/AGENTS.md", "a/b/c/d/AGENTS.md" };
    for (paths) |path| try writeFixture(tmp.dir, path, "");
    const root = try skills.fixturePath(arena, tmp.dir);
    const workspace = try std.fs.path.join(arena, &.{ root, "a/b/c/d" });
    var database: store.Store = undefined;
    try store.testingStoreWith(&.{ .engine = .sqlite }, &database, &tmp, io, .{});
    defer database.close() catch unreachable;
    var create = try store.testingCompleteConfiguration("budget", "", workspace, "model-a");
    const session = (try database.configure(&create, .{})).accepted.session;
    const body = try arena.alloc(u8, max_file_bytes);
    @memset(body, 'b');
    const last = paths.len - 1;
    const chunk = 60 * 1024;
    const tail = store.AgentsMdCandidate.door_bytes - last * chunk - (try expectedText(arena, workspace, "")).len;
    for (paths, 0..) |path, i| {
        const directory = if (std.fs.path.dirname(path)) |sub| try std.fs.path.join(arena, &.{ root, sub }) else root;
        try store.testing.captureAgentsMd(&database, session.slice(), directory, try expectedText(arena, directory, "old"));
        const size = if (i == last) tail else chunk - (try expectedText(arena, directory, "")).len;
        try writeFixture(tmp.dir, path, body[0..size]);
    }
    try std.testing.expectEqual(paths.len, (try changed(arena, std.testing.allocator, io, &database, session.slice())).?.len);
    try writeFixture(tmp.dir, paths[last], body[0 .. tail + 1]);
    const edits = (try changed(arena, std.testing.allocator, io, &database, session.slice())).?;
    try std.testing.expectEqual(last, edits.len);
    var reload: @import("wire_request.zig").ConfigureCommand = .{ .session = session, .reload_skills = true };
    try reload.key.set("budget-reload");
    const capture: store.CapturedSkill = .{ .reload = .{ .catalog = .{ .entries = &.{} }, .agents_md = edits } };
    try std.testing.expect(try database.configureWithCapturedSkills(&reload, null, null, &capture, std.testing.allocator, .{}) == .accepted);
    const retry = (try changed(arena, std.testing.allocator, io, &database, session.slice())).?;
    try std.testing.expectEqual(@as(usize, 1), retry.len);
    try std.testing.expectEqualStrings(workspace, retry[0].directory);
    try std.testing.expectEqualStrings(try expectedText(arena, workspace, body[0 .. tail + 1]), retry[0].text);
}

fn expectedText(arena: Allocator, directory: []const u8, body: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ "# AGENTS.md instructions for ", directory, "\n\n<INSTRUCTIONS>\n", body, "\n</INSTRUCTIONS>" });
}

fn expectedFile(arena: Allocator, directory: []const u8, body: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ try expectedText(arena, directory, body), "\n" });
}

test "agents md guidance charges complete files including their final newline" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = std.testing.io;
    const root = try skills.fixturePath(arena, tmp.dir);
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
    const root = try skills.fixturePath(arena, tmp.dir);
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
    const root = try skills.fixturePath(arena, tmp.dir);
    try writeFixture(tmp.dir, ".git", "");
    try std.testing.expectEqual(@as(c_int, 0), @import("posix").mkfifoat(tmp.dir.handle, "fifo", 0o600));
    try tmp.dir.symLink(io, "fifo", "AGENTS.md", .{});
    try std.testing.expectEqualStrings("", try guidance(arena, io, root, 4096));
}

test "agents md guidance propagates allocation failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixture(tmp.dir, ".git", "");
    try writeFixture(tmp.dir, file_name, "rules");
    const root = try skills.fixturePath(std.testing.allocator, tmp.dir);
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

test "agents md guidance follows valid links inside the nearest repository and reports invalid UTF-8" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = std.testing.io;
    const root = try skills.fixturePath(arena, tmp.dir);
    try writeFixture(tmp.dir, ".git", "");
    try writeFixture(tmp.dir, "AGENTS.md", "outer");
    try writeFixture(tmp.dir, "inner/marker", "");
    try tmp.dir.symLink(io, "marker", "inner/.git", .{});
    try writeFixture(tmp.dir, "inner/rules", "inner");
    try tmp.dir.symLink(io, "rules", "inner/AGENTS.md", .{});
    try writeFixture(tmp.dir, "inner/sub/AGENTS.md", "\xff");
    const inner = try std.fs.path.join(arena, &.{ root, "inner" });
    const sub = try std.fs.path.join(arena, &.{ inner, "sub" });
    const text = try guidance(arena, io, sub, 4096);
    try std.testing.expect(std.mem.startsWith(u8, text, try expectedFile(arena, inner, "inner")));
    try std.testing.expect(std.mem.indexOf(u8, text, "not UTF-8 text") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));

    try tmp.dir.deleteFile(io, "inner/marker");
    try std.testing.expectError(error.FileNotFound, guidance(arena, io, sub, 4096));
    try std.testing.expectEqualStrings(root, try repository.root(arena, io, sub));
    try tmp.dir.deleteFile(io, "inner/.git");
    try tmp.dir.deleteFile(io, "inner/rules");
    try std.testing.expectError(error.FileNotFound, guidance(arena, io, sub, 4096));
}
