const std = @import("std");
const Text = @import("TerminalText.zig");
const protocol = @import("protocol.zig");

pub const heading_uri = "rui-tool";
pub const row_uri = "rui-tool-row";
pub const row_marker = Text.link_open ++ row_uri ++ Text.link_end ++ Text.link_close;
pub const output_uri = "rui-tool-output";
pub const more_uri = "rui-tool-more";
pub const heading_marker = Text.link_open ++ heading_uri ++ Text.link_end ++ Text.link_close;
pub const output_marker = Text.link_open ++ output_uri ++ Text.link_end ++ Text.link_close;
pub const more_marker = Text.link_open ++ more_uri ++ Text.link_end ++ Text.link_close;
pub const Marker = enum {
    heading,
    row,
    output,

    pub fn of(uri: []const u8) ?Marker {
        if (std.mem.eql(u8, uri, heading_uri)) return .heading;
        if (std.mem.eql(u8, uri, row_uri)) return .row;
        if (std.mem.eql(u8, uri, output_uri) or std.mem.eql(u8, uri, more_uri)) return .output;
        return null;
    }
};

pub const max_lines = 20;
pub const max_bytes = 8192;

pub const Output = struct {
    raw: [max_bytes]u8 = undefined,
    escaped: [max_bytes]u8 = undefined,
    length: usize = 0,
    line_length: usize = 0,
    line_overflow: bool = false,
    cut: bool = false,
    lines: u64 = 0,

    pub fn feed(self: *Output, bytes: []const u8) !void {
        for (bytes) |byte| self.printByte(byte);
    }

    fn printByte(self: *Output, byte: u8) void {
        if (byte == '\n') {
            self.keep(self.escaped[0..self.line_length], !self.line_overflow);
            self.line_length = 0;
            self.line_overflow = false;
        } else if (self.line_length < self.escaped.len) {
            self.escaped[self.line_length] = byte;
            self.line_length += 1;
        } else self.line_overflow = true;
    }

    fn endLine(self: *Output) void {
        if (self.line_length != 0 or self.line_overflow) self.keep(self.escaped[0..self.line_length], !self.line_overflow);
        self.line_length = 0;
        self.line_overflow = false;
    }

    fn keep(self: *Output, bytes: []const u8, whole: bool) void {
        self.lines += 1;
        if (self.cut) return;
        const count = @min(bytes.len, self.raw.len - self.length);
        @memcpy(self.raw[self.length..][0..count], bytes[0..count]);
        self.length += count;
        self.cut = !whole or count != bytes.len or self.length == self.raw.len;
        if (!self.cut) {
            self.raw[self.length] = '\n';
            self.length += 1;
        }
    }

    pub fn finish(self: *Output, sink: anytype) !void {
        self.endLine();
        if (self.lines == 0) return sink.feed(output_marker ++ "    \n");
        var at: usize = 0;
        var shown: u64 = 0;
        var budget: usize = max_bytes;
        while (at < self.length and shown < max_lines) {
            const end = std.mem.indexOfScalarPos(u8, self.raw[0..self.length], at, '\n') orelse self.length;
            if (end == self.length and self.cut) break;
            var writer = std.Io.Writer.fixed(self.escaped[0..budget]);
            var text: Text = .{ .mode = .multiline };
            text.feed(&writer, self.raw[at..end]) catch break;
            text.finish(&writer) catch break;
            try sink.feed(output_marker);
            try sink.feed("    ");
            try Text.writeBody(sink, writer.buffered());
            try Text.writeBody(sink, "\n");
            budget -= writer.buffered().len;
            shown += 1;
            at = end + 1;
        }
        if (self.lines > shown) {
            var buffer: [64]u8 = undefined;
            try sink.feed(more_marker ++ "    ");
            try sink.feed(try std.fmt.bufPrint(&buffer, "… {d} more lines\n", .{self.lines - shown}));
        }
    }
};

/// How a settled step ended. needs_you and active rows are not steps and break a run.
pub const Outcome = enum { ok, failed, other };

