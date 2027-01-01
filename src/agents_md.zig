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

pub const Limits = struct {
    bytes: usize = std.math.maxInt(usize),
    deadline: ?std.Io.Clock.Timestamp = null,

    fn charge(limits: Limits, used: *usize, size: usize) bool {
        if (used.* != 0 and size > limits.bytes -| used.*) return false;
        used.* += size;
        return true;
    }

    fn reached(limits: Limits, io: std.Io, bytes: usize) bool {
        if (bytes >= limits.bytes) return true;
        const deadline = limits.deadline orelse return false;
        return std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds >= deadline.raw.nanoseconds;
    }
};

const door_bytes = store.AgentsMdCandidate.door_bytes;

pub fn bashLimits(io: std.Io) Limits {
    return .{ .bytes = door_bytes, .deadline = std.Io.Clock.Timestamp.now(io, .awake).addDuration(.{ .raw = .fromMilliseconds(100), .clock = .awake }) };
}

pub fn changed(arena: Allocator, scratch_allocator: Allocator, io: std.Io, database: *store.Store, session: []const u8) !?[]const store.AgentsMdCandidate {
    const latest = database.readAgentsMdLatest(arena, session) catch |err| switch (err) {
        error.SessionNotFound => return null,
        else => return err,
    };
    return try changedSince(arena, scratch_allocator, io, latest);
}

