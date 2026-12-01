//! The places a Bash command names, for the AGENTS.md files it reaches. Pure: no I/O, no allocation.
const std = @import("std");

/// Places past this are not read, so one command cannot make Rui load an unbounded number of AGENTS.md files.
pub const max_paths = 32;
/// The Host's Workspace limit: a longer path cannot name a Workspace directory.
const max_path_bytes = 4096;

/// The places a command names, kept in a fixed buffer with the scanner's scratch, so a running command holds them from
/// launch, which frees its text, to settlement, and the scan needs no stack. A place that does not fit is dropped:
/// loading is best effort.
pub const Places = struct {
    count: u8 = 0,
    used: u16 = 0,
    ends: [max_paths]u16 = undefined,
    bytes: [capacity]u8 = undefined,
    word: Word = undefined,
    resolved: Resolved = undefined,

    pub const capacity = 8 * 1024;

    /// Fills `places` with what `command` names: absolute, `.` components dropped and `..` kept for the filesystem, in
    /// command order, each once, at most `max_paths`. Words that contain `/` or start with `~` or `.` name places; a word's text after its last `=` counts
    /// (`--manifest-path=a/x`). Best effort: the lexer does not parse the shell, so variables, globs, URLs and words
    /// joined to a command substitution are dropped.
    pub fn scan(places: *Places, command: []const u8, workspace: []const u8, home: ?[]const u8) void {
        places.count = 0;
        places.used = 0;
        places.word = .{ .len = 0 };
        var quote: Quote = .none;
        var substitutions: Substitutions = .{};
        var index: usize = 0;
        while (index < command.len and places.count < max_paths) {
            const byte = command[index];
            index += 1;
            if (quote == .single) {
                if (byte == '\'') quote = .none else places.word.add(byte);
            } else if (byte == '\\') {
                if (index < command.len) {
                    places.word.add(command[index]);
                    index += 1;
                }
            } else if (substitutions.opener(command, index - 1)) |closer| {
                // The text before a substitution joins its output, so it names no fixed place.
                places.word = .{ .len = 0 };
                if (closer == ')') index += 1;
                substitutions.open(quote, closer);
                quote = .none;
            } else if (quote == .double) {
                if (byte == '"') quote = .none else places.word.add(byte);
            } else if (substitutions.closes(byte)) {
                places.keepWord(workspace, home);
                quote = substitutions.close();
                places.word.expanded = true;
            } else switch (byte) {
                '\'' => quote = .single,
                '"' => quote = .double,
                ' ', '\t', '\n', '\r', ';', '&', '|', '(', ')', '<', '>' => places.keepWord(workspace, home),
                else => places.word.add(byte),
            }
        }
        places.keepWord(workspace, home);
    }

    pub fn list(places: *const Places, out: *[max_paths][]const u8) []const []const u8 {
        var start: usize = 0;
        for (places.ends[0..places.count], out[0..places.count]) |end, *path| {
            path.* = places.bytes[start..end];
            start = end;
        }
        return out[0..places.count];
    }

    fn keepWord(places: *Places, workspace: []const u8, home: ?[]const u8) void {
        const word = &places.word;
        defer word.* = .{ .len = 0 };
        if (word.overflowed or word.expanded) return;
        const text = afterLastEquals(word.bytes[0..word.len]);
        if (places.count == max_paths or !namesPlace(text)) return;
        const path = places.resolved.of(text, workspace, home) orelse return;
        var start: usize = 0;
        for (places.ends[0..places.count]) |end| {
            if (std.mem.eql(u8, places.bytes[start..end], path)) return;
            start = end;
        }
        if (path.len > capacity - places.used) return;
        @memcpy(places.bytes[places.used..][0..path.len], path);
        places.used += @intCast(path.len);
        places.ends[places.count] = places.used;
        places.count += 1;
    }
};

/// Substitutions nested deeper than this lose their enclosing quote and closer, which only changes how far one word runs.
const max_nesting = 8;

const Quote = enum { none, single, double };

