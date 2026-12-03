const std = @import("std");
const Block = @This();

pub const prefix_limit = 128;
pub const payload_limit = 4096;

const Paragraph = union(enum) {
    empty,
    retained: u16,
    overflow,

    const Event = union(enum) {
        append: usize,
        overflow: Effect.Action,
        settle: Effect.Action,
    };

    fn step(self: *Paragraph, event: Event) Effect {
        const length: u16 = if (self.* == .retained) self.retained else 0;
        switch (event) {
            .append => |added| {
                if (self.* == .overflow) return .{ .action = .stream_paragraph };
                if (added <= payload_limit - length) {
                    self.* = .{ .retained = length + @as(u16, @intCast(added)) };
                    return .{ .action = .{ .retain = length } };
                }
                return self.step(.{ .overflow = .stream_paragraph });
            },
            .overflow => |action| {
                self.* = .overflow;
                return .{ .commit_len = length, .action = action };
            },
            .settle => |action| {
                self.* = .empty;
                // A Setext heading gets its final newline from the underline.
                return .{ .commit_len = length - @intFromBool(action == .setext), .action = action };
            },
        }
    }
};

const Line = enum { prose, literal, leading_space };

const Container = struct {
    indent: u8,
    after_blank: bool = false,
};

pub const PrefixEnd = enum { held, line_end, eof };

pub const Input = union(enum) {
    prefix: struct { bytes: []const u8, end: PrefixEnd },
    body: u8,
    table_boundary,
    table_rejected,
    table_needs_space,
    eof,
};

pub const Effect = struct {
    pub const List = struct { start: u8, end: u8, unordered: bool };

    const Action = union(enum) {
        none,
        retain: u16,
        stream_paragraph,
        prose,
        literal: enum { slice, line, leading_space },
        line_end,
        setext,
        atx: u8,
        thematic_break,
        list: List,
        fence: Fence,
    };

    commit_len: u16 = 0,
    action: Action,
};

paragraph: Paragraph = .empty,
container: ?Container = null,
line: Line = .prose,

pub fn holdPrefix(bytes: []const u8) bool {
    return bytes.len < 10 or (bytes.len < prefix_limit and (Fence.candidate(bytes) or Marker.parse(bytes) != null));
}

pub fn tableOffset(self: *const Block) u16 {
    return if (self.paragraph == .retained) self.paragraph.retained else 0;
}

pub fn step(self: *Block, input: Input) Effect {
    switch (input) {
        .prefix => |prefix| {
            const effect = self.classify(prefix.bytes, prefix.end);
            self.line = if (effect.action == .literal) switch (effect.action.literal) {
                .slice => .prose,
                .line => .literal,
                .leading_space => .leading_space,
            } else .prose;
            return effect;
        },
        .body => |byte| {
            if (self.paragraph == .retained) return self.paragraph.step(.{ .append = 1 });
            if (byte == '\n') {
                if (self.line == .leading_space) {
                    if (self.container) |*container| container.after_blank = true;
                }
                self.line = .prose;
                return .{ .action = .line_end };
            }
            if (self.line == .literal) return .{ .action = .{ .literal = .slice } };
            if (self.line == .leading_space and byte != ' ' and byte != '\t') {
                if (self.container) |*container| container.after_blank = false;
                self.line = .prose;
            }
            return .{ .action = .prose };
        },
        .table_boundary, .table_rejected => {
            self.container = null;
            return if (input == .table_boundary) self.paragraph.step(.{ .settle = .none }) else .{ .action = .none };
        },
        .table_needs_space => return self.paragraph.step(.{ .overflow = .none }),
        .eof => return self.paragraph.step(.{ .settle = .none }),
    }
}