pub fn changedSince(arena: Allocator, scratch_allocator: Allocator, io: std.Io, latest: []const store.AgentsMdLatest) ![]const store.AgentsMdCandidate {
    const limits: Limits = .{ .bytes = door_bytes };
    var scratch: std.heap.ArenaAllocator = .init(scratch_allocator);
    defer scratch.deinit();
    var found: std.ArrayList(store.AgentsMdCandidate) = .empty;
    var bytes: usize = 0;
    for (latest) |capture| {
        if (found.items.len > 0 and limits.reached(io, bytes)) break;
        _ = scratch.reset(.retain_capacity);
        const text = try reread(scratch.allocator(), io, capture.directory) orelse continue;
        if (capture.holds(text)) continue;
        if (!limits.charge(&bytes, text.len)) break;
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

const query_batch = 256;

pub fn hasGoverningFile(arena: Allocator, io: std.Io, paths: []const []const u8) !bool {
    for (try governingDirectories(arena, io, paths)) |directory| {
        if (try holdsFile(io, directory)) return true;
    }
    return false;
}

pub fn unshown(arena: Allocator, io: std.Io, database: *store.Store, session: []const u8, places: ?[]const []const u8, limits: Limits) !?[]const store.AgentsMdCandidate {
    const paths = places orelse paths: {
        const query = try arena.create(store.Store.AgentsMdQuery);
        query.* = .{};
        database.readAgentsMd(session, query) catch |err| switch (err) {
            error.SessionNotFound => return null,
            else => return err,
        };
        break :paths &.{try arena.dupe(u8, query.workspace.slice())};
    };
    var files = Unshown.init(arena);
    defer files.discovery.deinit();
    _ = try files.prepare(io, paths, limits) orelse return &.{};
    return files.collect(database, session) catch |err| switch (err) {
        error.SessionNotFound => return null,
        else => return err,
    };
}

pub const Unshown = struct {
    allocator: Allocator,
    discovery: std.heap.ArenaAllocator,
    offset: usize = 0,
    query: *store.Store.AgentsMdQuery = undefined,
    directories: []const []const u8 = &.{},
    io: std.Io = undefined,
    byte_limit: usize = undefined,
    remaining: ?std.Io.Clock.Duration = null,
    reached: store.ReachedAgentsMd = .{ .selected = &.{} },

    pub fn init(allocator: Allocator) Unshown {
        return .{ .allocator = allocator, .discovery = .init(allocator) };
    }

    pub fn deinit(self: *Unshown) void {
        self.discovery.deinit();
        if (self.reached == .selected) {
            const files = self.reached.selected;
            freeFiles(self.allocator, files, files.len);
        }
    }

    pub fn prepare(self: *Unshown, io: std.Io, paths: []const []const u8, limits: Limits) !?*store.ReachedAgentsMd {
        defer if (self.reached == .selected) {
            _ = self.discovery.reset(.free_all);
        };
        const scratch = self.discovery.allocator();
        const directories = try directoriesWithFiles(scratch, io, paths);
        if (directories.len == 0) return null;
        const digests = try scratch.alloc([32]u8, directories.len);
        for (directories, digests) |directory, *digest| digest.* = store.agentsMdDigest(directory);
        self.directories = directories;
        self.io = io;
        self.byte_limit = limits.bytes;
        self.remaining = if (limits.deadline) |end| std.Io.Clock.Timestamp.now(io, .awake).durationTo(end) else null;
        self.reached = .{ .pending = .{
            .checks = .{ .directories = digests, .shown = try scratch.alloc(store.Store.AgentsMdCaptured, directories.len) },
            .read = load,
        } };
        return &self.reached;
    }

    pub const Step = union(enum) {
        query: *store.Store.AgentsMdQuery,
        files: []const store.AgentsMdCandidate,
    };

    pub fn next(self: *Unshown) !Step {
        if (self.reached == .pending) {
            if (self.reached.pending.checks.batch(self.offset, query_batch)) |batch| {
                if (self.offset == 0) self.query = try self.discovery.allocator().create(store.Store.AgentsMdQuery);
                self.query.* = .{ .directories = batch.directories, .captured = batch.shown };
                self.offset += batch.directories.len;
                return .{ .query = self.query };
            }
        }
        return .{ .files = try self.reached.files() };
    }

    pub fn collect(self: *Unshown, database: *store.Store, session: []const u8) ![]const store.AgentsMdCandidate {
        while (true) switch (try self.next()) {
            .query => |batch| try database.readAgentsMd(session, batch),
            .files => |files| return files,
        };
    }

    fn load(reached: *store.ReachedAgentsMd) Allocator.Error![]const store.AgentsMdCandidate {
        const self: *Unshown = @alignCast(@fieldParentPtr("reached", reached));
        defer _ = self.discovery.reset(.free_all);
        return readSelected(self.allocator, self.io, self.directories, self.reached.pending.checks.shown, .{
            .bytes = self.byte_limit,
            .deadline = if (self.remaining) |left| std.Io.Clock.Timestamp.now(self.io, .awake).addDuration(left) else null,
        });
    }
};

pub fn candidates(arena: Allocator, io: std.Io, paths: []const []const u8, limits: Limits) ![]const store.AgentsMdCandidate {
    return read(arena, io, try governingDirectories(arena, io, paths), limits);
}

fn governingDirectories(arena: Allocator, io: std.Io, paths: []const []const u8) ![]const []const u8 {
    var visited: std.StringHashMapUnmanaged(void) = .empty;
    var directories: std.ArrayList([]const u8) = .empty;
    for (paths) |path| {
        if (path.len == 0) continue;
        const chain_directories = chainDirectories(arena, io, path) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        for (chain_directories) |directory| {
            if ((try visited.getOrPut(arena, directory)).found_existing) continue;
            try directories.append(arena, directory);
        }
    }
    return directories.items;
}

pub fn directoriesWithFiles(arena: Allocator, io: std.Io, paths: []const []const u8) ![]const []const u8 {
    return withFiles(arena, io, try governingDirectories(arena, io, paths));
}

fn withFiles(arena: Allocator, io: std.Io, directories: []const []const u8) ![]const []const u8 {
    var kept: std.ArrayList([]const u8) = .empty;
    for (directories) |directory| {
        if (try holdsFile(io, directory)) try kept.append(arena, directory);
    }
    return kept.items;
}

fn holdsFile(io: std.Io, directory: []const u8) !bool {
    var path: [std.fs.max_path_bytes + file_name.len + 1]u8 = undefined;
    var scratch: std.heap.FixedBufferAllocator = .init(&path);
    const opened = openGoverning(scratch.allocator(), io, directory, .skip) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    } orelse return false;
    opened.file.close(io);
    return true;
}

pub fn read(arena: Allocator, io: std.Io, directories: []const []const u8, limits: Limits) ![]const store.AgentsMdCandidate {
    return readSelected(arena, io, directories, null, limits);
}

fn freeFiles(allocator: Allocator, files: []const store.AgentsMdCandidate, initialized: usize) void {
    for (files[0..initialized]) |file| {
        allocator.free(file.directory);
        allocator.free(file.text);
    }
    allocator.free(files);
}

fn readSelected(allocator: Allocator, io: std.Io, directories: []const []const u8, shown: ?[]const store.Store.AgentsMdCaptured, limits: Limits) ![]const store.AgentsMdCandidate {
    var found: std.ArrayList(store.AgentsMdCandidate) = .empty;
    errdefer freeFiles(allocator, found.allocatedSlice(), found.items.len);
    var bytes: usize = 0;
    var buffer: []u8 = &.{};
    defer allocator.free(buffer);
    for (directories, 0..) |directory, i| {
        if (shown) |checked| if (checked[i] != null) continue;
        if (found.items.len > 0 and limits.reached(io, bytes)) break;
        if (buffer.len == 0) buffer = try allocator.alloc(u8, 2 * max_file_bytes + 4 * std.fs.max_path_bytes + 512);
        var scratch: std.heap.FixedBufferAllocator = .init(buffer);
        const file = try governing(scratch.allocator(), io, directory) orelse continue;
        const text = try render(scratch.allocator(), file);
        if (!limits.charge(&bytes, text.len)) break;
        try found.ensureUnusedCapacity(allocator, 1);
        found.appendAssumeCapacity(.{ .directory = try allocator.dupe(u8, directory), .text = &.{} });
        found.items[found.items.len - 1].text = try allocator.dupe(u8, text);
    }
    return found.toOwnedSlice(allocator);
}

fn chainDirectories(arena: Allocator, io: std.Io, path: []const u8) ![]const []const u8 {
    var buffer: [2 * std.fs.max_path_bytes]u8 = undefined;
    var scratch: std.heap.FixedBufferAllocator = .init(&buffer);
    const canonical = try arena.dupe(u8, try repository.canonical(scratch.allocator(), io, path));
    const stat = try std.Io.Dir.cwd().statFile(io, canonical, .{});
    const directory = if (stat.kind == .directory) canonical else std.fs.path.dirname(canonical) orelse return &.{};
    return directoryChain(arena, io, directory, .skip);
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
    for (try chainDirectories(arena, io, directory)) |each| {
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

test "agents md candidates over touched paths: files count as their directory, shared roots once, missing skipped" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    try writeFixture(tmp.dir, "AGENTS.md", "root rules");
    try writeFixture(tmp.dir, "a/AGENTS.md", "a rules");
    try writeFixture(tmp.dir, "a/x.zig", "");
    try writeFixture(tmp.dir, "b/AGENTS.md", "b rules");
    try tmp.dir.createDirPath(io, "c");
    const root = try skills.fixturePath(arena, tmp.dir);
    const a = try std.fs.path.join(arena, &.{ root, "a" });
    const b = try std.fs.path.join(arena, &.{ root, "b" });
    const c = try std.fs.path.join(arena, &.{ root, "c" });
    const paths: []const []const u8 = &.{ try std.fs.path.join(arena, &.{ a, "x.zig" }), try std.fs.path.join(arena, &.{ root, "missing" }), b, a, c };

    const directories = try governingDirectories(arena, io, paths);
    try std.testing.expectEqual(@as(usize, 4), directories.len);
    for (directories, [_][]const u8{ root, a, b, c }) |directory, expected| try std.testing.expectEqualStrings(expected, directory);
    const all = try candidates(arena, io, paths, .{});
    try std.testing.expectEqual(@as(usize, 3), all.len);
    for (all, [_][]const u8{ root, a, b }) |candidate, directory| try std.testing.expectEqualStrings(directory, candidate.directory);
    try std.testing.expect(std.mem.startsWith(u8, all[0].text, "# AGENTS.md instructions for "));
}

test "agents md candidates resolve .. after a symlinked directory where Bash does, not lexically" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try writeFixture(tmp.dir, "w/.git/HEAD", "ref: refs/heads/main\n");
    try writeFixture(tmp.dir, "w/target/AGENTS.md", "lexical rules");
    try writeFixture(tmp.dir, "w/target/f", "");
    try writeFixture(tmp.dir, "other/.git/HEAD", "ref: refs/heads/main\n");
    try writeFixture(tmp.dir, "other/target/AGENTS.md", "real rules");
    try writeFixture(tmp.dir, "other/target/f", "");
    try tmp.dir.createDirPath(io, "other/sub");
    try tmp.dir.symLink(io, "../other/sub", "w/link", .{});
    const root = try skills.fixturePath(arena, tmp.dir);
    const place = try std.fs.path.join(arena, &.{ root, "w/link/../target/f" });
    const found = try candidates(arena, io, &.{place}, .{});
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ root, "other/target" }), found[0].directory);
}

