const std = @import("std");
const Block = @This();

pub const prefix_limit = 128;
pub const payload_limit = 4096;

const Paragraph = union(enum) { empty, retained: u16, overflow };
const Container = struct { indent: u8, after_blank: bool = false };

paragraph: Paragraph = .empty,
container: ?Container = null,

pub const End = enum { held, line_end, eof };
pub const Release = enum { boundary, table, overflow };

pub const Prefix = union(enum) {
    pub const List = struct { start: u8, end: u8, unordered: bool };

    paragraph,
    prose,
    indented,
    indentation,
    literal,
    setext,
    atx: u8,
    thematic_break,
    list: List,
    fence: Fence,
};

pub fn holdPrefix(self: *const Block, bytes: []const u8) bool {
    if (bytes.len < 10) return true;
    if (bytes.len >= prefix_limit) return false;
    if (bytes.len < self.codeColumn() and std.mem.trimStart(u8, bytes, " \t").len == 0) return true;
    return Fence.candidate(bytes) or Marker.parse(bytes) != null;
}

fn codeColumn(self: *const Block) usize {
    return if (self.container) |container| container.indent + 4 else 4;
}

pub fn retainedLength(self: *const Block) u16 {
    return if (self.paragraph == .retained) self.paragraph.retained else 0;
}

pub inline fn append(self: *Block, storage: *[payload_limit]u8, bytes: []const u8) ?u16 {
    if (self.paragraph == .overflow) return 0;
    const length = self.retainedLength();
    if (bytes.len > payload_limit - length) return self.release(.overflow);
    @memcpy(storage[length..][0..bytes.len], bytes);
    self.paragraph = .{ .retained = length + @as(u16, @intCast(bytes.len)) };
    return null;
}

pub fn release(self: *Block, reason: Release) u16 {
    const length = self.retainedLength();
    self.paragraph = if (reason == .overflow) .overflow else .empty;
    if (reason == .table) self.container = null;
    return length;
}

pub fn endIndentation(self: *Block, blank: bool) void {
    if (self.container) |*container| container.after_blank = blank;
}

pub fn classify(self: *Block, bytes: []const u8, end: End) Prefix {
    const content = std.mem.trimStart(u8, bytes, " \t");
    var indentation: usize = 0;
    for (bytes[0 .. bytes.len - content.len]) |byte| {
        indentation += if (byte == '\t') 4 - indentation % 4 else 1;
    }
    if (content.len == 0) {
        if (end == .held) return .indentation;
        self.endIndentation(true);
        return .literal;
    }
    const nested = if (self.container) |container|
        indentation >= container.indent
    else
        false;
    if (self.container) |*container| {
        if (container.after_blank and !nested) self.container = null else container.after_blank = false;
    }
    if (Fence.candidate(bytes)) {
        if (!nested) self.container = null;
        if (end == .line_end) if (Fence.open(bytes)) |fence| return .{ .fence = fence };
        return .literal;
    }
    if (Marker.parse(bytes)) |marker| {
        if (end == .held or nested) return .literal;
        if (!marker.separated and (marker.marker == '-' or marker.marker == '=')) {
            switch (self.paragraph) {
                .retained => return .setext,
                .overflow => return .literal,
                .empty => {},
            }
        }
        if (marker.thematic()) {
            self.container = null;
            return .thematic_break;
        }
    }
    var hashes: usize = 0;
    while (hashes < bytes.len and hashes < 6 and bytes[hashes] == '#') : (hashes += 1) {}
    if (hashes != 0 and hashes < bytes.len and bytes[hashes] == ' ') {
        self.container = null;
        return .{ .atx = @intCast(hashes + 1) };
    }
    if (listMarker(bytes)) |marker| {
        if (!nested) self.container = .{ .indent = marker.end + 1 };
        return .{ .list = marker };
    }
    if (indentation >= self.codeColumn()) return .indented;
    if (content[0] == '>') self.container = .{ .indent = 1 };
    if (self.container != null) return .prose;
    return .paragraph;
}

