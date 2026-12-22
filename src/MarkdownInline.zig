const std = @import("std");
const Backticks = @import("MarkdownCode.zig");
const Inline = @This();
const MarkdownLink = @import("markdown_link.zig");

pub const limit = 256;
pub const Bits = [limit / 8]u8;

const Emphasis = struct {
    marker: u8,
    left: u8,
    width: u3 = 1,
    closer: u3 = 0,
    opening: bool = true,
    links: union(enum) {
        search_from: u8,
        deferred: struct { start: u8, marker: u8 },
    } = .{ .search_from = 0 },

    fn closes(self: Emphasis, following: u8) bool {
        if (self.closer != self.width) return false;
        if (self.marker == '*') return self.width != 3 or leftFlanking(following, self.left);
        return !std.ascii.isWhitespace(self.left) and underscoreBoundary(following);
    }
};

run: union(enum) { prose, emphasis: Emphasis, code } = .prose,
retention: enum { candidate, literal } = .candidate,
ticks: Backticks = .{},
code_start: usize = 0,
previous: u8 = ' ',
escape_next: bool = false,
literal_run: ?u8 = null,

pub const Input = union(enum) {
    byte: Byte,
    literal_byte: u8,
    reset_context: u8,
    label_neighbor: LabelNeighbor,
    span_end: Boundary,
};

const Boundary = enum { prose, label };
const LabelNeighbor = enum(u8) { bang = '!', bracket = '[', alt_end = ']' };
const Byte = struct { value: u8, literal_ticks: bool, literal_emphasis: bool = false, code_bytes: ?*const Bits = null };
const Code = struct { start: usize, width: usize };
const Replay = struct { end_of_opener: usize, emit_prefix: bool };

pub const Effect = union(enum) {
    done,
    prose,
    label_opener,
    text,
    append,
    overflow,
    reject_run,
    emit_literal,
    emit_unmatched_emphasis,
    render_emphasis: u3,
    render_code: usize,
    mark_code: Code,
    replay_code: Replay,
    replay_links: struct { width: u3, literal_emphasis: bool },
    retry_emphasis: u8,
};

pub const Step = struct {
    effect: Effect,
    again: bool = false,
};

pub inline fn plainByte(self: *Inline, byte: u8) bool {
    if (self.run != .prose or self.escape_next or self.literal_run != null) return false;
    switch (byte) {
        '\\', '*', '_', '`' => return false,
        else => {
            self.previous = byte;
            return true;
        },
    }
}

pub inline fn step(self: *Inline, input: Input, span: []const u8) Step {
    switch (input) {
        .byte => |byte| return self.push(byte, span),
        .literal_byte => |byte| self.previous = byte,
        .reset_context => |previous| {
            self.previous = previous;
            self.escape_next = false;
            self.literal_run = null;
        },
        .label_neighbor => |neighbor| {
            if (self.endTicks()) |effect| return .{ .effect = effect, .again = true };
            if (neighbor != .alt_end and (self.escape_next or self.ticks.active())) return .{ .effect = .done };
            if (self.closeEmphasisBefore(@backingInt(neighbor))) |effect| return .{ .effect = effect, .again = true };
            if (neighbor != .alt_end) return .{ .effect = .label_opener };
            if (self.run == .emphasis) self.run.emphasis.closer = 0;
        },
        .span_end => |boundary| return self.endSpan(boundary, span),
    }
    return .{ .effect = .done };
}