test "agents md reads take the first unseen file, then stop between files at the byte limit or the deadline, leaving the rest for the next touch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    try writeFixture(tmp.dir, "AGENTS.md", "root rules");
    try writeFixture(tmp.dir, "sub/AGENTS.md", "sub rules");
    const root = try skills.fixturePath(arena, tmp.dir);
    const sub = try std.fs.path.join(arena, &.{ root, "sub" });
    const directories = try governingDirectories(arena, io, &.{sub});

    const first = try read(arena, io, directories, .{ .bytes = 1 });
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expectEqualStrings(root, first[0].directory);
    const rest = try read(arena, io, directories[1..], .{ .bytes = 1 });
    try std.testing.expectEqual(@as(usize, 1), rest.len);
    try std.testing.expectEqualStrings(sub, rest[0].directory);

    const passed = std.Io.Clock.Timestamp.now(io, .awake);
    const late = try read(arena, io, directories, .{ .deadline = passed });
    try std.testing.expectEqual(@as(usize, 1), late.len);
    try std.testing.expectEqualStrings(root, late[0].directory);
    try tmp.dir.createDirPath(io, "plain");
    const plain = try std.fs.path.join(arena, &.{ root, "plain" });
    const past_plain = try read(arena, io, &.{ plain, sub, root }, .{ .deadline = passed });
    try std.testing.expectEqual(@as(usize, 1), past_plain.len);
    try std.testing.expectEqualStrings(sub, past_plain[0].directory);
}