fn listMarker(bytes: []const u8) ?Prefix.List {
    const indent = Fence.indentLength(bytes);
    var end: usize = indent;
    const unordered = end < bytes.len and std.mem.indexOfScalar(u8, "-*+", bytes[end]) != null;
    if (unordered) {
        end += 1;
    } else {
        while (end < bytes.len and end - indent < 5 and std.ascii.isDigit(bytes[end])) : (end += 1) {}
        if (end == indent or end >= bytes.len or bytes[end] != '.') return null;
        end += 1;
    }
    if (end >= bytes.len or bytes[end] != ' ') return null;
    return .{ .start = indent, .end = @intCast(end), .unordered = unordered };
}

const Marker = struct {
    marker: u8,
    count: usize,
    separated: bool,

    fn parse(line: []const u8) ?Marker {
        const content = std.mem.trimEnd(u8, line[Fence.indentLength(line)..], " \t");
        if (content.len == 0 or std.mem.indexOfScalar(u8, "-*_=", content[0]) == null) return null;
        var count: usize = 0;
        for (content) |byte| {
            if (byte == content[0]) count += 1 else if (byte != ' ' and byte != '\t') return null;
        }
        return .{ .marker = content[0], .count = count, .separated = count != content.len };
    }

    fn thematic(self: Marker) bool {
        return self.marker != '=' and self.count >= 3;
    }
};

pub const Fence = struct {
    marker: u8,
    run: u8,
    indent: u2,

    pub fn indentLength(line: []const u8) u2 {
        var indent: u2 = 0;
        while (indent < line.len and indent < 3 and line[indent] == ' ') : (indent += 1) {}
        return indent;
    }

    fn candidate(line: []const u8) bool {
        const content = line[indentLength(line)..];
        return std.mem.startsWith(u8, content, "```") or std.mem.startsWith(u8, content, "~~~");
    }

    pub fn open(line: []const u8) ?Fence {
        if (line.len >= prefix_limit or !candidate(line)) return null;
        const indent = indentLength(line);
        const content = line[indent..];
        const marker = content[0];
        var run: u8 = 3;
        while (run < content.len and content[run] == marker) : (run += 1) {}
        const info = content[run..];
        if (std.mem.indexOfScalar(u8, info, '\r') != null) return null;
        if (marker == '`' and std.mem.indexOfScalar(u8, info, '`') != null) return null;
        return .{ .marker = marker, .run = run, .indent = indent };
    }

    pub const Closer = struct {
        phase: enum { indent, run, trailing, invalid } = .indent,
        indent: u2 = 0,
        run: u8 = 0,

        pub fn push(self: *Closer, fence: Fence, byte: u8) void {
            switch (self.phase) {
                .indent => if (byte == ' ' and self.indent < 3) {
                    self.indent += 1;
                } else if (byte == fence.marker) {
                    self.phase = .run;
                    self.run = 1;
                } else {
                    self.phase = .invalid;
                },
                .run => if (byte == fence.marker) {
                    self.run = @min(self.run + 1, fence.run);
                } else if (self.matches(fence) and (byte == ' ' or byte == '\t')) {
                    self.phase = .trailing;
                } else {
                    self.phase = .invalid;
                },
                .trailing => if (byte != ' ' and byte != '\t') {
                    self.phase = .invalid;
                },
                .invalid => {},
            }
        }

        pub fn matches(self: Closer, fence: Fence) bool {
            return self.phase != .invalid and self.run == fence.run;
        }
    };
};

