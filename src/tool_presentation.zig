const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const session_id = @import("session_id.zig");
const saved_label = @import("saved_label.zig");

pub const max_description_bytes = saved_label.max_bytes;

pub const max_label_bytes = saved_label.max_label_bytes;

pub const max_session_bytes = session_id.max_reference_bytes;

pub const NamedPeer = struct {
    session: Bounded(max_session_bytes),
    label: Bounded(max_label_bytes) = .{},

    pub fn name(self: *const NamedPeer) []const u8 {
        return if (self.label.len == 0) self.session.slice() else self.label.slice();
    }
};

pub const Line = struct {
    words: Bounded(max_description_bytes) = .{},
    link: ?Link = null,

    pub const Link = struct { at: usize = 0, peer: NamedPeer };

    pub const Part = union(enum) { words: []const u8, peer: *const NamedPeer };

    pub const Error = error{InvalidLine};

    pub fn plain(words: []const u8) Error!Line {
        if (!ToolPresentation.validDescription(words)) return error.InvalidLine;
        return .{ .words = Bounded(max_description_bytes).from(words) catch return error.InvalidLine };
    }

    pub fn ofSaved(saved: []const u8) Line {
        return plain(saved_label.callWords(saved).slice()) catch unreachable;
    }

    pub fn linked(before: []const u8, session: []const u8, after: []const u8) Error!Line {
        var line: Line = .{ .link = .{ .at = before.len, .peer = .{
            .session = Bounded(max_session_bytes).from(session) catch return error.InvalidLine,
        } } };
        if (before.len + after.len > max_description_bytes) return error.InvalidLine;
        @memcpy(line.words.bytes[0..before.len], before);
        @memcpy(line.words.bytes[before.len..][0..after.len], after);
        line.words.len = before.len + after.len;
        if (!line.valid()) return error.InvalidLine;
        return line;
    }

    pub fn fromParts(before: []const u8, peer: ?NamedPeer, after: []const u8) Error!Line {
        const named = peer orelse {
            if (after.len != 0) return error.InvalidLine;
            return plain(before);
        };
        var line = try linked(before, named.session.slice(), after);
        if (named.label.len != 0) try line.setLabel(named.label.slice());
        return line;
    }

    pub fn setLabel(self: *Line, label: []const u8) Error!void {
        const link = if (self.link) |*value| value else return error.InvalidLine;
        if (!validLabel(label)) return error.InvalidLine;
        link.peer.label = Bounded(max_label_bytes).from(label) catch return error.InvalidLine;
    }

    pub fn valid(self: *const Line) bool {
        if (self.words.len > max_description_bytes or !std.unicode.utf8ValidateSlice(self.words.slice())) return false;
        if (!oneLine(self.words.slice())) return false;
        const link = if (self.link) |*value| value else return ToolPresentation.validDescription(self.words.slice());
        if (link.at > self.words.len) return false;
        if (link.at != self.words.len and !isBoundary(self.words.bytes[link.at])) return false;
        if (link.peer.session.len == 0 or !ToolPresentation.validDescription(link.peer.session.slice())) return false;
        if (link.peer.label.len != 0 and !validLabel(link.peer.label.slice())) return false;
        return true;
    }

    pub fn description(self: *const Line) ?Bounded(max_description_bytes) {
        var out: Bounded(max_description_bytes) = .{};
        var walk = self.parts();
        while (walk.next()) |part| {
            const text = switch (part) {
                .words => |words| words,
                .peer => |peer| peer.name(),
            };
            if (out.len + text.len > max_description_bytes) return null;
            @memcpy(out.bytes[out.len..][0..text.len], text);
            out.len += text.len;
        }
        return out;
    }

    pub fn parts(self: *const Line) Parts {
        return .{ .line = self };
    }

    pub const Parts = struct {
        line: *const Line,
        index: u2 = 0,

        pub fn next(self: *Parts) ?Part {
            const line = self.line;
            const at = if (line.link) |link| link.at else line.words.len;
            while (self.index < 3) {
                const index = self.index;
                self.index += 1;
                switch (index) {
                    0 => if (at != 0) return .{ .words = line.words.bytes[0..at] },
                    1 => if (line.link) |*link| return .{ .peer = &link.peer },
                    else => if (at != line.words.len) return .{ .words = line.words.slice()[at..] },
                }
            }
            return null;
        }
    };

    pub fn writePlain(self: *const Line, out: *std.Io.Writer) !void {
        var walk = self.parts();
        while (walk.next()) |part| switch (part) {
            .words => |words| try out.writeAll(words),
            .peer => |peer| try out.writeAll(peer.name()),
        };
    }

    fn isBoundary(byte: u8) bool {
        return byte & 0xc0 != 0x80;
    }

    fn oneLine(bytes: []const u8) bool {
        var index: usize = 0;
        while (index < bytes.len) {
            const length = std.unicode.utf8ByteSequenceLength(bytes[index]) catch return false;
            if (index + length > bytes.len) return false;
            const scalar = std.unicode.utf8Decode(bytes[index..][0..length]) catch return false;
            index += length;
            switch (scalar) {
                '\n', '\r', 0x85, 0x2028, 0x2029 => return false,
                else => {},
            }
        }
        return true;
    }
};