test "reached instructions release partial candidates on every allocation failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixture(tmp.dir, "AGENTS.md", "root");
    try writeFixture(tmp.dir, "sub/AGENTS.md", "child");
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const root = try skills.fixturePath(memory.allocator(), tmp.dir);
    const child = try std.fs.path.join(memory.allocator(), &.{ root, "sub" });
    const Check = struct {
        fn select(allocator: Allocator, directories: []const []const u8) !void {
            const files = try read(allocator, std.testing.io, directories, .{});
            defer freeFiles(allocator, files, files.len);
            try std.testing.expectEqual(2, files.len);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.select, .{@as([]const []const u8, &.{ root, child })});
}

test "reached instructions charge only unseen rendered bytes and freeze the selected files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var fixture: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer fixture.deinit();
    const arena = fixture.allocator();
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    const body = try arena.alloc(u8, max_file_bytes);
    @memset(body, 'r');
    var paths: [32][]const u8 = undefined;
    const root = try skills.fixturePath(arena, tmp.dir);
    for (&paths, 0..) |*path, i| {
        const name = try std.fmt.allocPrint(arena, "d{d}", .{i});
        try writeFixture(tmp.dir, try std.fs.path.join(arena, &.{ name, file_name }), body);
        path.* = try std.fs.path.join(arena, &.{ root, name });
    }
    const exact = 2 * (try render(arena, .{ .path = "", .directory = paths[0], .text = .{ .bytes = body } })).len;
    const Case = struct { shown: u32, limits: Limits = .{ .bytes = door_bytes }, expected: []const usize };
    for ([_]Case{
        .{ .shown = 0, .expected = &.{ 0, 1, 2 } },
        .{ .shown = 0xffffffff, .expected = &.{} },
        .{ .shown = 0x7fffffff, .expected = &.{31} },
        .{ .shown = 0b10101, .expected = &.{ 1, 3, 5 } },
        .{ .shown = 0b101, .limits = .{ .bytes = exact }, .expected = &.{ 1, 3 } },
        .{ .shown = 0b101, .limits = .{ .bytes = exact - 1 }, .expected = &.{1} },
        .{ .shown = 0b11, .limits = .{ .deadline = .now(io, .awake) }, .expected = &.{2} },
    }) |case| {
        var meter: skills.TestHighWaterAllocator = .{ .child = std.testing.allocator };
        var files = Unshown.init(meter.allocator());
        defer files.deinit();
        const reached = (try files.prepare(io, &paths, case.limits)).?;
        for (reached.pending.checks.shown, 0..) |*shown, i| {
            shown.* = if (case.shown & (@as(u32, 1) << @intCast(i)) != 0) .{ .captured = true } else null;
        }
        const found = try reached.files();
        try std.testing.expectEqual(case.expected.len, found.len);
        var retained: usize = found.len * @sizeOf(store.AgentsMdCandidate);
        for (case.expected, found) |index, file| {
            try std.testing.expectEqualStrings(paths[index], file.directory);
            try std.testing.expectEqualStrings(try render(arena, .{ .path = "", .directory = paths[index], .text = .{ .bytes = body } }), file.text);
            retained += file.directory.len + file.text.len;
        }
        try std.testing.expectEqual(retained, meter.live);
        try std.testing.expect(meter.peak < 2 * door_bytes);
    }
}

