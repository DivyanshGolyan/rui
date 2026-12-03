const std = @import("std");

pub const Label = struct {
    depth: u16 = 0,
    ticks: u16 = 0,
    opening_ticks: u16 = 0,
    escaped: bool = false,
    nested_close: bool = false,
    literal_ticks: bool = false,

    const Result = enum { hold, complete, reject };

    pub fn hasOpenCode(self: Label) bool {
        return self.opening_ticks != 0;
    }

    pub fn useCodeLookahead(self: *Label, suffix: []const u8) void {
        if (self.opening_ticks != 0 or self.ticks != 0 or self.escaped or self.literal_ticks) return;
        const width = tickRun(suffix);
        var rest = suffix[width..];
        while (std.mem.indexOfScalar(u8, rest, '`')) |at| {
            const next = tickRun(rest[at..]);
            if (next == width) return;
            rest = rest[at + next ..];
        }
        self.literal_ticks = true;
    }

    fn tickRun(bytes: []const u8) usize {
        for (bytes, 0..) |byte, index| if (byte != '`') return index;
        return bytes.len;
    }

    pub fn push(self: *Label, byte: u8, image: bool) Result {
        if (self.literal_ticks and byte == '`') return .hold;
        self.literal_ticks = false;
        if (byte == '`' and !self.escaped) {
            self.ticks += 1;
            self.nested_close = false;
            return .hold;
        }
        if (self.ticks != 0) {
            if (self.opening_ticks == 0) self.opening_ticks = self.ticks else if (self.opening_ticks == self.ticks) self.opening_ticks = 0;
            self.ticks = 0;
        }
        if (self.opening_ticks != 0) return .hold;
        const escaped = self.escaped and punctuation(byte);
        self.escaped = !escaped and byte == '\\';
        const nested_close = self.nested_close;
        self.nested_close = false;
        if (escaped) return .hold;
        switch (byte) {
            '[' => self.depth += 1,
            ']' => {
                if (self.depth == 0) return .complete;
                self.depth -= 1;
                self.nested_close = true;
            },
            '(' => if (nested_close and !image) return .reject,
            else => {},
        }
        return .hold;
    }
};

pub const Destination = struct {
    const Range = struct { start: u16, end: u16 };
    const Phase = enum { leading, bare, angle, after_angle, gap, title, after_title };
    const Result = union(enum) { hold, complete: Range, reject };

    phase: Phase = .leading,
    start: u16 = 0,
    end: u16 = 0,
    depth: u16 = 0,
    escaped: bool = false,
    title_close: u8 = 0,

    /// Offsets refer to the caller's bounded candidate. The closing `)` is not in the range.
    pub fn push(self: *Destination, offset: u16, byte: u8) Result {
        if (byte < ' ' and byte != '\t' or byte == 0x7f) return .reject;
        const space = byte == ' ' or byte == '\t';
        if (self.phase == .leading) {
            if (space) return .hold;
            self.start = offset;
            if (byte == '<') {
                self.start += 1;
                self.phase = .angle;
                return .hold;
            }
            self.phase = .bare;
        }
        const escaped = self.escaped and punctuation(byte);
        self.escaped = !escaped and byte == '\\';
        switch (self.phase) {
            .leading => unreachable,
            .bare => {
                if (escaped) return .hold;
                if (space) {
                    if (self.depth != 0) return .reject;
                    self.end = offset;
                    self.phase = .gap;
                } else if (byte == '(') {
                    self.depth += 1;
                } else if (byte == ')') {
                    if (self.depth == 0) return .{ .complete = .{ .start = self.start, .end = offset } };
                    self.depth -= 1;
                }
            },
            .angle => if (!escaped) switch (byte) {
                '<' => return .reject,
                '>' => {
                    self.end = offset;
                    self.phase = .after_angle;
                },
                else => {},
            },
            .after_angle => {
                if (byte == ')') return self.complete();
                if (!space) return .reject;
                self.phase = .gap;
            },
            .gap => {
                if (space) return .hold;
                if (byte == ')') return self.complete();
                self.title_close = switch (byte) {
                    '"', '\'' => byte,
                    '(' => ')',
                    else => return .reject,
                };
                self.phase = .title;
            },
            .title => if (!escaped) {
                if (byte == self.title_close) self.phase = .after_title else if (self.title_close == ')' and byte == '(') return .reject;
            },
            .after_title => {
                if (byte == ')') return self.complete();
                if (!space) return .reject;
            },
        }
        return .hold;
    }

    fn complete(self: Destination) Result {
        return .{ .complete = .{ .start = self.start, .end = self.end } };
    }
};

