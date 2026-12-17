const TerminalText = @import("TerminalText.zig");
const std = @import("std");
const Code = @import("MarkdownCode.zig");

pub const Input = struct {
    byte: u8,
    suffix: ?[]const u8 = null,
};

pub const Parser = struct {
    const Usage = enum { top_level, nested };
    const Kind = enum { link, image };
    const Close = union(enum) { root: u16, nested: Kind };
    const Tail = struct {
        close: Close,
        destination: Destination = .{},
        saw_delimiter: bool = false,
    };
    const Match = struct { kind: Kind, label: Destination.Range, target: Destination.Range };
    const Hold = union(enum) { literal, bare: u16, replay_image };
    const Outcome = union(enum) { hold: Hold, match: Match, reject };
    const Finish = enum { lookahead, bare_web, bare_only, replay };

    kind: Kind,
    usage: Usage,
    label: Label = .{},
    angle: ?struct { begin: u16, images: u64 } = null,
    phase: union(enum) { image_mark, label, tail: Tail },

    pub fn start(opener: u8, usage: Usage) ?Parser {
        return switch (opener) {
            '[' => .{ .kind = .link, .usage = usage, .phase = .label },
            '!' => .{ .kind = .image, .usage = usage, .phase = .image_mark },
            else => null,
        };
    }

    pub fn step(self: *Parser, retained: []const u8, input: Input) Outcome {
        return self.advance(retained, input);
    }

    pub fn angleDestination(self: *const Parser, retained: []const u8) bool {
        if (!self.pendingDestination()) return false;
        const offset = self.phase.tail.destination.start;
        return offset > 0 and offset <= retained.len and retained[offset - 1] == '<';
    }

    fn overflow(self: *const Parser) Hold {
        if (!self.pendingDestination()) return .literal;
        const destination = self.phase.tail.destination;
        if (self.kind == .image and destination.phase == .after_title) return .replay_image;
        if (self.kind == .link and destination.phase == .bare) return .{ .bare = destination.start };
        return .literal;
    }

    pub fn literalByte(self: *Parser, byte: u8) enum { more, start_bare, complete, reject } {
        if (byte == '[' and self.inLabel() and self.label.code.unclosed()) return .reject;
        self.angle = null;
        const leading = self.pendingDestination() and self.phase.tail.destination.phase == .leading;
        return switch (self.advance(null, .{ .byte = byte })) {
            .hold => |fallback| if (leading and fallback == .bare) .start_bare else .more,
            .match => .complete,
            .reject => .reject,
        };
    }

    fn advance(self: *Parser, retained: ?[]const u8, input: Input) Outcome {
        const offset: u16 = if (retained) |bytes| @intCast(bytes.len) else 0;
        const byte = input.byte;
        const in_label = self.inLabel();
        if (self.angle) |candidate| switch (angleByte(retained.?[candidate.begin..], byte)) {
            .hold => {},
            .reject => self.angle = null,
            .match => {
                self.angle = null;
                if (self.label.nestedLink(candidate.images, self.kind)) return .reject;
            },
        };
        if (in_label and byte == '`') {
            if (input.suffix) |suffix| self.label.useCodeLookahead(suffix);
        }
        switch (self.phase) {
            .image_mark => {
                if (byte != '[') return .reject;
                self.phase = .label;
                return .{ .hold = .literal };
            },
            .label => {},
            .tail => |*tail| {
                switch (tail.destination.push(offset, byte)) {
                    .hold => {
                        if (!in_label) return .{ .hold = self.overflow() };
                        if (std.mem.indexOfScalar(u8, "[]`", byte) != null) tail.saw_delimiter = true;
                        return .{ .hold = .literal };
                    },
                    .complete => |target| {
                        switch (tail.close) {
                            .root => |end| return .{ .match = .{
                                .kind = self.kind,
                                .label = .{ .start = self.labelStart(), .end = end },
                                .target = target,
                            } },
                            .nested => |kind| switch (kind) {
                                .image => _ = self.settleImage(true),
                                .link => if (self.label.nestedLink(self.label.image_levels, self.kind)) return .reject,
                            },
                        }
                        self.phase = .label;
                        return .{ .hold = .literal };
                    },
                    .reject => {
                        const kind = switch (tail.close) {
                            .root => return .reject,
                            .nested => |kind| kind,
                        };
                        if (tail.saw_delimiter or (kind == .image and self.settleImage(false))) return .reject;
                        self.phase = .label;
                    },
                }
            },
        }
        switch (self.label.push(byte)) {
            .open_angle => self.angle = .{ .begin = offset + 1, .images = self.label.image_levels },
            .hold => {},
            .reject => return .reject,
            .close_root => {
                self.angle = null;
                if (self.usage == .top_level and self.kind == .link and offset == self.labelStart()) return .reject;
                self.phase = .{ .tail = .{ .close = .{ .root = offset } } };
                return .{ .hold = .literal };
            },
            .close_nested => |kind| self.phase = .{ .tail = .{ .close = .{ .nested = kind } } },
        }
        return .{ .hold = .literal };
    }

    fn settleImage(self: *Parser, valid: bool) bool {
        const bit = @as(u64, 1) << @as(u6, @intCast(self.label.depth));
        if (self.angle) |*candidate| {
            if (candidate.images & bit != 0) {
                if (valid) self.angle = null else candidate.images &= ~bit;
            }
        }
        if (self.label.pending_links & bit == 0) return false;
        self.label.pending_links &= ~bit;
        return !valid and self.label.nestedLink(self.label.image_levels, self.kind);
    }

    fn pendingDestination(self: *const Parser) bool {
        return self.phase == .tail and self.phase.tail.close == .root;
    }

    pub fn finish(self: *const Parser, retained: []const u8, replayed_with_lookahead: bool) Finish {
        if (!self.inLabel()) return .replay;
        if (!replayed_with_lookahead and self.label.code.unclosed() and std.mem.indexOf(u8, retained, "](") != null) return .lookahead;
        return if (std.mem.indexOf(u8, retained, "](") == null) .bare_only else .bare_web;
    }

    fn inLabel(self: *const Parser) bool {
        return switch (self.phase) {
            .image_mark => false,
            .label => true,
            .tail => |tail| tail.close != .root,
        };
    }

    fn labelStart(self: *const Parser) u16 {
        return if (self.kind == .image) 2 else 1;
    }
};

