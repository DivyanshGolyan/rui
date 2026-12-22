const std = @import("std");

const separator = "\xee\x88\x82";
const close = "\xee\x88\x81";
const lead = "\xee\x88\x80cite" ++ separator;

const open = "【";

pub const max_held = 256;

const Step = enum { pass, keep, drop, elide, reject };

const Move = struct { next: State, step: Step };
const reject_move: Move = .{ .next = .idle, .step = .reject };

const State = enum {
    idle,
    lead,
    id_start,
    id,
    mark_1,
    mark_2,
    printable,

    inline fn move(self: State, byte: u8, bytes: []const u8, drops: bool) Move {
        const held = bytes.len - 1;
        if (self != .idle and held == max_held) return reject_move;
        return switch (self) {
            .idle => if (byte == lead[0]) .{ .next = .lead, .step = .keep } else if (drops and byte == open[0]) .{ .next = .printable, .step = .keep } else .{ .next = .idle, .step = .pass },
            .lead => if (byte != lead[held]) reject_move else .{ .next = if (held + 1 == lead.len) .id_start else .lead, .step = .keep },
            .id_start => if (!idByte(byte)) reject_move else .{ .next = .id, .step = .keep },
            .id => if (idByte(byte)) .{ .next = .id, .step = .keep } else if (byte != separator[0]) reject_move else .{ .next = .mark_1, .step = .keep },
            .mark_1 => if (byte != separator[1]) reject_move else .{ .next = .mark_2, .step = .keep },
            .mark_2 => if (byte == separator[2]) .{ .next = .id_start, .step = .keep } else if (byte != close[2]) reject_move else .{ .next = .idle, .step = .drop },
            .printable => switch (printable(bytes)) {
                .keep => .{ .next = .printable, .step = .keep },
                .drop => .{ .next = .idle, .step = .elide },
                .reject => reject_move,
            },
        };
    }
};

const Run = struct { mark: u8 = 0, len: u8 = 0 };

const Phase = enum { indent, run, closing, text };

const Line = struct {
    fence: ?Run = null,
    run: Run = .{},
    phase: Phase = .indent,
    code: u8 = 0,
    ticks: u8 = 0,
    last: u8 = '\n',

    fn prose(self: *const Line) bool {
        return self.fence == null and self.openCode() == 0 and !(self.phase == .run and self.run.len >= 3);
    }

    fn openCode(self: *const Line) u8 {
        if (self.ticks == 0) return self.code;
        if (self.code == 0) return self.ticks;
        return if (self.code == self.ticks) 0 else self.code;
    }

    fn see(self: *Line, byte: u8) void {
        if (byte == '`') {
            self.ticks +|= 1;
        } else if (self.ticks != 0) {
            self.code = self.openCode();
            self.ticks = 0;
        }
        self.last = byte;
        self.phase = switch (self.phase) {
            .indent => switch (byte) {
                ' ', '\t', '>', '-', '*', '+', '0'...'9', '.', ')' => .indent,
                '`', '~' => opened: {
                    self.run = .{ .mark = byte, .len = 1 };
                    break :opened .run;
                },
                else => .text,
            },
            .run => if (byte == self.run.mark) longer: {
                self.run.len +|= 1;
                break :longer .run;
            } else self.endRun(byte),
            .closing => if (std.ascii.isWhitespace(byte)) .closing else .text,
            .text => .text,
        };
        if (byte != '\n') return;
        if (self.phase == .closing) self.fence = null;
        self.phase = .indent;
        self.code = 0;
    }

    fn endRun(self: *Line, byte: u8) Phase {
        if (self.run.len < 3) return .text;
        const fence = self.fence orelse {
            self.fence = self.run;
            return .text;
        };
        return if (self.run.mark == fence.mark and self.run.len >= fence.len and std.ascii.isWhitespace(byte)) .closing else .text;
    }
};