pub const ToolPresentation = struct {
    line: ?Line,
    code: Code,
    sign: Sign,
    publication_position: ?u64,

    pub const Code = enum {
        unresolved,
        pending_permission,
        background,
        succeeded,
        failed,
        timed_out,
        indeterminate,
        storage_failed,
        spawn_failed,
        cancelled,
        infrastructure_shutdown,
        denied,
        unknown_tool,
        invalid_arguments,

        pub fn packs(self: Code) bool {
            return switch (self) {
                .succeeded => true,
                .unresolved, .pending_permission, .background, .failed, .timed_out, .indeterminate, .storage_failed, .spawn_failed, .cancelled, .infrastructure_shutdown, .denied, .unknown_tool, .invalid_arguments => false,
            };
        }

        pub fn words(self: Code) ?[]const u8 {
            return switch (self) {
                .unresolved, .pending_permission, .succeeded, .failed, .cancelled => null,
                .background => "background",
                .denied => "denied",
                .unknown_tool, .invalid_arguments => "rejected",
                .timed_out => "timed out",
                .indeterminate, .infrastructure_shutdown => "may have run",
                .storage_failed => "output lost",
                .spawn_failed => "could not start",
            };
        }
    };

    pub const Sign = enum { needs_you, active, finished, sent, failed, stopped };

    pub fn of(line: ?Line, code: Code, completion: Completion, publication_position: ?u64) error{CorruptStore}!ToolPresentation {
        if (line) |shown| if (!shown.valid()) return error.CorruptStore;
        if (line == null) switch (code) {
            .unknown_tool, .invalid_arguments => {},
            else => return error.CorruptStore,
        };
        return .{ .line = line, .code = code, .sign = signOf(code, completion), .publication_position = publication_position };
    }

    pub fn consistent(self: *const ToolPresentation) bool {
        return self.sign == signOf(self.code, .done) or self.sign == signOf(self.code, .sent);
    }

    pub fn validDescription(bytes: []const u8) bool {
        if (bytes.len == 0 or bytes.len > max_description_bytes or !std.unicode.utf8ValidateSlice(bytes)) return false;
        var nonblank = false;
        var index: usize = 0;
        while (index < bytes.len) {
            const length = std.unicode.utf8ByteSequenceLength(bytes[index]) catch unreachable;
            const scalar = std.unicode.utf8Decode(bytes[index..][0..length]) catch unreachable;
            index += length;
            switch (scalar) {
                '\n', '\r', 0x85, 0x2028, 0x2029 => return false,
                ' ', '\t', 0xb, 0xc, 0xa0, 0x1680, 0x2000...0x200a, 0x202f, 0x205f, 0x3000 => {},
                else => nonblank = true,
            }
        }
        return nonblank;
    }
};

