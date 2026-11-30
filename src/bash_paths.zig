const std = @import("std");
const Allocator = std.mem.Allocator;

/// Places past this are not read, so one command cannot make Rui load an unbounded number of AGENTS.md files.
pub const max_paths = 32;
/// The Host's Workspace limit: a longer path cannot name a Workspace directory.
const max_path_bytes = 4096;

const Quote = enum { none, single, double };

/// The places `command` names, absolute, in command order, each once, at most `max_paths`. No I/O.
/// Best effort: the lexer does not parse the shell, so a place that only an expansion produces is missed.
pub fn scan(allocator: Allocator, command: []const u8, workspace: []const u8, home: ?[]const u8) error{OutOfMemory}![]const []const u8 {
    var state: Scan = .{ .allocator = allocator, .workspace = workspace, .home = home };
    defer state.word.deinit(allocator);
    errdefer state.freePaths();
    var quote: Quote = .none;
    var index: usize = 0;
    while (index < command.len and state.paths.items.len < max_paths) {
        const byte = command[index];
        index += 1;
        if (quote == .single) {
            if (byte == '\'') quote = .none else try state.word.append(allocator, byte);
        } else if (byte == '\\') {
            if (index < command.len) {
                try state.word.append(allocator, command[index]);
                index += 1;
            }
        } else if (byte == '$' and index < command.len and command[index] == '(') {
            try state.endWord();
            index += 1;
            quote = .none;
        } else if (quote == .double) {
            if (byte == '"') quote = .none else try state.word.append(allocator, byte);
        } else switch (byte) {
            '\'' => quote = .single,
            '"' => quote = .double,
            ' ', '\t', '\n', '\r', ';', '&', '|', '(', ')', '<', '>', '`' => try state.endWord(),
            else => try state.word.append(allocator, byte),
        }
    }
    try state.endWord();
    return state.paths.toOwnedSlice(allocator);
}

/// Places kept in a fixed buffer, so a running command holds them from launch, which frees its text, to settlement,
/// without an allocation. A place that does not fit is dropped: loading is best effort.
pub const Places = struct {
    count: u8 = 0,
    ends: [max_paths]u16 = undefined,
    bytes: [capacity]u8 = undefined,

    pub const capacity = 8 * 1024;

    pub fn of(paths: []const []const u8) Places {
        var places: Places = .{};
        var used: usize = 0;
        for (paths[0..@min(paths.len, max_paths)]) |path| {
            if (path.len > capacity - used) continue;
            @memcpy(places.bytes[used..][0..path.len], path);
            used += path.len;
            places.ends[places.count] = @intCast(used);
            places.count += 1;
        }
        return places;
    }

    pub fn list(places: *const Places, out: *[max_paths][]const u8) []const []const u8 {
        var start: usize = 0;
        for (places.ends[0..places.count], out[0..places.count]) |end, *path| {
            path.* = places.bytes[start..end];
            start = end;
        }
        return out[0..places.count];
    }
};

/// The places found so far, and the word being lexed.
const Scan = struct {
    allocator: Allocator,
    workspace: []const u8,
    home: ?[]const u8,
    word: std.ArrayList(u8) = .empty,
    paths: std.ArrayList([]const u8) = .empty,

    fn freePaths(self: *Scan) void {
        for (self.paths.items) |path| self.allocator.free(path);
        self.paths.deinit(self.allocator);
    }

    /// Keeps the lexed word if it names a new place, then empties the word.
    fn endWord(self: *Scan) Allocator.Error!void {
        defer self.word.clearRetainingCapacity();
        if (self.paths.items.len == max_paths) return;
        const text = afterLastEquals(self.word.items);
        if (!namesPlace(text)) return;
        const path = (try self.resolve(text)) orelse return;
        if (path.len > max_path_bytes or isKnown(self.paths.items, path)) {
            self.allocator.free(path);
            return;
        }
        errdefer self.allocator.free(path);
        try self.paths.append(self.allocator, path);
    }

    /// Null when the word names a home directory this scan does not have.
    fn resolve(self: *Scan, text: []const u8) Allocator.Error!?[]u8 {
        if (text[0] == '/') return try std.fs.path.resolvePosix(self.allocator, &.{text});
        if (text[0] != '~') return try std.fs.path.resolvePosix(self.allocator, &.{ self.workspace, text });
        const home = self.home orelse return null;
        if (text.len == 1) return try std.fs.path.resolvePosix(self.allocator, &.{home});
        if (text[1] != '/') return null;
        return try std.fs.path.resolvePosix(self.allocator, &.{ home, text[2..] });
    }
};

/// `--flag=path` and `NAME=path` both name the place after the last `=`.
fn afterLastEquals(word: []const u8) []const u8 {
    const at = std.mem.lastIndexOfScalar(u8, word, '=') orelse return word;
    return word[at + 1 ..];
}

/// Variables, globs and URLs name no fixed place until the shell runs, so they are dropped.
fn namesPlace(text: []const u8) bool {
    if (text.len == 0) return false;
    if (std.mem.indexOfAny(u8, text, "$*?[{") != null) return false;
    if (std.mem.indexOf(u8, text, "://") != null) return false;
    return std.mem.indexOfScalar(u8, text, '/') != null or text[0] == '~' or text[0] == '.';
}

fn isKnown(paths: []const []const u8, path: []const u8) bool {
    for (paths) |known| if (std.mem.eql(u8, known, path)) return true;
    return false;
}

const Row = struct { command: []const u8, expected: []const []const u8 };