const Label = struct {
    depth: u7 = 0,
    image_levels: u64 = 0,
    pending_links: u64 = 0,
    image_marker: bool = false,
    code: Code = .{},
    escaped: bool = false,
    literal_ticks: bool = false,

    const Result = union(enum) { hold, open_angle, close_root, close_nested: Parser.Kind, reject };

    fn useCodeLookahead(self: *Label, suffix: []const u8) void {
        if (self.code.active() or self.escaped or self.literal_ticks) return;
        self.literal_ticks = Code.matchingEnd(suffix) == null;
    }

    fn push(self: *Label, byte: u8) Result {
        if (self.literal_ticks and byte == '`') return .hold;
        self.literal_ticks = false;
        if (byte == '`' and !self.escaped) {
            self.code.tick();
            self.image_marker = false;
            return .hold;
        }
        if (self.code.endRun()) self.code = .{};
        if (self.code.active()) return .hold;
        const escaped = self.escaped and punctuation(byte);
        self.escaped = !escaped and byte == '\\';
        const image_marker = self.image_marker;
        self.image_marker = !escaped and byte == '!';
        if (escaped) return .hold;
        switch (byte) {
            '<' => return .open_angle,
            '[' => {
                if (self.depth == 64) return .reject;
                const bit: u64 = @as(u64, 1) << @as(u6, @intCast(self.depth));
                if (image_marker) self.image_levels |= bit else self.image_levels &= ~bit;
                self.depth += 1;
            },
            ']' => {
                if (self.depth == 0) return .close_root;
                self.depth -= 1;
                const bit: u64 = @as(u64, 1) << @as(u6, @intCast(self.depth));
                const image = self.image_levels & bit != 0;
                self.image_levels &= ~bit;
                return .{ .close_nested = if (image) .image else .link };
            },
            else => {},
        }
        return .hold;
    }

    fn nestedLink(self: *Label, images: u64, root: Parser.Kind) bool {
        if (root == .image) return false;
        if (images == 0) return true;
        self.pending_links |= @as(u64, 1) << @as(u6, @intCast(63 - @clz(images)));
        return false;
    }
};