/// Two or more consecutive steps, as indices into the entries they were derived from.
pub const Group = struct {
    first: usize,
    last: usize,
    count: u32,
    failed: u32,
    seconds: u64,
};

/// The facts the run rules read from one row. A row's owner adapts its rows through Rows,
/// so this module never names the window that holds them.
pub const Row = struct {
    length: usize = 1,
    at: u64 = 0,
    step: ?Outcome = null,
};

/// A read-only sequence of rows. The owner supplies the lookup; of() adapts a slice.
pub const Rows = struct {
    context: *const anyopaque,
    count: usize,
    rowFn: *const fn (context: *const anyopaque, index: usize) Row,

    pub fn row(self: Rows, index: usize) Row {
        return self.rowFn(self.context, index);
    }

    pub fn of(items: []const Row) Rows {
        return .{ .context = @ptrCast(items.ptr), .count = items.len, .rowFn = struct {
            fn get(context: *const anyopaque, index: usize) Row {
                const base: [*]const Row = @ptrCast(@alignCast(context));
                return base[index];
            }
        }.get };
    }
};

/// The nearest earlier row that draws text; zero-length rows are provisional placeholders.
fn shownBefore(entries: Rows, index: usize) ?usize {
    var i = index;
    while (i > 0) {
        i -= 1;
        if (entries.row(i).length != 0) return i;
    }
    return null;
}

/// Seconds from the previous shown row's stamp to this step's. Stamps are the last acceptance,
/// so parallel siblings read 0 and model time is included.
pub fn stepSeconds(entries: Rows, index: usize) u64 {
    const before = shownBefore(entries, index) orelse return 0;
    return entries.row(index).at -| entries.row(before).at;
}

/// The run of steps containing a shown step row, or null when it is not a step or the run has fewer than two shown steps.
pub fn groupAround(entries: Rows, index: usize) ?Group {
    if (index >= entries.count) return null;
    const here = entries.row(index);
    if (here.length == 0 or here.step == null) return null;
    var first = index;
    var back = index;
    while (back > 0) {
        back -= 1;
        const prior = entries.row(back);
        if (prior.length == 0) continue;
        if (prior.step == null) break;
        first = back;
    }
    var last = index;
    var forward = index + 1;
    while (forward < entries.count) : (forward += 1) {
        const next = entries.row(forward);
        if (next.length == 0) continue;
        if (next.step == null) break;
        last = forward;
    }
    var count: u32 = 0;
    var failed: u32 = 0;
    for (first..last + 1) |i| {
        const member = entries.row(i);
        if (member.length == 0) continue;
        count += 1;
        if (member.step == .failed) failed += 1;
    }
    if (count < 2) return null;
    const base = if (shownBefore(entries, first)) |before| entries.row(before).at else entries.row(first).at;
    return .{ .first = first, .last = last, .count = count, .failed = failed, .seconds = entries.row(last).at -| base };
}

/// "48s", "4m" or "2h": one unit, truncated. Hours are clamped so the text fits the buffer.
pub fn span(seconds: u64, buffer: *[8]u8) []const u8 {
    if (seconds < 60) return std.fmt.bufPrint(buffer, "{d}s", .{seconds}) catch unreachable;
    if (seconds < 3600) return std.fmt.bufPrint(buffer, "{d}m", .{seconds / 60}) catch unreachable;
    return std.fmt.bufPrint(buffer, "{d}h", .{@min(seconds / 3600, 9_999_999)}) catch unreachable;
}