const rows = [_]Row{
    .{ .command = "cat src/x.zig", .expected = &.{"/w/src/x.zig"} },
    .{ .command = "cd ~/code/rui && zig build", .expected = &.{"/h/code/rui"} },
    .{ .command = "ls ../other", .expected = &.{"/other"} },
    .{ .command = ".", .expected = &.{"/w"} },
    .{ .command = "..", .expected = &.{"/"} },
    .{ .command = "./x", .expected = &.{"/w/x"} },
    .{ .command = ".gitignore", .expected = &.{"/w/.gitignore"} },
    .{ .command = "/etc/hosts", .expected = &.{"/etc/hosts"} },
    .{ .command = "~", .expected = &.{"/h"} },
    .{ .command = "~/", .expected = &.{"/h"} },
    .{ .command = "~user/x", .expected = &.{} },
    .{ .command = "cat 'a b/c'", .expected = &.{"/w/a b/c"} },
    .{ .command = "cat \"a b/c\"", .expected = &.{"/w/a b/c"} },
    .{ .command = "cat \"it's/x\"", .expected = &.{"/w/it's/x"} },
    .{ .command = "cat \"x\\\"y/z\"", .expected = &.{"/w/x\"y/z"} },
    .{ .command = "echo \"$(cat a/b)\"", .expected = &.{"/w/a/b"} },
    .{ .command = "cat 'a/b c", .expected = &.{"/w/a/b c"} },
    .{ .command = "cat a\\ b/c", .expected = &.{"/w/a b/c"} },
    .{ .command = "cmd 2>/dev/null", .expected = &.{"/dev/null"} },
    .{ .command = "cat <in/x >out/y", .expected = &.{ "/w/in/x", "/w/out/y" } },
    .{ .command = "cat a/b|grep x;ls c/d&&cd e/f", .expected = &.{ "/w/a/b", "/w/c/d", "/w/e/f" } },
    .{ .command = "cat a/b\nls c/d", .expected = &.{ "/w/a/b", "/w/c/d" } },
    .{ .command = "$(cat a/b)", .expected = &.{"/w/a/b"} },
    .{ .command = "a/b$(cat c/d)", .expected = &.{ "/w/a/b", "/w/c/d" } },
    .{ .command = "`cat a/b`", .expected = &.{"/w/a/b"} },
    .{ .command = "cat $HOME/x", .expected = &.{} },
    .{ .command = "cat ${D}/x", .expected = &.{} },
    .{ .command = "ls *.zig", .expected = &.{} },
    .{ .command = "ls src/*.zig", .expected = &.{} },
    .{ .command = "ls a?/b", .expected = &.{} },
    .{ .command = "ls {a,b}/x", .expected = &.{} },
    .{ .command = "ls 'a*/b'", .expected = &.{} },
    .{ .command = "cargo build --manifest-path=a/Cargo.toml", .expected = &.{"/w/a/Cargo.toml"} },
    .{ .command = "X=src/y cmd", .expected = &.{"/w/src/y"} },
    .{ .command = "curl https://example.com/a", .expected = &.{} },
    .{ .command = "cat a/b a/b ./a/b", .expected = &.{"/w/a/b"} },
    .{ .command = "", .expected = &.{} },
    .{ .command = "git status", .expected = &.{} },
    .{ .command = "echo hi", .expected = &.{} },
};

test "bash path scan over its whole domain" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (rows) |row| {
        const paths = try scan(arena.allocator(), row.command, "/w", "/h");
        std.testing.expectEqualDeep(row.expected, paths) catch |err| {
            std.debug.print("command: {s}\n", .{row.command});
            return err;
        };
    }
}

test "bash path scan drops every ~ word when there is no home" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const expected: []const []const u8 = &.{"/w/z"};
    const paths = try scan(arena.allocator(), "cat ~/x ~ ~user/y ./z", "/w", null);
    try std.testing.expectEqualDeep(expected, paths);
}

test "bash path scan keeps the first 32 distinct places" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var names: [max_paths + 1][]const u8 = undefined;
    var expected: [max_paths][]const u8 = undefined;
    for (&names, 0..) |*name, i| name.* = try std.fmt.allocPrint(a, "d{d}/x", .{i});
    for (&expected, 0..) |*path, i| path.* = try std.fmt.allocPrint(a, "/w/d{d}/x", .{i});
    const command = try std.mem.join(a, " ", &names);
    const paths = try scan(a, command, "/w", "/h");
    try std.testing.expectEqualDeep(@as([]const []const u8, &expected), paths);
}

test "bash path scan drops a place longer than 4096 bytes and keeps one of exactly 4096" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b = try a.alloc(u8, 4092);
    @memset(b, 'b');
    const command = try std.fmt.allocPrint(a, "cat a/{s} a/{s}", .{ b, b[0..4091] });
    const expected_path = try std.fmt.allocPrint(a, "/w/a/{s}", .{b[0..4091]});
    const expected: []const []const u8 = &.{expected_path};
    const paths = try scan(a, command, "/w", "/h");
    try std.testing.expectEqualDeep(expected, paths);
}

test "bash path places keep what fits in their buffer, in order" {
    const long: [Places.capacity - 5]u8 = @splat('a');
    const places: Places = .of(&.{ "/one", &long, "/two", "/" });
    var out: [max_paths][]const u8 = undefined;
    const kept = places.list(&out);
    try std.testing.expectEqual(@as(usize, 3), kept.len);
    try std.testing.expectEqualStrings("/one", kept[0]);
    try std.testing.expectEqualStrings(&long, kept[1]);
    try std.testing.expectEqualStrings("/", kept[2]);
}