test "marker precedence distinguishes empty, retained, overflowed, and nested blocks" {
    const limit: [prefix_limit]u8 = @splat('-');
    const cases = [_]struct { line: []const u8, end: End, empty: Prefix, retained: Prefix }{
        .{ .line = "=", .end = .eof, .empty = .paragraph, .retained = .setext },
        .{ .line = "   -- \t", .end = .line_end, .empty = .paragraph, .retained = .setext },
        .{ .line = "---", .end = .line_end, .empty = .thematic_break, .retained = .setext },
        .{ .line = "- - -", .end = .line_end, .empty = .thematic_break, .retained = .thematic_break },
        .{ .line = "   _\t__", .end = .eof, .empty = .thematic_break, .retained = .thematic_break },
        .{ .line = limit[0 .. limit.len - 1], .end = .eof, .empty = .thematic_break, .retained = .setext },
        .{ .line = &limit, .end = .held, .empty = .literal, .retained = .literal },
    };
    var storage: [payload_limit]u8 = undefined;
    for (cases) |case| {
        var block: Block = .{};
        try std.testing.expectEqualDeep(case.empty, block.classify(case.line, case.end));
        try std.testing.expectEqual(null, block.append(&storage, "Text\n"));
        try std.testing.expectEqualDeep(case.retained, block.classify(case.line, case.end));
    }
    var block: Block = .{};
    try std.testing.expectEqual(null, block.append(&storage, "Text\n"));
    try std.testing.expectEqual(@as(u16, 5), block.release(.overflow));
    try std.testing.expectEqual(Prefix.literal, block.classify("---", .line_end));
    _ = block.release(.boundary);
    _ = block.classify("- item", .line_end);
    try std.testing.expectEqual(Prefix.literal, block.classify("  - - -", .eof));
}

test "SUI-167 code starts four columns past the active container, with tabs at four-column stops" {
    const cases = [_]struct { opener: []const u8, line: []const u8, expected: Prefix }{
        .{ .opener = "", .line = "   text", .expected = .paragraph },
        .{ .opener = "", .line = " \ttext", .expected = .indented },
        .{ .opener = "- item", .line = "  \t text", .expected = .prose },
        .{ .opener = "- item", .line = "\t  code", .expected = .indented },
        .{ .opener = "10. item", .line = "    text", .expected = .prose },
        .{ .opener = "10. item", .line = "\t   text", .expected = .prose },
        .{ .opener = "10. item", .line = "    \tcode", .expected = .indented },
        .{ .opener = "   12345. item", .line = "             text", .expected = .prose },
        .{ .opener = "   12345. item", .line = "              code", .expected = .indented },
    };
    for (cases) |case| {
        var block: Block = .{};
        if (case.opener.len != 0) _ = block.classify(case.opener, .line_end);
        try std.testing.expectEqualDeep(case.expected, block.classify(case.line, .line_end));
    }
}

test "only a complete blank releases a container before an unindented line" {
    for ([_][]const u8{ "- item", "> item" }) |opener| {
        for ([_]bool{ false, true }) |blank| {
            var block: Block = .{};
            _ = block.classify(opener, .line_end);
            try std.testing.expectEqual(Prefix.indentation, block.classify("          ", .held));
            block.endIndentation(blank);
            try std.testing.expectEqualDeep(@as(Prefix, if (blank) .paragraph else .prose), block.classify("Title", .line_end));
        }
    }
}

test "Markdown block prefixes classify the bounded ATX and list marker domains" {
    for (0..8) |width| {
        for ([_]u8{ ' ', '\t', 'x' }) |separator| {
            var block: Block = .{};
            var buffer: [12]u8 = undefined;
            @memset(buffer[0..width], '#');
            buffer[width] = separator;
            const outcome = block.classify(buffer[0 .. width + 1], .line_end);
            const opens = width >= 1 and width <= 6 and separator == ' ';
            try std.testing.expectEqual(opens, outcome == .atx);
            if (opens) try std.testing.expectEqual(width + 1, outcome.atx);
        }
    }
    for (0..5) |indent| {
        for ([_]u8{ '-', '*', '+', '_' }) |marker| {
            for ([_]u8{ ' ', '\t' }) |separator| {
                var block: Block = .{};
                var buffer: [8]u8 = undefined;
                @memset(buffer[0..indent], ' ');
                @memcpy(buffer[indent..][0..3], &[_]u8{ marker, separator, 'x' });
                const outcome = block.classify(buffer[0 .. indent + 3], .line_end);
                const opens = indent <= 3 and marker != '_' and separator == ' ';
                try std.testing.expectEqual(opens, outcome == .list);
                if (opens) try std.testing.expectEqualDeep(Prefix.List{ .start = @intCast(indent), .end = @intCast(indent + 1), .unordered = true }, outcome.list);
            }
        }
        for (0..7) |digits| {
            for ([_][]const u8{ ". x", ".\tx", ") x" }) |ending| {
                var block: Block = .{};
                var buffer: [16]u8 = undefined;
                @memset(buffer[0..indent], ' ');
                @memcpy(buffer[indent..][0..digits], "123456"[0..digits]);
                @memcpy(buffer[indent + digits ..][0..ending.len], ending);
                const outcome = block.classify(buffer[0 .. indent + digits + ending.len], .line_end);
                const opens = indent <= 3 and digits >= 1 and digits <= 5 and std.mem.eql(u8, ending, ". x");
                try std.testing.expectEqual(opens, outcome == .list);
                if (opens) try std.testing.expectEqualDeep(Prefix.List{ .start = @intCast(indent), .end = @intCast(indent + digits + 1), .unordered = false }, outcome.list);
            }
        }
    }
}