/// A bounded set of open keys. Its update is the only place an open state changes.
pub fn Folds(comptime Key: type) type {
    return struct {
        const Self = @This();
        pub const capacity = 64;
        pub const Msg = union(enum) { toggle: Key };

        keys: [capacity]Key = undefined,
        count: usize = 0,

        pub fn has(self: *const Self, key: Key) bool {
            for (self.keys[0..self.count]) |item| if (std.meta.eql(item, key)) return true;
            return false;
        }

        pub fn full(self: *const Self) bool {
            return self.count == capacity;
        }

        /// Opening past capacity is refused; closing never fails.
        pub fn update(self: Self, msg: Msg) error{Full}!Self {
            var next = self;
            switch (msg) {
                .toggle => |key| {
                    for (next.keys[0..next.count], 0..) |item, i| {
                        if (!std.meta.eql(item, key)) continue;
                        std.mem.copyForwards(Key, next.keys[i..], next.keys[i + 1 .. next.count]);
                        next.count -= 1;
                        return next;
                    }
                    if (next.full()) return error.Full;
                    next.keys[next.count] = key;
                    next.count += 1;
                },
            }
            return next;
        }
    };
}

test "tool fold groups finished steps and splits on rows that are not steps" {
    const run = [_]Row{ .{ .at = 10, .step = null }, .{ .at = 20, .step = .ok }, .{ .at = 30, .step = .ok }, .{ .at = 40, .step = .failed }, .{ .at = 50, .step = .other }, .{ .at = 60, .step = null } };
    const group = groupAround(Rows.of(run[0..]), 1).?;
    try std.testing.expectEqual(@as(usize, 1), group.first);
    try std.testing.expectEqual(@as(usize, 4), group.last);
    try std.testing.expectEqual(@as(u32, 4), group.count);
    try std.testing.expectEqual(@as(u32, 1), group.failed);
    try std.testing.expectEqual(@as(u64, 40), group.seconds);
    try std.testing.expectEqual(@as(?Group, null), groupAround(Rows.of(run[0..]), 0));

    const single = [_]Row{ .{ .at = 10, .step = null }, .{ .at = 20, .step = .ok }, .{ .at = 30, .step = null } };
    try std.testing.expectEqual(@as(?Group, null), groupAround(Rows.of(single[0..]), 1));

    const split = [_]Row{ .{ .at = 10, .step = .ok }, .{ .at = 20, .step = .ok }, .{ .at = 25, .step = null }, .{ .at = 30, .step = .ok }, .{ .at = 40, .step = .ok } };
    const before = groupAround(Rows.of(split[0..]), 0).?;
    try std.testing.expectEqual(@as(usize, 1), before.last);
    const after = groupAround(Rows.of(split[0..]), 4).?;
    try std.testing.expectEqual(@as(usize, 3), after.first);
    try std.testing.expectEqual(@as(?Group, null), groupAround(Rows.of(split[0..]), 2));

    const placeholder = [_]Row{ .{ .at = 10, .step = .ok }, .{ .at = 15, .step = .ok, .length = 0 }, .{ .at = 20, .step = .ok } };
    const inside = groupAround(Rows.of(placeholder[0..]), 2).?;
    try std.testing.expectEqual(@as(usize, 0), inside.first);
    try std.testing.expectEqual(@as(u32, 2), inside.count);
    try std.testing.expectEqual(@as(u64, 10), inside.seconds);

    const top = [_]Row{ .{ .at = 10, .step = .ok }, .{ .at = 20, .step = .ok } };
    const edge = groupAround(Rows.of(top[0..]), 0).?;
    try std.testing.expectEqual(@as(u64, 10), edge.seconds);
    try std.testing.expectEqual(@as(u64, 0), stepSeconds(Rows.of(top[0..]), 0));
    try std.testing.expectEqual(@as(u64, 10), stepSeconds(Rows.of(top[0..]), 1));
}