fn push(self: *Inline, input: Byte, span: []const u8) Step {
    const retained = span.len;
    const byte = input.value;
    if (self.run == .emphasis and self.run.emphasis.links == .deferred) return .{ .effect = .append };
    if (byte != '`') {
        if (self.endTicks()) |effect| return .{ .effect = effect, .again = true };
    }
    if (self.closeEmphasisBefore(byte)) |effect| return .{ .effect = effect, .again = true };
    if (self.run == .emphasis and byte != self.run.emphasis.marker) {
        const emphasis = &self.run.emphasis;
        emphasis.closer = 0;
        if (emphasis.opening and (emphasis.marker == '_' or emphasis.width == 3) and !leftFlanking(emphasis.left, byte)) {
            self.clearRun();
            return .{ .effect = .emit_literal, .again = true };
        }
    }

    const previous = self.previous;
    self.previous = byte;
    if (self.literal_run) |marker| {
        if (byte == marker) return .{ .effect = .text };
        self.literal_run = null;
    }

    const escaped = self.escapedBy(byte);
    const tick = byte == '`' and !input.literal_ticks;
    if (self.run == .prose) {
        if (escaped or byte == '\\') return .{ .effect = .text };
        if (byte == '_' and !underscoreBoundary(previous)) {
            self.literal_run = '_';
            return .{ .effect = .text };
        }
        if (byte == '*' or byte == '_') {
            if (input.literal_emphasis) return .{ .effect = .text };
            self.run = .{ .emphasis = .{ .marker = byte, .left = previous } };
        } else if (tick) {
            self.run = .code;
            self.ticks.tick();
        } else return .{ .effect = .prose };
        return .{ .effect = .append };
    }

    if (self.run == .emphasis) {
        const emphasis = &self.run.emphasis;
        if (escaped) emphasis.closer = 0;
        if (emphasis.opening and byte == emphasis.marker) {
            if (emphasis.width == 3) return .{ .effect = self.rejectRun(byte) };
            emphasis.width += 1;
            return .{ .effect = .append };
        }
        emphasis.opening = false;
        const eligible = !escaped and !self.ticks.active();
        if (self.retention == .literal and eligible and !tick and byte != emphasis.marker) return .{ .effect = .prose };
        if (self.retention == .candidate and eligible and (byte == emphasis.marker or tick) and retained < limit) {
            if (input.code_bytes) |bits| if (pendingLinkStart(span, bits, emphasis.links.search_from)) |start| {
                emphasis.links = .{ .deferred = .{ .start = @intCast(start), .marker = @intCast(retained) } };
                return .{ .effect = .append };
            };
        }
        if (eligible and byte == emphasis.marker) {
            if (emphasis.closer == 0) emphasis.left = previous;
            emphasis.closer = @min(emphasis.closer + 1, 4);
            if (emphasis.marker == '*' and emphasis.closer > emphasis.width) return .{ .effect = self.rejectRun(byte) };
        }
    }
    if (!escaped and tick) {
        if (!self.ticks.active()) self.code_start = retained;
        self.ticks.tick();
    }
    if (self.retention == .literal) return .{ .effect = .text };
    if (retained < limit) return .{ .effect = .append };
    self.retention = .literal;
    return .{ .effect = .overflow };
}

pub fn streamingCode(self: *const Inline) bool {
    return self.retention == .literal and self.ticks.active();
}

pub fn streamingEmphasis(self: *const Inline) bool {
    return self.run == .emphasis and self.retention == .literal;
}

pub fn restartEmphasis(self: *Inline) u3 {
    const emphasis = self.run.emphasis;
    self.* = .{
        .run = .{ .emphasis = .{ .marker = emphasis.marker, .width = emphasis.width, .left = emphasis.marker, .opening = false } },
        .previous = emphasis.marker,
        .retention = .literal,
    };
    return emphasis.width;
}

pub fn beforeCloser(self: *const Inline, bytes: []const u8) usize {
    if (!self.streamingEmphasis()) return bytes.len;
    var emphasis = self.run.emphasis;
    const text = std.mem.trimEnd(u8, bytes, &.{emphasis.marker});
    if (text.len == 0 or bytes.len - text.len != emphasis.width) return bytes.len;
    emphasis.left = text[text.len - 1];
    emphasis.closer = emphasis.width;
    return if (emphasis.closes(' ')) text.len else bytes.len;
}

pub fn bit(bits: *const Bits, index: usize) bool {
    return bits[index / 8] & (@as(u8, 1) << @intCast(index % 8)) != 0;
}

pub fn nextOpener(span: []const u8, code_bytes: *const Bits, from: usize) ?usize {
    var pos = from;
    while (pos < span.len) : (pos += 1) {
        if (bit(code_bytes, pos)) continue;
        switch (span[pos]) {
            '\\' => pos += 1,
            '[', '!', '<' => return pos,
            else => {},
        }
    }
    return null;
}

fn pendingLinkStart(span: []const u8, code_bytes: *const Bits, from: usize) ?usize {
    var cursor = from;
    while (nextOpener(span, code_bytes, cursor)) |start| {
        switch (MarkdownLink.scan(span[start..], .top_level, false)) {
            .pending_label, .pending_destination => return start,
            .matched => |link| cursor = start + link.end,
            .rejected => cursor = start + 1,
        }
    }
    return null;
}

pub fn settleLink(self: *Inline, span: []const u8, final: bool) ?u8 {
    if (self.run != .emphasis or self.run.emphasis.links != .deferred) return null;
    const emphasis = &self.run.emphasis;
    const deferred = emphasis.links.deferred;
    const settled = final or span.len == limit;
    switch (MarkdownLink.scan(span[deferred.start..], .top_level, settled)) {
        .matched => |link| {
            const end = deferred.start + link.end;
            emphasis.links = .{ .search_from = @intCast(end - 1) };
            self.previous = span[end - 1];
            if (end == span.len) return null;
            return @intCast(end);
        },
        .pending_label, .pending_destination => if (!settled) return null,
        .rejected => {},
    }
    emphasis.links = .{ .search_from = deferred.start + 1 };
    self.previous = span[deferred.marker - 1];
    return deferred.marker;
}