/// Decoding can only shrink the destination. A separate buffer preserves the spelling on rejection.
pub fn decode(raw: []const u8, scratch: []u8) []const u8 {
    if (std.mem.indexOfAny(u8, raw, "\\&") == null) return raw;
    var read: usize = 0;
    var written: usize = 0;
    while (read < raw.len) {
        if (raw[read] == '\\' and read + 1 < raw.len and punctuation(raw[read + 1])) {
            read += 1;
        } else if (raw[read] == '&') {
            const candidate = raw[read + 1 .. @min(raw.len, read + 33)];
            if (std.mem.indexOfScalar(u8, candidate, ';')) |end| {
                var scalar: [4]u8 = undefined;
                if (reference(candidate[0..end], &scalar)) |bytes| {
                    @memcpy(scratch[written..][0..bytes.len], bytes);
                    written += bytes.len;
                    read += end + 2;
                    continue;
                }
            }
        }
        scratch[written] = raw[read];
        written += 1;
        read += 1;
    }
    return scratch[0..written];
}

fn punctuation(byte: u8) bool {
    return byte > ' ' and byte < 0x7f and !std.ascii.isAlphanumeric(byte);
}

fn reference(name: []const u8, scalar: *[4]u8) ?[]const u8 {
    if (name.len == 0) return null;
    if (name[0] != '#') return named(name);
    const hexadecimal = name.len > 1 and (name[1] == 'x' or name[1] == 'X');
    const digits = name[if (hexadecimal) @as(usize, 2) else 1..];
    if (digits.len == 0 or digits.len > @as(usize, if (hexadecimal) 6 else 7)) return null;
    var value: u32 = 0;
    for (digits) |digit| {
        const number = std.fmt.charToDigit(digit, if (hexadecimal) 16 else 10) catch return null;
        value = value * @as(u32, if (hexadecimal) 16 else 10) + number;
    }
    if (value == 0 or value > 0x10ffff or value >= 0xd800 and value <= 0xdfff) value = 0xfffd;
    const len = std.unicode.utf8Encode(@intCast(value), scalar) catch unreachable;
    return scalar[0..len];
}

const entities = @embedFile("markdown_entities.tsv");

fn named(name: []const u8) ?[]const u8 {
    // Semicolon-terminated names from WHATWG HTML entities.json, in ASCII order.
    if (std.mem.eql(u8, name, "NewLine")) return "\n";
    if (std.mem.eql(u8, name, "Tab")) return "\t";
    var remaining: []const u8 = entities;
    while (remaining.len > 0) {
        const midpoint = remaining.len / 2;
        const start = if (std.mem.lastIndexOfScalar(u8, remaining[0..midpoint], '\n')) |i| i + 1 else 0;
        const end = start + std.mem.indexOfScalar(u8, remaining[start..], '\n').?;
        const row = remaining[start..end];
        const tab = std.mem.indexOfScalar(u8, row, '\t').?;
        switch (std.mem.order(u8, name, row[0..tab])) {
            .lt => remaining = remaining[0..start],
            .gt => remaining = remaining[end + 1 ..],
            .eq => return row[tab + 1 ..],
        }
    }
    return null;
}