test "tool fold counts every finished step and never counts a stopped one as failed" {
    const many = [_]Row{ .{ .at = 0, .step = .ok }, .{ .at = 5, .step = .ok }, .{ .at = 9, .step = .ok }, .{ .at = 30, .step = .ok }, .{ .at = 31, .step = null } };
    const group = groupAround(Rows.of(many[0..]), 2).?;
    try std.testing.expectEqual(@as(usize, 0), group.first);
    try std.testing.expectEqual(@as(usize, 3), group.last);
    try std.testing.expectEqual(@as(u32, 4), group.count);
    try std.testing.expectEqual(@as(u32, 0), group.failed);
    try std.testing.expectEqual(@as(u64, 30), group.seconds);

    const stopped = [_]Row{ .{ .at = 0, .step = .ok }, .{ .at = 4, .step = .other }, .{ .at = 8, .step = .other } };
    const halted = groupAround(Rows.of(stopped[0..]), 1).?;
    try std.testing.expectEqual(@as(u32, 3), halted.count);
    try std.testing.expectEqual(@as(u32, 0), halted.failed);
}

test "tool fold skips placeholder rows inside a run and measures a top-edge group from its first step" {
    const run = [_]Row{ .{ .at = 10, .step = .ok }, .{ .at = 12, .step = .ok, .length = 0 }, .{ .at = 20, .step = .failed }, .{ .at = 50, .step = .ok } };
    try std.testing.expect(groupAround(Rows.of(run[0..]), 1) == null);
    const group = groupAround(Rows.of(run[0..]), 3).?;
    try std.testing.expectEqual(@as(usize, 0), group.first);
    try std.testing.expectEqual(@as(usize, 3), group.last);
    try std.testing.expectEqual(@as(u32, 3), group.count);
    try std.testing.expectEqual(@as(u32, 1), group.failed);
    try std.testing.expectEqual(@as(u64, 40), group.seconds);
}

test "tool fold span uses one unit at each boundary" {
    var buffer: [8]u8 = undefined;
    try std.testing.expectEqualStrings("0s", span(0, &buffer));
    try std.testing.expectEqualStrings("59s", span(59, &buffer));
    try std.testing.expectEqualStrings("1m", span(60, &buffer));
    try std.testing.expectEqualStrings("59m", span(3599, &buffer));
    try std.testing.expectEqualStrings("1h", span(3600, &buffer));
    try std.testing.expectEqualStrings("9999999h", span(std.math.maxInt(u64), &buffer));
}

test "tool fold open set toggles keys and refuses an open past capacity" {
    var folds: Folds(u64) = .{};
    folds = try folds.update(.{ .toggle = 7 });
    try std.testing.expect(folds.has(7));
    folds = try folds.update(.{ .toggle = 7 });
    try std.testing.expect(!folds.has(7));
    var key: u64 = 0;
    while (!folds.full()) : (key += 1) folds = try folds.update(.{ .toggle = key });
    try std.testing.expectError(error.Full, folds.update(.{ .toggle = 1000 }));
    folds = try folds.update(.{ .toggle = 0 });
    try std.testing.expect(!folds.has(0) and folds.has(1) and folds.count == Folds(u64).capacity - 1);
}