test "TPR-5 a tool code says once whether its row packs against the next and the words it adds after the mark" {
    const Case = struct { code: ToolPresentation.Code, packs: bool, words: ?[]const u8 };
    const cases = [_]Case{
        .{ .code = .unresolved, .packs = false, .words = null },
        .{ .code = .pending_permission, .packs = false, .words = null },
        .{ .code = .background, .packs = false, .words = "background" },
        .{ .code = .succeeded, .packs = true, .words = null },
        .{ .code = .failed, .packs = false, .words = null },
        .{ .code = .timed_out, .packs = false, .words = "timed out" },
        .{ .code = .indeterminate, .packs = false, .words = "may have run" },
        .{ .code = .storage_failed, .packs = false, .words = "output lost" },
        .{ .code = .spawn_failed, .packs = false, .words = "could not start" },
        .{ .code = .cancelled, .packs = false, .words = null },
        .{ .code = .infrastructure_shutdown, .packs = false, .words = "may have run" },
        .{ .code = .denied, .packs = false, .words = "denied" },
        .{ .code = .unknown_tool, .packs = false, .words = "rejected" },
        .{ .code = .invalid_arguments, .packs = false, .words = "rejected" },
    };
    try std.testing.expectEqual(std.enums.values(ToolPresentation.Code).len, cases.len);
    for (cases) |case| {
        try std.testing.expectEqual(case.packs, case.code.packs());
        if (case.words) |expected| {
            try std.testing.expectEqualStrings(expected, case.code.words().?);
        } else {
            try std.testing.expect(case.code.words() == null);
        }
    }
}

pub const Completion = enum(u8) { done, sent };

pub fn signOf(code: ToolPresentation.Code, completion: Completion) ToolPresentation.Sign {
    return switch (code) {
        .unresolved => .active,
        .pending_permission => .needs_you,
        .background, .succeeded => switch (completion) {
            .done => .finished,
            .sent => .sent,
        },
        .denied, .cancelled => .stopped,
        .failed, .timed_out, .indeterminate, .storage_failed, .spawn_failed, .infrastructure_shutdown, .unknown_tool, .invalid_arguments => .failed,
    };
}

pub fn validLabel(bytes: []const u8) bool {
    return bytes.len <= max_label_bytes and ToolPresentation.validDescription(bytes);
}

test "a Label is one non-blank line of at most 100 bytes" {
    const longest: [max_label_bytes]u8 = @splat('x');
    const overlong: [max_label_bytes + 1]u8 = @splat('x');
    try std.testing.expect(validLabel("Review PR 412") and validLabel(&longest) and validLabel("Café"));
    for ([_][]const u8{ "", " \t", "one\ntwo", "one\u{2028}two", "\xff", &overlong }) |invalid|
        try std.testing.expect(!validLabel(invalid));
}

test "saved call descriptions allow 200 bytes without widening Labels" {
    const longest: [200]u8 = @splat('x');
    const overlong: [201]u8 = @splat('x');
    try std.testing.expect(ToolPresentation.validDescription(&longest));
    try std.testing.expect(!ToolPresentation.validDescription(&overlong));
    try std.testing.expect(!validLabel(&longest));
    for ([_][]const u8{ "", " \t", "one\ntwo", "one\rtwo", "one\u{85}two", "one\u{2028}two", "one\u{2029}two", "\xff" }) |invalid|
        try std.testing.expect(!ToolPresentation.validDescription(invalid));
}