test "agents md unshown asks the Store about every directory holding a file that a door visits, past one batch, from either door" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    try writeFixture(tmp.dir, "AGENTS.md", "root rules");
    const levels = query_batch + 44;
    const deep_relative = try arena.alloc(u8, levels * 2 - 1);
    for (deep_relative, 0..) |*byte, index| byte.* = if (index % 2 == 0) 'd' else '/';
    var level: usize = 1;
    while (level <= levels) : (level += 1) try writeFixture(tmp.dir, try std.fs.path.join(arena, &.{ deep_relative[0 .. level * 2 - 1], "AGENTS.md" }), "rules");
    const root = try skills.fixturePath(arena, tmp.dir);
    const deep = try std.fs.path.join(arena, &.{ root, deep_relative });
    try std.testing.expectEqual(@as(usize, levels + 1), (try withFiles(arena, io, try governingDirectories(arena, io, &.{deep}))).len);

    var meter: skills.TestHighWaterAllocator = .{ .child = std.testing.allocator };
    var scan = Unshown.init(meter.allocator());
    defer scan.deinit();
    _ = try scan.prepare(io, &.{deep}, .{});
    const first = (try scan.next()).query;
    try std.testing.expectEqual(query_batch, first.directories.len);
    @memset(first.captured, .{ .captured = true });
    const last = (try scan.next()).query;
    try std.testing.expectEqual(levels + 1 - query_batch, last.directories.len);
    @memset(last.captured, .{ .captured = true });
    last.captured[last.directories.len - 1] = null;
    const selected = (try scan.next()).files;
    try std.testing.expectEqual(1, selected.len);
    try std.testing.expectEqualStrings(deep, selected[0].directory);
    try std.testing.expectEqual(@sizeOf(store.AgentsMdCandidate) + deep.len + selected[0].text.len, meter.live);

    var database: store.Store = undefined;
    try store.testingStoreWith(&.{ .engine = .sqlite }, &database, &tmp, io, .{});
    defer database.close() catch unreachable;
    var create = try store.testingCompleteConfiguration("agents-deep", "", deep, "model-a");
    const session = (try database.configure(&create, .{})).accepted.session;
    for ([_]?[]const []const u8{ &.{deep}, null }) |places| {
        const found = (try unshown(arena, io, &database, session.slice(), places, .{})).?;
        try std.testing.expectEqual(@as(usize, levels + 1), found.len);
        try std.testing.expectEqualStrings(root, found[0].directory);
        try std.testing.expectEqualStrings(deep, found[levels].directory);
    }
}

test "agents md unshown asks the Store nothing when no directory a door visits holds a file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    try writeFixture(tmp.dir, "src/AGENTS.md/kept", "a directory named AGENTS.md");
    const root = try skills.fixturePath(arena, tmp.dir);
    const src = try std.fs.path.join(arena, &.{ root, "src" });

    var database: store.Store = undefined;
    try store.testingStoreWith(&.{ .engine = .sqlite }, &database, &tmp, io, .{});
    defer database.close() catch unreachable;
    const found = (try unshown(arena, io, &database, "no-such-session", &.{src}, .{})).?;
    try std.testing.expectEqual(@as(usize, 0), found.len);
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
    const found = try candidates(arena, io, &.{ sub, gone }, .{});
    try std.testing.expectEqual(@as(usize, 3), found.len);
    try store.testing.submitTestMessageBound(&database, &tmp, "agents-changed-text", "agents-changed-message", session.slice(), "hello", .{ .agents_md = found });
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
    const found = try candidates(arena, io, &.{ sub, gone }, .{});
    try store.testing.submitTestMessageBound(&database, &tmp, "agents-unreadable-text", "agents-unreadable-message", session.slice(), "hello", .{ .agents_md = found });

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
    const found = try candidates(arena, io, &.{ sub, gone }, .{});
    try store.testing.submitTestMessageBound(&database, &tmp, "agents-restored-text", "agents-restored-message", session.slice(), "hello", .{ .agents_md = found });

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
    const found = try candidates(arena, io, &places, .{});
    try std.testing.expectEqual(places.len, found.len);
    try store.testing.submitTestMessageBound(&database, &tmp, "agents-scratch-text", "agents-scratch-message", session.slice(), "hello", .{ .agents_md = found });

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