fn classify(self: *Block, bytes: []const u8, end: PrefixEnd) Effect {
    const content = std.mem.trimStart(u8, bytes, " \t");
    const indentation = bytes.len - content.len;
    if (content.len == 0) {
        if (end == .held) return self.paragraph.step(.{ .settle = .{ .literal = .leading_space } });
        if (self.container) |*container| container.after_blank = true;
        return self.paragraph.step(.{ .settle = .{ .literal = .slice } });
    }
    const nested = if (self.container) |container|
        indentation >= container.indent or bytes[0] == '\t'
    else
        false;
    if (self.container) |*container| {
        if (container.after_blank and !nested) self.container = null else container.after_blank = false;
    }
    if (Fence.candidate(bytes)) {
        if (!nested) self.container = null;
        if (end == .line_end) if (Fence.open(bytes)) |fence| return self.paragraph.step(.{ .settle = .{ .fence = fence } });
        return self.paragraph.step(.{ .settle = .{ .literal = .line } });
    }
    if (Marker.parse(bytes)) |marker| {
        if (end == .held) return self.paragraph.step(.{ .settle = .{ .literal = .line } });
        if (nested) return .{ .action = .{ .literal = .slice } };
        if (!marker.separated and (marker.marker == '-' or marker.marker == '=')) {
            switch (self.paragraph) {
                .retained => return self.paragraph.step(.{ .settle = .setext }),
                .overflow => return self.paragraph.step(.{ .settle = .{ .literal = .slice } }),
                .empty => {},
            }
        }
        if (marker.thematic()) {
            self.container = null;
            return self.paragraph.step(.{ .settle = .thematic_break });
        }
    }
    var hashes: usize = 0;
    while (hashes < bytes.len and hashes < 6 and bytes[hashes] == '#') : (hashes += 1) {}
    if (hashes != 0 and hashes < bytes.len and bytes[hashes] == ' ') {
        self.container = null;
        return self.paragraph.step(.{ .settle = .{ .atx = @intCast(hashes + 1) } });
    }
    if (listMarker(bytes)) |marker| {
        if (!nested) self.container = .{ .indent = marker.end + 1 };
        return self.paragraph.step(.{ .settle = .{ .list = marker } });
    }
    if (content[0] == '>') self.container = .{ .indent = 1 };
    if (self.container != null or indentation > 3 or bytes[0] == '\t') return self.paragraph.step(.{ .settle = .prose });
    return self.paragraph.step(.{ .append = bytes.len });
}