const Destination = struct {
    const Range = struct { start: u16, end: u16 };
    const Phase = enum { opener, leading, bare, angle, after_angle, gap, title, after_title };
    const Result = union(enum) { hold, complete: Range, reject };

    phase: Phase = .opener,
    start: u16 = 0,
    end: u16 = 0,
    depth: u16 = 0,
    escaped: bool = false,
    title_close: u8 = 0,

    fn push(self: *Destination, offset: u16, byte: u8) Result {
        if (self.phase == .opener) {
            if (byte != '(') return .reject;
            self.phase = .leading;
            return .hold;
        }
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
            .opener, .leading => unreachable,
            .bare => {
                if (escaped) return .hold;
                if (space) {
                    if (self.depth != 0) return .reject;
                    self.end = offset;
                    self.phase = .gap;
                } else if (byte == '(') {
                    if (self.depth == std.math.maxInt(u16)) return .reject;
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

pub fn validPath(path: []const u8, tilde: bool) bool {
    if (tilde) {
        if (!std.mem.startsWith(u8, path, "~/")) return false;
    } else if (path.len == 0 or path[0] != '/' or std.mem.startsWith(u8, path, "//")) return false;
    const view = std.unicode.Utf8View.init(path) catch return false;
    var iterator = view.iterator();
    while (iterator.nextCodepoint()) |scalar| if (TerminalText.isControl(scalar)) return false;
    return true;
}

const file_prefix = "file:///";

fn fileUri(uri: []const u8) bool {
    if (uri.len <= file_prefix.len or uri.len > TerminalText.max_link_bytes or !std.mem.startsWith(u8, uri, file_prefix)) return false;
    var path: [TerminalText.max_link_bytes]u8 = undefined;
    var length: usize = 0;
    var i: usize = file_prefix.len - 1;
    while (i < uri.len) : (i += 1) {
        var byte = uri[i];
        if (byte == '%') {
            if (uri.len - i < 3) return false;
            const high = std.fmt.charToDigit(uri[i + 1], 16) catch return false;
            const low = std.fmt.charToDigit(uri[i + 2], 16) catch return false;
            byte = high * 16 + low;
            if (byte == '/' or byte == '\\') return false;
            i += 2;
        } else if (!uriPlain(byte) and std.mem.indexOfScalar(u8, "!$&'()*+,;=:@", byte) == null) return false;
        path[length] = byte;
        length += 1;
    }
    return validPath(path[0..length], false);
}

pub fn uriPlain(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "/-._~", byte) != null;
}

pub const Address = struct {
    bytes: []const u8,

    pub fn parse(raw: []const u8, decoded: []const u8) ?Address {
        if (TerminalText.linkTarget(decoded) or (std.mem.startsWith(u8, raw, file_prefix) and fileUri(decoded))) return .{ .bytes = decoded };
        return null;
    }
};

fn addressEnds(byte: u8) bool {
    return byte <= ' ' or byte == 0x7f or std.mem.indexOfScalar(u8, "<>\"`", byte) != null;
}

pub fn bareByte(prefix: []const u8, byte: u8) enum { hold, reject, end } {
    inline for (.{ "http://", "https://", file_prefix }) |scheme| {
        if (prefix.len >= scheme.len) {
            if (std.ascii.startsWithIgnoreCase(prefix, scheme)) {
                if (addressEnds(byte)) return .end;
                return .hold;
            }
        } else if (std.ascii.startsWithIgnoreCase(scheme, prefix) and std.ascii.toLower(byte) == scheme[prefix.len]) return .hold;
    }
    return .reject;
}

pub const Adjacent = struct {
    label: ?u16 = null,
    boundary: ?u16 = null,

    pub fn step(self: *Adjacent, parser: *Parser, retained: []const u8, input: Input, delimiter: bool) ?u16 {
        const offset: u16 = @intCast(retained.len);
        if (self.label) |start| {
            switch (parser.step(retained[start..], input)) {
                .match => return start,
                .hold => {
                    if (delimiter and self.boundary == null) self.boundary = offset;
                    return null;
                },
                .reject => {
                    if (self.boundary) |end| return end;
                    self.label = null;
                },
            }
        }
        if (delimiter) return offset;
        if (input.byte == '[') {
            self.label = offset;
            parser.* = Parser.start('[', .top_level).?;
        }
        return null;
    }
};

pub fn angleByte(address: []const u8, byte: u8) union(enum) { hold, reject, match: Address } {
    if (byte == '>') return .{ .match = Address.parse(address, address) orelse return .reject };
    if (addressEnds(byte) or address.len >= TerminalText.max_link_bytes) return .reject;
    return .hold;
}

pub const InlineLink = struct {
    kind: union(enum) { link: []const u8, image, angle: Address },
    label: []const u8,
    end: usize,
};

pub const Scan = union(enum) { pending_label, pending_destination, rejected, matched: InlineLink };

pub fn scan(bytes: []const u8, usage: Parser.Usage, final: bool) Scan {
    if (bytes.len == 0) return .rejected;
    if (bytes[0] == '<') {
        for (bytes[1..], 1..) |byte, offset| {
            const address = bytes[1..offset];
            switch (angleByte(address, byte)) {
                .hold => {},
                .reject => return .rejected,
                .match => |uri| return .{ .matched = .{ .kind = .{ .angle = uri }, .label = address, .end = offset + 1 } },
            }
        }
        return .pending_destination;
    }
    var parser = Parser.start(bytes[0], usage) orelse return .rejected;
    for (bytes[1..], 1..) |byte, offset| {
        switch (parser.step(bytes[0..offset], .{ .byte = byte, .suffix = if (final) bytes[offset..] else null })) {
            .hold => {},
            .reject => return .rejected,
            .match => |matched| return .{ .matched = .{
                .kind = if (matched.kind == .image) .image else .{ .link = bytes[matched.target.start..matched.target.end] },
                .label = bytes[matched.label.start..matched.label.end],
                .end = offset + 1,
            } },
        }
    }
    if (parser.pendingDestination()) return .pending_destination;
    return if (parser.inLabel()) .pending_label else .rejected;
}

pub fn inlineAt(bytes: []const u8, usage: Parser.Usage) ?InlineLink {
    return switch (scan(bytes, usage, true)) {
        .matched => |link| link,
        else => null,
    };
}

pub fn decode(raw: []const u8, scratch: []u8) ?[]const u8 {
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
                    if (bytes.len > scratch.len - written) return null;
                    @memcpy(scratch[written..][0..bytes.len], bytes);
                    written += bytes.len;
                    read += end + 2;
                    continue;
                }
            }
        }
        if (written == scratch.len) return null;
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
    // WHATWG: semicolon-terminated names from HTML entities.json.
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

test "inline link transitions preserve destination and ancestry decisions" {
    const cases = [_]struct {
        input: []const u8,
        usage: Parser.Usage = .top_level,
        label: ?[]const u8 = null,
        target: []const u8 = "",
    }{
        .{ .input = "[](/x)" },
        .{ .input = "[](/x)", .usage = .nested, .label = "", .target = "/x" },
        .{ .input = "![](/x)", .label = "", .target = "/x" },
        .{ .input = "![a [](x)](/y)", .label = "a [](x)", .target = "/y" },
        .{ .input = "[a `]` b]( <b c> 't')", .label = "a `]` b", .target = "b c" },
        .{ .input = "[a [b](/b)](/outer)" },
        .{ .input = "[![a [b](/b)](/img)](/outer)", .label = "![a [b](/b)](/img)", .target = "/outer" },
        .{ .input = "[![a [b](/b)]q](/outer)" },
        .{ .input = "[![a ![b [c](/c)]q](/img)](/outer)", .label = "![a ![b [c](/c)]q](/img)", .target = "/outer" },
        .{ .input = "[![a ![b [c](/c)]q]q](/outer)" },
        .{ .input = "[a ![b](/x ](/outer)", .label = "a ![b](/x ", .target = "/outer" },
        .{ .input = "[a ![b](/x[ ](/outer)" },
    };
    for (cases) |case| {
        var parser = Parser.start(case.input[0], case.usage).?;
        for (case.input[1..], 1..) |byte, offset| {
            switch (parser.step(case.input[0..offset], .{ .byte = byte })) {
                .hold => try std.testing.expect(offset + 1 < case.input.len),
                .reject => {
                    try std.testing.expectEqual(null, case.label);
                    break;
                },
                .match => |matched| {
                    try std.testing.expectEqual(case.input.len, offset + 1);
                    try std.testing.expectEqualStrings(case.label orelse return error.UnexpectedLink, case.input[matched.label.start..matched.label.end]);
                    try std.testing.expectEqualStrings(case.target, case.input[matched.target.start..matched.target.end]);
                },
            }
        }
    }
}

test "inline link recovery uses bounded lookahead once" {
    const cases = [_]struct { input: []const u8, outcome: Parser.Finish }{
        .{ .input = "!", .outcome = .replay },
        .{ .input = "[a](x", .outcome = .replay },
        .{ .input = "[a `b", .outcome = .bare_only },
        .{ .input = "[a `b](/x)", .outcome = .lookahead },
        .{ .input = "[a `b](/x)`", .outcome = .bare_web },
    };
    for (cases) |case| {
        var parser = Parser.start(case.input[0], .top_level).?;
        for (case.input[1..], 1..) |byte, offset| {
            try std.testing.expect(parser.step(case.input[0..offset], .{ .byte = byte }) == .hold);
        }
        try std.testing.expectEqual(case.outcome, parser.finish(case.input, false));
        try std.testing.expectEqual(if (case.outcome == .lookahead) .bare_web else case.outcome, parser.finish(case.input, true));
    }
    const recovered = inlineAt("[a `b](/x)", .nested).?;
    try std.testing.expectEqualStrings("a `b", recovered.label);
}