pub const Filter = struct {
    drop_printable: bool = false,
    state: State = .idle,
    line: Line = .{},
    swallow: bool = false,
    buf: [max_held + 1]u8 = undefined,
    anchor: u16 = 0,
    head: u16 = 0,
    tail: u16 = 0,

    pub fn unchangedPrefix(self: *Filter, bytes: []const u8, boundary: u8) []const u8 {
        if (self.state != .idle or self.swallow or (self.drop_printable and (self.line.phase != .text or self.line.ticks != 0))) return bytes[0..0];
        const stops: []const u8 = if (self.drop_printable) &.{ lead[0], boundary, open[0], '`', '~', '\n' } else &.{ lead[0], boundary };
        const end = std.mem.indexOfAny(u8, bytes, stops) orelse bytes.len;
        if (self.drop_printable and end != 0) self.line.last = bytes[end - 1];
        return bytes[0..end];
    }

    pub fn observe(self: *Filter, byte: u8) void {
        if (self.drop_printable) self.line.see(byte);
    }

    pub fn feed(self: *Filter, byte: u8, out: anytype) !void {
        self.buf[self.tail] = byte;
        self.tail += 1;
        try self.drain(out);
    }

    pub fn finish(self: *Filter, out: anytype) !void {
        while (self.state != .idle) {
            try self.reject(out);
            self.state = reject_move.next;
            try self.drain(out);
        }
    }

    fn drain(self: *Filter, out: anytype) !void {
        while (self.head < self.tail) {
            const byte = self.buf[self.head];
            switch (self.step(byte)) {
                .pass => {
                    if (self.swallow and byte == ' ') {
                        self.swallow = false;
                    } else try self.emit(byte, out);
                    self.head += 1;
                    self.anchor = self.head;
                },
                .keep => self.head += 1,
                .drop => {
                    self.head += 1;
                    self.anchor = self.head;
                },
                .elide => {
                    self.swallow = self.line.last == ' ' or self.line.last == '\n';
                    self.head += 1;
                    self.anchor = self.head;
                },
                .reject => try self.reject(out),
            }
        }
        if (self.state == .idle) {
            self.anchor = 0;
            self.head = 0;
            self.tail = 0;
        } else if (self.anchor != 0) {
            const held = self.tail - self.anchor;
            for (0..held) |at| self.buf[at] = self.buf[self.anchor + at];
            self.head -= self.anchor;
            self.tail = held;
            self.anchor = 0;
        }
    }

    fn reject(self: *Filter, out: anytype) !void {
        try self.emit(self.buf[self.anchor], out);
        self.anchor += 1;
        self.head = self.anchor;
    }

    fn emit(self: *Filter, byte: u8, out: anytype) !void {
        try out.put(byte);
        self.swallow = false;
        self.observe(byte);
    }

    fn step(self: *Filter, byte: u8) Step {
        const moved = self.state.move(byte, self.buf[self.anchor .. self.head + 1], self.drop_printable and self.line.prose());
        self.state = moved.next;
        return moved.step;
    }
};

fn idByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
}

const printable_limit = 96;
const Match = enum { keep, drop, reject };

fn printable(text: []const u8) Match {
    if (text.len > printable_limit) return .reject;
    const patterns = [_][]const []const u8{
        &.{ open, "†source】" },
        &.{ open, "†L", "】" },
        &.{ open, "†L", "-L", "】" },
    };
    for (patterns) |parts| {
        var rest = text;
        for (parts, 0..) |part, index| {
            if (rest.len == 0) return .keep;
            if (index != 0) {
                if (!std.ascii.isDigit(rest[0])) break;
                rest = std.mem.trimStart(u8, rest, "0123456789");
            }
            if (!std.mem.startsWith(u8, rest, part)) {
                if (std.mem.startsWith(u8, part, rest)) return .keep;
                break;
            }
            rest = rest[part.len..];
        } else if (rest.len == 0) return .drop;
    }
    return .reject;
}

const Collect = struct {
    items: [2 * max_held]u8 = undefined,
    len: usize = 0,

    pub fn put(self: *Collect, byte: u8) error{}!void {
        self.items[self.len] = byte;
        self.len += 1;
    }

    fn slice(self: *const Collect) []const u8 {
        return self.items[0..self.len];
    }
};

fn oracle(text: []const u8, out: *Collect) void {
    var at: usize = 0;
    while (at < text.len) {
        if (markerEnd(text, at)) |end| {
            at = end;
            continue;
        }
        out.put(text[at]) catch unreachable;
        at += 1;
    }
}