fn listMarker(bytes: []const u8) ?Effect.List {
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
        if (marker == '`' and std.mem.indexOfScalar(u8, content[run..], '`') != null) return null;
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

fn testPrefix(block: *Block, bytes: []const u8, end: PrefixEnd) Effect {
    return block.step(.{ .prefix = .{ .bytes = bytes, .end = end } });
}

test "block precedence preserves bounded marker lines and retained headings" {
    const full: [prefix_limit]u8 = @splat('-');
    const cases = [_]struct { line: []const u8, end: PrefixEnd, action: Effect.Action }{
        .{ .line = "---", .end = .eof, .action = .setext },
        .{ .line = "  === \t", .end = .line_end, .action = .setext },
        .{ .line = "- - -", .end = .line_end, .action = .thematic_break },
        .{ .line = "  * * *", .end = .eof, .action = .thematic_break },
        .{ .line = "# Title", .end = .line_end, .action = .{ .atx = 2 } },
        .{ .line = "  - item", .end = .line_end, .action = .{ .list = .{ .start = 2, .end = 3, .unordered = true } } },
        .{ .line = "99999. item", .end = .held, .action = .{ .list = .{ .start = 0, .end = 6, .unordered = false } } },
        .{ .line = full[0 .. full.len - 1], .end = .eof, .action = .setext },
        .{ .line = &full, .end = .held, .action = .{ .literal = .line } },
        .{ .line = "```zig", .end = .line_end, .action = .{ .fence = .{ .marker = '`', .run = 3, .indent = 0 } } },
        .{ .line = "```zig", .end = .eof, .action = .{ .literal = .line } },
        .{ .line = "```a`", .end = .line_end, .action = .{ .literal = .line } },
    };
    try std.testing.expect(holdPrefix(full[0 .. full.len - 1]));
    try std.testing.expect(!holdPrefix(&full));
    for (cases) |case| {
        var block: Block = .{};
        try std.testing.expectEqualDeep(Effect{ .action = .{ .retain = 0 } }, testPrefix(&block, "Title", .line_end));
        try std.testing.expectEqualDeep(Effect{ .action = .{ .retain = 5 } }, block.step(.{ .body = '\n' }));
        try std.testing.expectEqualDeep(Effect{ .commit_len = if (case.action == .setext) 5 else 6, .action = case.action }, testPrefix(&block, case.line, case.end));
        try std.testing.expectEqualDeep(Effect{ .action = .none }, block.step(.eof));
    }
}

test "paragraph capacity counts each newline and releases the shared payload at a handoff" {
    for (payload_limit - 1..payload_limit + 1) |body_len| {
        var block: Block = .{};
        try std.testing.expectEqualDeep(Effect{ .action = .{ .retain = 0 } }, testPrefix(&block, "abcdefghij", .held));
        for (10..body_len) |offset| {
            try std.testing.expectEqualDeep(Effect{ .action = .{ .retain = @intCast(offset) } }, block.step(.{ .body = 'x' }));
        }
        const fits = body_len < payload_limit;
        try std.testing.expectEqualDeep(if (fits)
            Effect{ .action = .{ .retain = @intCast(body_len) } }
        else
            Effect{ .commit_len = payload_limit, .action = .stream_paragraph }, block.step(.{ .body = '\n' }));
        for ([_]Input{ .table_boundary, .eof }) |handoff| {
            var copy = block;
            try std.testing.expectEqualDeep(Effect{ .commit_len = if (fits) payload_limit else 0, .action = .none }, copy.step(handoff));
            try std.testing.expectEqualDeep(Effect{ .action = .{ .retain = 0 } }, testPrefix(&copy, "next", .eof));
            try std.testing.expectEqualDeep(Effect{ .commit_len = 4, .action = .none }, copy.step(.eof));
        }
        try std.testing.expectEqualDeep(if (fits)
            Effect{ .commit_len = payload_limit - 1, .action = .setext }
        else
            Effect{ .action = .{ .literal = .slice } }, testPrefix(&block, "---", .eof));
    }
}

test "a container survives indented continuations and releases only after a real blank" {
    for ([_][]const u8{ "- item", "> item" }) |opener| {
        for ([_]bool{ false, true }) |blank_first| {
            for ([_]bool{ false, true }) |continues| {
                var block: Block = .{};
                _ = testPrefix(&block, opener, .line_end);
                _ = block.step(.{ .body = '\n' });
                if (blank_first) {
                    _ = testPrefix(&block, "", .line_end);
                    _ = block.step(.{ .body = '\n' });
                }
                try std.testing.expectEqualDeep(Effect{ .action = .{ .literal = .leading_space } }, testPrefix(&block, "          ", .held));
                _ = block.step(.{ .body = if (continues) 'x' else '\t' });
                _ = block.step(.{ .body = '\n' });
                try std.testing.expectEqualDeep(Effect{ .action = if (continues) .prose else .{ .retain = 0 } }, testPrefix(&block, "Title", .line_end));
                _ = block.step(.{ .body = '\n' });
                try std.testing.expectEqualDeep(if (continues)
                    Effect{ .action = .{ .literal = .slice } }
                else
                    Effect{ .commit_len = 5, .action = .setext }, testPrefix(&block, if (continues) "  ===" else "===", .eof));
            }
        }
    }
}

test "table handoffs commit a paragraph only for a confirmed table or exhausted space" {
    for ([_]Input{ .table_rejected, .table_boundary, .table_needs_space }) |handoff| {
        var block: Block = .{};
        _ = testPrefix(&block, "Title", .line_end);
        _ = block.step(.{ .body = '\n' });
        try std.testing.expectEqual(@as(u16, 6), block.tableOffset());
        try std.testing.expectEqualDeep(Effect{ .commit_len = if (handoff == .table_rejected) 0 else 6, .action = .none }, block.step(handoff));
        if (handoff == .table_needs_space) _ = block.step(.table_rejected);
        const expected: Effect = switch (handoff) {
            .table_rejected => .{ .commit_len = 5, .action = .setext },
            .table_boundary => .{ .action = .thematic_break },
            .table_needs_space => .{ .action = .{ .literal = .slice } },
            else => unreachable,
        };
        try std.testing.expectEqualDeep(expected, testPrefix(&block, "---", .eof));
        try std.testing.expectEqual(@as(u16, 0), block.tableOffset());
    }
}