test "agents md rendered byte boundary on touch and reload" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try writeFixture(tmp.dir, ".git/HEAD", "ref: refs/heads/main\n");
    const paths = [_][]const u8{ "AGENTS.md", "a/AGENTS.md", "a/b/AGENTS.md", "a/b/c/AGENTS.md", "a/b/c/d/AGENTS.md" };
    for (paths) |path| try writeFixture(tmp.dir, path, "");
    const workspace = try std.fs.path.join(arena, &.{ try skills.fixturePath(arena, tmp.dir), "a/b/c/d" });
    var database: store.Store = undefined;
    try store.testingStoreWith(&.{ .engine = .sqlite }, &database, &tmp, io, .{});
    defer database.close() catch unreachable;
    var create = try store.testingCompleteConfiguration("budget", "", workspace, "model-a");
    const session = (try database.configure(&create, .{})).accepted.session;
    const places = &[_][]const u8{workspace};
    const empty = (try unshown(arena, io, &database, session.slice(), null, .{})).?;
    try std.testing.expectEqual(paths.len, empty.len);
    const body = try arena.alloc(u8, max_file_bytes);
    @memset(body, 'a');
    const limits: Limits = .{ .bytes = bashLimits(io).bytes };
    const last = paths.len - 1;
    const tail = limits.bytes - 4 * 60 * 1024 - empty[last].text.len;
    for (paths[0..last], empty[0..last]) |path, entry| try writeFixture(tmp.dir, path, body[0 .. 60 * 1024 - entry.text.len]);
    try writeFixture(tmp.dir, paths[last], body[0..tail]);
    const exact = (try unshown(arena, io, &database, session.slice(), places, limits)).?;
    try std.testing.expectEqual(paths.len, exact.len);
    try writeFixture(tmp.dir, paths[last], body[0 .. tail + 1]);
    const touch = (try unshown(arena, io, &database, session.slice(), places, limits)).?;
    try std.testing.expectEqual(last, touch.len);
    const message = (try unshown(arena, io, &database, session.slice(), null, .{})).?;
    try std.testing.expectEqual(paths.len, message.len);
    try store.testing.submitTestMessageBound(&database, &tmp, "budget-text", "budget-message", session.slice(), "hello", .{ .agents_md = touch });
    const deferred = (try unshown(arena, io, &database, session.slice(), places, limits)).?;
    try std.testing.expectEqual(@as(usize, 1), deferred.len);
    try std.testing.expectEqualStrings(message[last].text, deferred[0].text);
    try store.testing.submitTestMessageBound(&database, &tmp, "tail-text", "tail-message", session.slice(), "again", .{ .agents_md = deferred });

    @memset(body, 'b');
    for (paths[0..last], empty[0..last]) |path, entry| try writeFixture(tmp.dir, path, body[0 .. 60 * 1024 - entry.text.len]);
    try writeFixture(tmp.dir, paths[last], body[0..tail]);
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
    try std.testing.expectEqual(message[last].text.len, retry[0].text.len);
}

fn expectedFile(arena: Allocator, directory: []const u8, body: []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ "# AGENTS.md instructions for ", directory, "\n\n<INSTRUCTIONS>\n", body, "\n</INSTRUCTIONS>\n" });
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
    try tmp.dir.deleteFile(io, "inner/rules");
    const captured = try candidates(arena, io, &.{sub}, .{});
    try std.testing.expectEqual(2, captured.len);
    try std.testing.expectEqualStrings(root, captured[0].directory);
    try std.testing.expectEqualStrings(sub, captured[1].directory);
}