test "a Markdown paragraph's bounded retention includes line endings" {
    const body: [4096]u8 = @splat('x');
    var storage: [payload_limit]u8 = undefined;
    for (4095..4098) |size| {
        for ([_]usize{ 1, 64, 4094 }) |split| {
            var block: Block = .{};
            try std.testing.expectEqual(null, block.append(&storage, body[0..split]));
            try std.testing.expectEqual(null, block.append(&storage, body[split .. size - 1]));
            try std.testing.expectEqual(if (size <= 4096) null else @as(?u16, 4096), block.append(&storage, "\n"));
            if (size <= 4096) {
                try std.testing.expectEqualStrings(body[0 .. size - 1], storage[0 .. size - 1]);
                try std.testing.expectEqual(@as(u8, '\n'), storage[size - 1]);
                try std.testing.expectEqual(Prefix.setext, block.classify("---", .eof));
            } else {
                try std.testing.expectEqual(@as(?u16, 0), block.append(&storage, "more"));
                try std.testing.expectEqual(Prefix.literal, block.classify("---", .eof));
            }
            try std.testing.expectEqual(if (size <= 4096) @as(u16, @intCast(size)) else 0, block.release(.boundary));
            try std.testing.expectEqual(null, block.append(&storage, "next\n"));
            try std.testing.expectEqual(Prefix.setext, block.classify("=", .eof));
        }
    }
}

test "shared top-level fences accept only bounded openers and matching closers" {
    var line: [128]u8 = undefined;
    for ([_]u8{ '`', '~' }, [_]u8{ '~', '`' }) |marker, other| {
        for (0..5) |indent| {
            for (2..6) |run| {
                for ([_]usize{ 127, 128 }) |length| {
                    @memset(line[0..indent], ' ');
                    @memset(line[indent .. indent + run], marker);
                    @memset(line[indent + run .. length], 'i');
                    const fence = Fence.open(line[0..length]);
                    const opens = indent <= 3 and run >= 3 and length < 128;
                    try std.testing.expectEqual(opens, fence != null);
                    if (!opens) continue;
                    try std.testing.expectEqualDeep(Fence{ .marker = marker, .run = @intCast(run), .indent = @intCast(indent) }, fence.?);
                    for ([_]u8{ '`', '\r' }) |info| {
                        line[length - 1] = info;
                        try std.testing.expectEqual(info == '`' and marker == '~', Fence.open(line[0..length]) != null);
                    }
                    for (0..5) |close_indent| {
                        for ([_]u8{ marker, other }) |close_marker| {
                            for ([_]usize{ run - 1, run, run + 1, 300 }) |close_run| {
                                for ([_][]const u8{ "", " \t", " x", "\r" }) |ending| {
                                    var closer: Fence.Closer = .{};
                                    for (0..close_indent) |_| closer.push(fence.?, ' ');
                                    for (0..close_run) |_| closer.push(fence.?, close_marker);
                                    for (ending) |byte| closer.push(fence.?, byte);
                                    const matches = close_indent <= 3 and close_marker == marker and close_run >= run and (ending.len == 0 or std.mem.eql(u8, ending, " \t"));
                                    try std.testing.expectEqual(matches, closer.matches(fence.?));
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