fn escapedBy(self: *Inline, byte: u8) bool {
    const active = self.run != .code and !self.ticks.active();
    const escaped = active and self.escape_next;
    self.escape_next = active and !escaped and byte == '\\';
    return escaped;
}

fn endTicks(self: *Inline) ?Effect {
    if (self.run == .code and self.ticks.width == 0 and self.ticks.run > limit) {
        self.clearRun();
        return .emit_literal;
    }
    if (!self.ticks.endRun()) return null;
    if (self.run == .code) return self.complete(.{ .render_code = self.ticks.width });
    const code: Code = .{ .start = self.code_start, .width = self.ticks.width };
    self.ticks = .{};
    return if (self.retention == .candidate) .{ .mark_code = code } else null;
}

fn closeEmphasisBefore(self: *Inline, following: u8) ?Effect {
    if (self.run != .emphasis) return null;
    const emphasis = self.run.emphasis;
    if (following == emphasis.marker or !emphasis.closes(following)) return null;
    return self.complete(.{ .render_emphasis = emphasis.width });
}

fn recoverLinks(self: *Inline, span: []const u8) ?Effect {
    if (self.run == .emphasis and self.retention == .candidate) {
        const width = self.run.emphasis.width;
        const suffix = span[width..];
        const explicit = std.mem.indexOfAny(u8, suffix, "[<") != null;
        if (explicit or std.mem.indexOfScalar(u8, suffix, '/') != null) {
            self.clearRun();
            self.previous = span[width - 1];
            return .{ .replay_links = .{ .width = width, .literal_emphasis = !explicit } };
        }
    }
    return null;
}

fn endSpan(self: *Inline, boundary: Boundary, span: []const u8) Step {
    if (self.settleLink(span, true)) |marker| return .{ .effect = .{ .retry_emphasis = marker }, .again = true };
    if (self.endTicks()) |effect| return .{ .effect = effect, .again = true };
    if (self.ticks.active() and self.retention == .candidate) {
        const replay: Replay = .{ .end_of_opener = self.code_start + self.ticks.width, .emit_prefix = self.run == .code };
        if (replay.emit_prefix) self.clearRun() else self.ticks = .{};
        self.previous = '`';
        return .{ .effect = .{ .replay_code = replay }, .again = true };
    }
    if (self.closeEmphasisBefore(' ')) |effect| return .{ .effect = effect };
    if (boundary == .prose) {
        if (self.recoverLinks(span)) |effect| return .{ .effect = effect, .again = true };
    }
    const effect: Effect = if (self.run == .emphasis and self.retention == .candidate) .emit_unmatched_emphasis else .emit_literal;
    self.clearRun();
    return .{ .effect = effect };
}

pub fn literalTicks(self: Inline, suffix: []const u8) usize {
    if (suffix[0] != '`' or self.escape_next or self.ticks.active() or Backticks.matchingEnd(suffix) != null) return 0;
    return Backticks.runWidth(suffix);
}

fn complete(self: *Inline, effect: Effect) Effect {
    const retained = self.retention == .candidate;
    self.clearRun();
    return if (retained) effect else .emit_literal;
}

fn rejectRun(self: *Inline, marker: u8) Effect {
    self.clearRun();
    self.literal_run = marker;
    return .reject_run;
}

fn clearRun(self: *Inline) void {
    self.* = .{ .previous = self.previous, .literal_run = self.literal_run };
}

fn leftFlanking(previous: u8, following: u8) bool {
    return !std.ascii.isWhitespace(following) and
        (!std.ascii.isPunctuation(following) or underscoreBoundary(previous));
}

fn underscoreBoundary(byte: u8) bool {
    return std.ascii.isWhitespace(byte) or std.ascii.isPunctuation(byte);
}

fn expectBytes(self: *Inline, bytes: []const u8, expected: Effect) !void {
    for (bytes, 0..) |byte, index| {
        const input: Input = .{ .byte = .{ .value = byte, .literal_ticks = false } };
        try std.testing.expectEqual(Step{ .effect = expected }, self.step(input, bytes[0..index]));
    }
}