test "TPR-1 a tool row's line keeps its words and its reference apart in display order" {
    const Case = struct {
        line: Line.Error!Line,
        plain: []const u8 = "",
        parts: []const []const u8 = &.{},
    };
    var longest: [max_description_bytes]u8 = @splat('x');
    const widest = try Line.plain(&longest);
    try std.testing.expect(widest.valid());
    const cases = [_]Case{
        .{ .line = Line.plain("Find tools"), .plain = "Find tools", .parts = &.{"w:Find tools"} },
        .{ .line = Line.linked("Messaged ", "k7m2qx", ""), .plain = "Messaged k7m2qx", .parts = &.{ "w:Messaged ", "p:k7m2qx" } },
        .{ .line = Line.linked("Read ", "k7m2qx", "'s transcript"), .plain = "Read k7m2qx's transcript", .parts = &.{ "w:Read ", "p:k7m2qx", "w:'s transcript" } },
        .{ .line = Line.linked("", "k7m2qx", " answered"), .plain = "k7m2qx answered", .parts = &.{ "p:k7m2qx", "w: answered" } },
        .{ .line = Line.linked("", "k7m2qx", ""), .plain = "k7m2qx", .parts = &.{"p:k7m2qx"} },
        .{ .line = Line.linked("Café ", "k7m2qx", ""), .plain = "Café k7m2qx", .parts = &.{ "w:Café ", "p:k7m2qx" } },
        .{ .line = Line.plain("") },
        .{ .line = Line.plain(" \t") },
        .{ .line = Line.plain("one\ntwo") },
        .{ .line = Line.plain(longest[0..] ++ "y") },
        .{ .line = Line.linked("Messaged ", "", "") },
        .{ .line = Line.linked("one\n", "k7m2qx", "") },
        .{ .line = Line.linked("Messaged ", "one\ntwo", "") },
        .{ .line = Line.linked(&longest, "k7m2qx", "x") },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        if (case.parts.len == 0) {
            try std.testing.expectError(error.InvalidLine, case.line);
            continue;
        }
        var line = try case.line;
        try std.testing.expect(line.valid());
        var seen: [3][]const u8 = undefined;
        var count: usize = 0;
        var walk = line.parts();
        var buffer: [4 * (max_description_bytes + 8)]u8 = undefined;
        while (walk.next()) |part| {
            seen[count] = switch (part) {
                .words => |words| try std.fmt.bufPrint(buffer[count * (max_description_bytes + 8) ..], "w:{s}", .{words}),
                .peer => |peer| try std.fmt.bufPrint(buffer[count * (max_description_bytes + 8) ..], "p:{s}", .{peer.name()}),
            };
            count += 1;
        }
        try std.testing.expectEqual(case.parts.len, count);
        for (case.parts, seen[0..count]) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
        var out: [4 * max_description_bytes]u8 = undefined;
        var writer = std.Io.Writer.fixed(&out);
        try line.writePlain(&writer);
        try std.testing.expectEqualStrings(case.plain, writer.buffered());
    }
}

test "TPR-1 a reference's label comes from the read and replaces its ID in the words" {
    var line = try Line.linked("Messaged ", "k7m2qx", "");
    try std.testing.expectEqualStrings("k7m2qx", line.link.?.peer.name());
    try line.setLabel("Review the WAL");
    try std.testing.expect(line.valid());
    try std.testing.expectEqualStrings("Review the WAL", line.link.?.peer.name());
    var out: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&out);
    try line.writePlain(&writer);
    try std.testing.expectEqualStrings("Messaged Review the WAL", writer.buffered());
    const overlong_label: [max_label_bytes + 1]u8 = @splat('x');
    for ([_][]const u8{ "", "one\ntwo", &overlong_label }) |invalid|
        try std.testing.expectError(error.InvalidLine, line.setLabel(invalid));
    var words = try Line.plain("Find tools");
    try std.testing.expectError(error.InvalidLine, words.setLabel("Review the WAL"));
    var split = try Line.linked("Café ", "k7m2qx", "");
    split.link.?.at = 4;
    try std.testing.expect(!split.valid());
    split.link.?.at = split.words.len + 1;
    try std.testing.expect(!split.valid());
}