fn markerEnd(text: []const u8, start: usize) ?usize {
    if (!std.mem.startsWith(u8, text[start..], lead)) return null;
    var at = start + lead.len;
    while (true) {
        const id_start = at;
        while (at < text.len and std.mem.indexOfScalar(u8, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-", text[at]) != null) at += 1;
        if (at == id_start) return null;
        const rest = text[at..];
        if (std.mem.startsWith(u8, rest, close)) return if (at + close.len - start <= max_held) at + close.len else null;
        if (!std.mem.startsWith(u8, rest, separator)) return null;
        at += separator.len;
    }
}

fn expectFiltered(input: []const u8, expected: []const u8, split: usize, boundary: ?u8) !void {
    try expectDrawn(false, input, expected, split, boundary);
}

fn expectDrawn(drop_printable: bool, input: []const u8, expected: []const u8, split: usize, boundary: ?u8) !void {
    var actual: Collect = .{};
    var filter: Filter = .{ .drop_printable = drop_printable };
    for ([_][]const u8{ input[0..split], input[split..] }) |part| {
        var remaining = part;
        while (remaining.len > 0) {
            if (boundary) |stop| {
                const pass = filter.unchangedPrefix(remaining, stop);
                for (pass) |byte| try actual.put(byte);
                remaining = remaining[pass.len..];
                if (remaining.len == 0) break;
            }
            try filter.feed(remaining[0], &actual);
            remaining = remaining[1..];
        }
    }
    try filter.finish(&actual);
    try std.testing.expectEqualStrings(expected, actual.slice());
}

const Random = struct {
    state: u64,

    fn below(self: *Random, limit: usize) usize {
        self.state +%= 0x9e3779b97f4a7c15;
        var mixed = self.state;
        mixed = (mixed ^ (mixed >> 30)) *% 0xbf58476d1ce4e5b9;
        mixed = (mixed ^ (mixed >> 27)) *% 0x94d049bb133111eb;
        return @intCast((mixed ^ (mixed >> 31)) % limit);
    }
};

test "SUI-167 citation filtering removes only complete bounded markers across feeds" {
    const marker = "\u{e200}cite\u{e202}turn0search0\u{e202}turn0search1\u{e201}";
    const id: [256 - lead.len - close.len]u8 = @splat('x');
    const accepted = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "Rust is fast." ++ marker ++ "\nZig too.", .expected = "Rust is fast.\nZig too." },
        .{ .input = marker ++ marker, .expected = "" },
        .{ .input = "a\u{e200}cite\u{e202}x-y_1\u{e201}b", .expected = "ab" },
        .{ .input = "a\u{e200}cite\u{e202}x" ++ marker ++ "b", .expected = "a\u{e200}cite\u{e202}xb" },
        .{ .input = "\u{e200}cite" ++ marker, .expected = "\u{e200}cite" },
        .{ .input = "a" ++ lead ++ id[0 .. id.len - 1].* ++ close ++ "b", .expected = "ab" },
        .{ .input = "a" ++ lead ++ id ++ close ++ "b", .expected = "ab" },
    };
    const literal = [_][]const u8{
        "plain text\nsecond line",
        "a\u{e200}cx",
        "a\u{e200}cite\u{e202}\u{e201}b",
        "a\u{e200}cite\u{e201}b",
        "a\u{e200}cite\u{e202}x y\u{e201}b",
        "a\u{e200}cite\u{e202}x\u{e202}\u{e201}b",
        "a\u{e200}entity\u{e202}x\u{e201}b",
        "a\u{e200}citation\u{e202}x\u{e201}b",
        "a\u{e203}cite\u{e202}x\u{e201}b",
        "a\u{e200}cite\u{e202}\u{e9}\u{e201}b",
        "a\u{e200}cite\u{e202}t1\xee\x89b",
        "a\u{e200}cite\u{e202}t1\xee\x88x",
        "a\xff\xee\x88b\xee",
        "a" ++ lead ++ id ++ "x" ++ close ++ "b",
    };
    for ([_]?u8{ null, '\n' }) |boundary| {
        for (accepted) |case| {
            for (0..case.input.len + 1) |split| try expectFiltered(case.input, case.expected, split, boundary);
        }
        for (literal) |input| {
            for (0..input.len + 1) |split| try expectFiltered(input, input, split, boundary);
        }
        for (0..marker.len) |end| {
            const prefix = marker[0..end];
            for (0..prefix.len + 1) |split| try expectFiltered(prefix, prefix, split, boundary);
        }
    }
    for (0..marker.len) |index| {
        for (0..256) |byte| {
            var input = ("x\n" ++ marker ++ "\ny").*;
            input[2 + index] = @intCast(byte);
            var expected: Collect = .{};
            oracle(&input, &expected);
            try expectFiltered(&input, expected.slice(), 2 + index, '\n');
        }
    }

    const alphabet = [_]u8{ 'c', 'i', 't', 'e', 'a', '7', '-', '_', ' ', '\n', 0xee, 0x88, 0x80, 0x81, 0x82, 0x83, 0xc3, 0xa9 };
    var random: Random = .{ .state = 0x6d61726b };
    var text: [160]u8 = undefined;
    for (0..4000) |_| {
        const length = random.below(text.len + 1);
        var at: usize = 0;
        while (at < length) {
            const pick = random.below(10);
            const piece: []const u8 = if (pick < 4) lead else if (pick < 6) separator else if (pick < 8) close else &.{alphabet[random.below(alphabet.len)]};
            const count = @min(piece.len, length - at);
            @memcpy(text[at..][0..count], piece[0..count]);
            at += count;
        }
        var expected: Collect = .{};
        oracle(text[0..length], &expected);
        const split = random.below(length + 1);
        const boundary: u8 = @intCast(random.below(256));
        try expectFiltered(text[0..length], expected.slice(), split, null);
        try expectFiltered(text[0..length], expected.slice(), split, boundary);
    }
}