test "inline delimiter recovery settles equal widths on both boundaries without consuming the next input" {
    for ("*_`") |marker| {
        const widest: usize = if (marker == '`') (limit - 1) / 2 else 3;
        for (1..widest + 1) |width| {
            for ([_]usize{ limit - 1, limit, limit + 1, limit + width }) |length| {
                var source: [limit + (limit - 1) / 2]u8 = @splat('a');
                const bytes = source[0..length];
                @memset(bytes[0..width], marker);
                @memset(bytes[bytes.len - width ..], marker);
                for ([_]Boundary{ .prose, .label }) |boundary| {
                    var state: Inline = .{};
                    const retained = bytes[0..@min(limit, length)];
                    try expectBytes(&state, retained, .append);
                    for (bytes[retained.len..], 0..) |byte, index| {
                        const input: Input = .{ .byte = .{ .value = byte, .literal_ticks = false } };
                        const effect: Effect = if (index == 0) .overflow else .text;
                        try std.testing.expectEqualDeep(Step{ .effect = effect }, state.step(input, if (index == 0) retained else ""));
                    }
                    const effect: Effect = if (length > limit) .emit_literal else if (marker == '`')
                        .{ .render_code = width }
                    else
                        .{ .render_emphasis = @intCast(width) };
                    try std.testing.expectEqualDeep(Step{ .effect = effect, .again = marker == '`' }, state.step(.{ .span_end = boundary }, if (length > limit) "" else retained));
                    const next: Input = .{ .byte = .{ .value = 'x', .literal_ticks = false } };
                    try std.testing.expectEqualDeep(Step{ .effect = .prose }, state.step(next, ""));
                }
            }
        }
    }
}

test "inline delimiter recovery settles a complete span before handing an unescaped neighbor to label parsing" {
    const cases = [_]struct { span: []const u8, effect: Effect }{
        .{ .span = "_a\\_b_", .effect = .{ .render_emphasis = 1 } },
        .{ .span = "**a\\*b**", .effect = .{ .render_emphasis = 2 } },
        .{ .span = "***a***", .effect = .{ .render_emphasis = 3 } },
        .{ .span = "``a`]``", .effect = .{ .render_code = 2 } },
    };
    for (cases) |case| {
        for ([_]LabelNeighbor{ .bang, .bracket, .alt_end }) |neighbor| {
            const input: Input = .{ .label_neighbor = neighbor };
            const next: Effect = if (neighbor == .alt_end) .done else .label_opener;
            var state: Inline = .{};
            try expectBytes(&state, case.span, .append);
            try std.testing.expectEqualDeep(Step{ .effect = case.effect, .again = true }, state.step(input, case.span));
            try std.testing.expectEqualDeep(Step{ .effect = next }, state.step(input, ""));

            const slash: Input = .{ .byte = .{ .value = '\\', .literal_ticks = false } };
            try std.testing.expectEqualDeep(Step{ .effect = .text }, state.step(slash, ""));
            try std.testing.expectEqualDeep(Step{ .effect = .done }, state.step(input, ""));
            const escaped: Input = .{ .byte = .{ .value = @backingInt(neighbor), .literal_ticks = false } };
            try std.testing.expectEqualDeep(Step{ .effect = .text }, state.step(escaped, ""));
        }
    }
}

test "inline delimiter recovery retries abandoned code and replays link candidates only in prose" {
    const cases = [_]struct { suffix: []const u8, has_link_candidate: bool, literal_emphasis: bool = false }{
        .{ .suffix = "plain text", .has_link_candidate = false },
        .{ .suffix = "/tmp/demo.zig", .has_link_candidate = true, .literal_emphasis = true },
        .{ .suffix = "[ok](/p)", .has_link_candidate = true },
        .{ .suffix = "![ok](/p)", .has_link_candidate = true },
        .{ .suffix = "<https://x.test>", .has_link_candidate = true },
        .{ .suffix = "\\[ok](/p)", .has_link_candidate = true },
    };
    inline for (.{ "`", "``", "`````" }) |ticks| {
        inline for (.{ "*", "__", "***", "___" }) |emphasis| {
            inline for (cases) |case| {
                const span = ticks ++ " " ++ emphasis ++ "x " ++ case.suffix;
                for ([_]Boundary{ .prose, .label }) |boundary| {
                    const end: Input = .{ .span_end = boundary };
                    var state: Inline = .{};
                    try expectBytes(&state, span, .append);
                    try std.testing.expectEqualDeep(Step{ .effect = .{ .replay_code = .{ .end_of_opener = ticks.len, .emit_prefix = true } }, .again = true }, state.step(end, span));
                    const space: Input = .{ .byte = .{ .value = ' ', .literal_ticks = false } };
                    try std.testing.expectEqualDeep(Step{ .effect = .prose }, state.step(space, ""));
                    const replayed = span[ticks.len + 1 ..];
                    try expectBytes(&state, replayed, .append);
                    const expected: Step = if (boundary == .prose and case.has_link_candidate)
                        .{ .effect = .{ .replay_links = .{ .width = emphasis.len, .literal_emphasis = case.literal_emphasis } }, .again = true }
                    else
                        .{ .effect = .emit_unmatched_emphasis };
                    try std.testing.expectEqualDeep(expected, state.step(end, replayed));
                }
            }
        }
    }
}