test "TPR-3 a saved label always reads as a valid tool row line" {
    const cases = [_]struct { saved: []const u8, words: []const u8 }{
        .{ .saved = "", .words = "Tool call" },
        .{ .saved = "   ", .words = "Tool call" },
        .{ .saved = "Run tests\nthen lint", .words = "Run tests then lint" },
        .{ .saved = "a\r\n\u{2028}b", .words = "a b" },
        .{ .saved = "\xff\xfe", .words = "\u{FFFD}\u{FFFD}" },
        .{ .saved = "a\x00b", .words = "a\u{FFFD}b" },
        .{ .saved = "Run  tests", .words = "Run tests" },
        .{ .saved = "a\tb", .words = "a b" },
        .{ .saved = " read x ", .words = "read x" },
        .{ .saved = "a\u{a0}b", .words = "a b" },
        .{ .saved = "read src/main.zig", .words = "read src/main.zig" },
    };
    for (cases) |case| {
        const line = Line.ofSaved(case.saved);
        try std.testing.expect(line.valid());
        try std.testing.expect(line.link == null);
        try std.testing.expectEqualStrings(case.words, line.words.slice());
    }
    const long: [300]u8 = @splat('x');
    const bounded = Line.ofSaved(&long);
    try std.testing.expect(bounded.valid());
    try std.testing.expect(bounded.link == null);
    try std.testing.expectEqual(max_description_bytes, bounded.words.slice().len);
    try std.testing.expectEqualStrings(long[0..max_description_bytes], bounded.words.slice());
}

test "TPR-3 a saved label reads the same in every reader" {
    try std.testing.expectEqualStrings("Run tests then lint", saved_label.callWords("Run  tests\nthen lint").slice());
    try std.testing.expectEqualStrings("Tool call", saved_label.callWords("").slice());
    const long: [300]u8 = @splat('x');
    const inputs = [_][]const u8{ "", "a\tb", &long, "\xff" };
    for (inputs) |saved| {
        try std.testing.expectEqualStrings(saved_label.callWords(saved).slice(), Line.ofSaved(saved).words.slice());
    }
}

test "TPR-2 a tool chooses how a success reads and never how a failure reads" {
    const Code = ToolPresentation.Code;
    const Sign = ToolPresentation.Sign;
    const cases = [_]struct { code: Code, done: Sign, sent: Sign }{
        .{ .code = .unresolved, .done = .active, .sent = .active },
        .{ .code = .pending_permission, .done = .needs_you, .sent = .needs_you },
        .{ .code = .background, .done = .finished, .sent = .sent },
        .{ .code = .succeeded, .done = .finished, .sent = .sent },
        .{ .code = .failed, .done = .failed, .sent = .failed },
        .{ .code = .timed_out, .done = .failed, .sent = .failed },
        .{ .code = .indeterminate, .done = .failed, .sent = .failed },
        .{ .code = .storage_failed, .done = .failed, .sent = .failed },
        .{ .code = .spawn_failed, .done = .failed, .sent = .failed },
        .{ .code = .cancelled, .done = .stopped, .sent = .stopped },
        .{ .code = .infrastructure_shutdown, .done = .failed, .sent = .failed },
        .{ .code = .denied, .done = .stopped, .sent = .stopped },
        .{ .code = .unknown_tool, .done = .failed, .sent = .failed },
        .{ .code = .invalid_arguments, .done = .failed, .sent = .failed },
    };
    try std.testing.expectEqual(std.enums.values(Code).len, cases.len);
    var seen: std.enums.EnumSet(Sign) = .empty;
    for (cases) |case| {
        try std.testing.expectEqual(case.done, signOf(case.code, .done));
        try std.testing.expectEqual(case.sent, signOf(case.code, .sent));
        seen.insert(case.done);
        seen.insert(case.sent);
        for ([_]Sign{ case.done, case.sent }) |marked| {
            const row: ToolPresentation = .{ .line = null, .code = case.code, .sign = marked, .publication_position = null };
            try std.testing.expect(row.consistent());
        }
        for (std.enums.values(Sign)) |marked| {
            if (marked == case.done or marked == case.sent) continue;
            const row: ToolPresentation = .{ .line = null, .code = case.code, .sign = marked, .publication_position = null };
            try std.testing.expect(!row.consistent());
        }
    }
    try std.testing.expect(seen.eql(.full));
}