test "tool display preserves stored envelopes and literal delimiters across every read split" {
    const Sink = struct {
        writer: *std.Io.Writer,
        pub fn feed(self: @This(), bytes: []const u8) !void {
            try self.writer.writeAll(bytes);
        }
    };
    const output = try std.testing.allocator.create(Output);
    defer std.testing.allocator.destroy(output);
    const cases = [_]struct { bytes: []const u8, expected: []const u8 }{
        .{ .bytes = "Bash failed. Exit code: 1.\nstdout tail:\nstderr tail:\n[earlier output omitted]\nFull stdout: literal\nFull stderr: literal\n", .expected = output_marker ++ "    Bash failed. Exit code: 1.\n" ++ output_marker ++ "    stdout tail:\n" ++ output_marker ++ "    stderr tail:\n" ++ output_marker ++ "    [earlier output omitted]\n" ++ output_marker ++ "    Full stdout: literal\n" ++ output_marker ++ "    Full stderr: literal\n" },
        .{ .bytes = "Bash succeeded. Exit code: 0.\nstdout:\nhead\n[123 bytes left out]\ntail\nstderr:\nerr\nFull stdout: literal\n", .expected = output_marker ++ "    Bash succeeded. Exit code: 0.\n" ++ output_marker ++ "    stdout:\n" ++ output_marker ++ "    head\n" ++ output_marker ++ "    [123 bytes left out]\n" ++ output_marker ++ "    tail\n" ++ output_marker ++ "    stderr:\n" ++ output_marker ++ "    err\n" ++ output_marker ++ "    Full stdout: literal\n" },
        .{ .bytes = "a different tool\nBash succeeded. Exit code: 0.\nstderr tail:\nliteral", .expected = output_marker ++ "    a different tool\n" ++ output_marker ++ "    Bash succeeded. Exit code: 0.\n" ++ output_marker ++ "    stderr tail:\n" ++ output_marker ++ "    literal\n" },
        .{ .bytes = "out\n\nerr\n", .expected = output_marker ++ "    out\n" ++ output_marker ++ "    \n" ++ output_marker ++ "    err\n" },
        .{ .bytes = "", .expected = output_marker ++ "    \n" },
        .{ .bytes = "\x1b[2J", .expected = output_marker ++ "    \\x1b[2J\n" },
    };
    var rendered: [32768]u8 = undefined;
    for (cases) |case| {
        for (0..case.bytes.len + 1) |split| {
            output.* = .{};
            try output.feed(case.bytes[0..split]);
            try output.feed(case.bytes[split..]);
            var writer = std.Io.Writer.fixed(&rendered);
            try output.finish(Sink{ .writer = &writer });
            try std.testing.expectEqualStrings(case.expected, writer.buffered());
        }
        output.* = .{};
        for (case.bytes) |byte| try output.feed(&.{byte});
        var writer = std.Io.Writer.fixed(&rendered);
        try output.finish(Sink{ .writer = &writer });
        try std.testing.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "tool display bounds stored raw escaped and line prefixes without parsing" {
    const Sink = struct {
        writer: *std.Io.Writer,
        pub fn feed(self: @This(), bytes: []const u8) !void {
            try self.writer.writeAll(bytes);
        }
    };
    const output = try std.testing.allocator.create(Output);
    defer std.testing.allocator.destroy(output);
    const lines: [32 * 5]u8 = @bitCast(@as([32][5]u8, @splat("line\n".*)));
    const envelope = "Bash succeeded. Exit code: 0.\nstdout tail:\n" ++ lines;
    const long = @as([max_bytes + 1]u8, @splat('x')) ++ "\nsecond\n";
    const escaped = @as([3000]u8, @splat(0x1b)) ++ "\nsecond\n";
    var rendered: [32768]u8 = undefined;
    for ([_][]const u8{ &lines, envelope, long, escaped }, 0..) |bytes, case_index| {
        for ([_]usize{ 1, 257, 8192 }) |chunk| {
            output.* = .{};
            var at: usize = 0;
            while (at < bytes.len) {
                const end = @min(at + chunk, bytes.len);
                try output.feed(bytes[at..end]);
                at = end;
            }
            var writer = std.Io.Writer.fixed(&rendered);
            try output.finish(Sink{ .writer = &writer });
            if (case_index == 0) {
                try std.testing.expectEqual(@as(usize, max_lines), std.mem.count(u8, writer.buffered(), output_marker ++ "    line\n"));
                try std.testing.expect(std.mem.endsWith(u8, writer.buffered(), more_marker ++ "    … 12 more lines\n"));
            } else if (case_index == 1) {
                try std.testing.expect(std.mem.startsWith(u8, writer.buffered(), output_marker ++ "    Bash succeeded. Exit code: 0.\n" ++ output_marker ++ "    stdout tail:\n"));
                try std.testing.expectEqual(@as(usize, max_lines - 2), std.mem.count(u8, writer.buffered(), output_marker ++ "    line\n"));
                try std.testing.expect(std.mem.endsWith(u8, writer.buffered(), more_marker ++ "    … 14 more lines\n"));
            } else try std.testing.expectEqualStrings(more_marker ++ "    … 2 more lines\n", writer.buffered());
        }
    }
}