test "SUI-167 printable citations are dropped from prose and kept in code" {
    const private = "\u{e200}cite\u{e202}turn0\u{e201}";
    const digits: [printable_limit - "【†source】".len]u8 = @splat('0');
    const changed = [_]struct { []const u8, []const u8 }{
        .{ "a 【0†source】 b", "a b" },
        .{ "a【12†L003】b", "ab" },
        .{ "a 【4†L5-L67】.", "a ." },
        .{ "a【0†source】 b", "a b" },
        .{ "a 【0†source】  b", "a  b" },
        .{ "a 【0†source】\nb", "a \nb" },
        .{ "【0†source】 b", "b" },
        .{ "a\n【0†source】 b", "a\nb" },
        .{ "a 【0†source】【1†L2】 b", "a b" },
        .{ "a 【0†source】 【1†L2】 b", "a b" },
        .{ "【" ++ digits ++ "†source】", "" },
        .{ "【【0†source】", "【" },
        .{ "a 【0†source【2†L3】 b", "a 【0†source b" },
        .{ "`x 【0†source】` 【1†L2】", "`x 【0†source】` " },
        .{ "``【0†source】`` 【1†L2】 b", "``【0†source】`` b" },
        .{ "``a ` 【0†source】`` 【1†L2】 b", "``a ` 【0†source】`` b" },
        .{ "- ```\n  【0†source】\n  ```\n【0†source】 d", "- ```\n  【0†source】\n  ```\nd" },
        .{ "> 1. ~~~\n【0†source】\n~~~\n【0†source】 d", "> 1. ~~~\n【0†source】\n~~~\nd" },
        .{ "12 【0†source】 d", "12 d" },
        .{ "`unclosed 【0†source】\nb 【1†L2】 c", "`unclosed 【0†source】\nb c" },
        .{ "```\na 【0†source】\n```\nb 【1†L2】 c", "```\na 【0†source】\n```\nb c" },
        .{ "~~~\n【0†source】\n```\n【0†source】\n~~~\n【0†source】 d", "~~~\n【0†source】\n```\n【0†source】\n~~~\nd" },
        .{ "````\n```\n【0†source】\n`````\n【0†source】 d", "````\n```\n【0†source】\n`````\nd" },
        .{ "  ```\n【0†source】\n  ```  \n【0†source】 d", "  ```\n【0†source】\n  ```  \nd" },
        .{ "``\n【0†source】 d", "``\nd" },
        .{ "a ``` b\n【0†source】 d", "a ``` b\nd" },
        .{ "a 【0†source】" ++ private ++ " b", "a b" },
        .{ "a " ++ private ++ "【0†source】 b", "a b" },
        .{ private ++ " b", " b" },
        .{ "\u{e200}cite【0†source】 x", "\u{e200}cite x" },
    };
    const literal = [_][]const u8{
        "【†source】",
        "【１†source】",
        "【0‡source】",
        "【0†Source】",
        "【0†source ]",
        "【1†L】 b",
        "【1†L2-3】",
        "【1†L2-L】",
        "【1†L2-L３】",
        "【1†L2-L3-L4】",
        "【" ++ digits ++ "1†source】",
        "```python 【0†source】\n【0†source】",
        "```【0†source】\n",
        "~~~【0†source】",
        "```\n```x\n【0†source】\n```",
        "~~~\n~~\n【0†source】",
    };
    const marker = "【10†L5-L67】";
    for ([_]?u8{ null, '\n', ' ' }) |boundary| {
        for (changed) |case| {
            for (0..case[0].len + 1) |split| try expectDrawn(true, case[0], case[1], split, boundary);
        }
        for (literal) |text| {
            for (0..text.len + 1) |split| try expectDrawn(true, text, text, split, boundary);
        }
        for (0..marker.len) |end| {
            const prefix = "a " ++ marker;
            for (0..end + 3) |split| try expectDrawn(true, prefix[0 .. end + 2], prefix[0 .. end + 2], split, boundary);
        }
        for ([_][]const u8{ "a 【0†source】 b", marker, "```\n【0†source】\n```\n【0†source】 d" }) |text| {
            for (0..text.len + 1) |split| try expectDrawn(false, text, text, split, boundary);
        }
    }
}