/// The open command substitutions, `$(…)` and `` `…` ``, innermost last: each keeps the quote it opened in, which its
/// closer restores, so a substitution's command is scanned in both forms, quoted or not.
const Substitutions = struct {
    depth: usize = 0,
    stack: [max_nesting]Open = undefined,

    const Open = struct { quote: Quote, closer: u8 };

    /// The closer of a substitution that opens at `command[at]`, or null. A backtick closes an open backtick
    /// substitution rather than opening one, as backticks nest only when escaped.
    fn opener(substitutions: *const Substitutions, command: []const u8, at: usize) ?u8 {
        if (command[at] == '`') return if (substitutions.closes('`')) null else '`';
        if (command[at] == '$' and at + 1 < command.len and command[at + 1] == '(') return ')';
        return null;
    }

    fn open(substitutions: *Substitutions, quote: Quote, closer: u8) void {
        if (substitutions.depth < max_nesting) substitutions.stack[substitutions.depth] = .{ .quote = quote, .closer = closer };
        substitutions.depth += 1;
    }

    fn closes(substitutions: *const Substitutions, byte: u8) bool {
        if (substitutions.depth == 0) return false;
        if (substitutions.depth > max_nesting) return byte == ')' or byte == '`';
        return substitutions.stack[substitutions.depth - 1].closer == byte;
    }

    /// Closes the innermost substitution and returns the quote it opened in.
    fn close(substitutions: *Substitutions) Quote {
        substitutions.depth -= 1;
        return if (substitutions.depth < max_nesting) substitutions.stack[substitutions.depth].quote else .none;
    }
};

/// The word being lexed. A word longer than any place is dropped whole, as is one joined to a substitution's output.
const Word = struct {
    bytes: [max_path_bytes]u8 = undefined,
    len: usize,
    overflowed: bool = false,
    expanded: bool = false,

    fn add(word: *Word, byte: u8) void {
        if (word.len == word.bytes.len) {
            word.overflowed = true;
            return;
        }
        word.bytes[word.len] = byte;
        word.len += 1;
    }
};

/// A word resolved against the Workspace or HOME and tidied without the filesystem: `.` and empty components go. `..`
/// stays for the filesystem to resolve, as a symlinked component before it changes which directory it names.
const Resolved = struct {
    bytes: [max_path_bytes]u8 = undefined,
    len: usize = 0,

    /// Null when the word names a home this scan does not have, or the path is longer than any place.
    fn of(resolved: *Resolved, text: []const u8, workspace: []const u8, home: ?[]const u8) ?[]const u8 {
        resolved.len = 0;
        if (text[0] == '/') return resolved.join("", text);
        if (text[0] != '~') return resolved.join(workspace, text);
        const base = home orelse return null;
        if (text.len == 1) return resolved.join(base, "");
        if (text[1] != '/') return null;
        return resolved.join(base, text[2..]);
    }

    fn join(resolved: *Resolved, base: []const u8, relative: []const u8) ?[]const u8 {
        for ([_][]const u8{ base, relative }) |part| {
            var components = std.mem.tokenizeScalar(u8, part, '/');
            while (components.next()) |component| {
                if (std.mem.eql(u8, component, ".")) continue;
                if (resolved.len + 1 + component.len > resolved.bytes.len) return null;
                resolved.bytes[resolved.len] = '/';
                @memcpy(resolved.bytes[resolved.len + 1 ..][0..component.len], component);
                resolved.len += 1 + component.len;
            }
        }
        if (resolved.len == 0) return "/";
        return resolved.bytes[0..resolved.len];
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

const Row = struct { command: []const u8, expected: []const []const u8 };

const rows = [_]Row{
    .{ .command = "cat src/x.zig", .expected = &.{"/w/src/x.zig"} },
    .{ .command = "cd ~/code/rui && zig build", .expected = &.{"/h/code/rui"} },
    .{ .command = "ls ../other", .expected = &.{"/w/../other"} },
    .{ .command = "cat link/../target/f /abs/x/../y", .expected = &.{ "/w/link/../target/f", "/abs/x/../y" } },
    .{ .command = ".", .expected = &.{"/w"} },
    .{ .command = "..", .expected = &.{"/w/.."} },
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
    .{ .command = "a/b$(cat c/d)", .expected = &.{"/w/c/d"} },
    .{ .command = "echo \"$(cat a/b)\"; cat c/d", .expected = &.{ "/w/a/b", "/w/c/d" } },
    .{ .command = "cat \"$(cat a/b)\"/suffix e/f", .expected = &.{ "/w/a/b", "/w/e/f" } },
    .{ .command = "echo \"$(cat \"$(ls x/y)\" 'p q/r')\" z/w", .expected = &.{ "/w/x/y", "/w/p q/r", "/w/z/w" } },
    .{ .command = "`cat a/b`", .expected = &.{"/w/a/b"} },
    .{ .command = "echo \"`cat a/b`\"", .expected = &.{"/w/a/b"} },
    .{ .command = "echo \"`cat a/b`\"; cat c/d", .expected = &.{ "/w/a/b", "/w/c/d" } },
    .{ .command = "cat \"`cat a/b`\"/suffix e/f", .expected = &.{ "/w/a/b", "/w/e/f" } },
    .{ .command = "cat `cat a/b`/suffix e/f", .expected = &.{ "/w/a/b", "/w/e/f" } },
    .{ .command = "x/y`cat a/b`", .expected = &.{"/w/a/b"} },
    .{ .command = "echo \"$(cat `ls a/b` c/d)\" e/f", .expected = &.{ "/w/a/b", "/w/c/d", "/w/e/f" } },
    .{ .command = "echo \"`cat \"p q/r\"`\" z/w", .expected = &.{ "/w/p q/r", "/w/z/w" } },
    .{ .command = "cat '`x`/y'", .expected = &.{"/w/`x`/y"} },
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

var scanned: Places = undefined;

fn scan(command: []const u8, workspace: []const u8, home: ?[]const u8) *const Places {
    scanned.scan(command, workspace, home);
    return &scanned;
}

fn expectPlaces(expected: []const []const u8, places: *const Places) !void {
    var out: [max_paths][]const u8 = undefined;
    const found = places.list(&out);
    try std.testing.expectEqual(expected.len, found.len);
    for (expected, found) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "bash path scan over its whole domain" {
    for (rows) |row| expectPlaces(row.expected, scan(row.command, "/w", "/h")) catch |err| {
        std.debug.print("command: {s}\n", .{row.command});
        return err;
    };
}

test "bash path scan drops every ~ word when there is no home" {
    try expectPlaces(&.{"/w/z"}, scan("cat ~/x ~ ~user/y ./z", "/w", null));
}

test "bash path scan keeps the first 32 distinct places" {
    var command: [33 * 5]u8 = undefined;
    var expected: [max_paths][]const u8 = undefined;
    var names: [max_paths][6]u8 = undefined;
    for (0..33) |index| {
        const word = command[index * 5 ..][0..5];
        word.* = .{ 'a' + @as(u8, @intCast(index / 26)), 'a' + @as(u8, @intCast(index % 26)), '/', 'x', ' ' };
        if (index < max_paths) {
            names[index] = .{ '/', word[0], word[1], '/', 'x', 0 };
            expected[index] = names[index][0..5];
        }
    }
    try expectPlaces(&expected, scan(&command, "", null));
}

test "bash path scan drops a word longer than any place and keeps the rest of the command" {
    var command: [max_path_bytes + 8]u8 = undefined;
    @memset(command[0 .. max_path_bytes + 1], 'b');
    command[0] = '/';
    @memcpy(command[max_path_bytes + 1 ..], " ./ok/x");
    try expectPlaces(&.{"/w/ok/x"}, scan(&command, "/w", null));
}

test "bash path places drop what no longer fits in their buffer" {
    var command: [5 * 2100]u8 = undefined;
    for (0..5) |index| {
        const word = command[index * 2100 ..][0..2100];
        @memset(word, 'a' + @as(u8, @intCast(index)));
        word[0] = '/';
        word[2099] = ' ';
    }
    var out: [max_paths][]const u8 = undefined;
    const places = scan(&command, "/w", null);
    try std.testing.expectEqual(@as(usize, 3), places.list(&out).len);
    try std.testing.expectEqual(@as(u8, 'c'), places.list(&out)[2][1]);
}
