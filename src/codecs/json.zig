const std = @import("std");
const codec_abi = @import("../codec_abi.zig");

const Range = codec_abi.Range;

pub const max_depth = 64;

pub const max_text_bytes = 64;

pub const Kind = enum { object, array, string, number, literal };

pub const Error = error{
    UnexpectedJsonEnd,
    TrailingJson,
    UnexpectedJsonDelimiter,
    ExpectedJsonString,
    JsonTooDeep,
    InvalidJsonValue,
    InvalidJsonNumber,
    InvalidJsonLiteral,
    InvalidJsonString,
    InvalidJsonEscape,
    InvalidJsonSurrogate,
    InvalidJsonUtf8,
};

pub const Digits = enum {
    plain,
    negative,
    overflow,
    fractional,

    pub const Event = enum { start_negative, start_plain, fraction, overflow };

    pub fn next(digits: Digits, event: Event) Digits {
        return switch (event) {
            .start_negative => .negative,
            .start_plain => .plain,
            .fraction => if (digits == .plain) .fractional else digits,
            .overflow => if (digits == .plain) .overflow else digits,
        };
    }
};

pub fn plainCount(digits: Digits, integer: ?u64) ?u64 {
    if (digits != .plain) return null;
    const value = integer orelse return null;
    return if (value > std.math.maxInt(i64)) null else value;
}

test "token counts accept only plain integers through the signed storage limit" {
    const limit = std.math.maxInt(i64);
    try std.testing.expectEqual(@as(?u64, 0), plainCount(.plain, 0));
    try std.testing.expectEqual(@as(?u64, limit), plainCount(.plain, limit));
    try std.testing.expect(plainCount(.plain, limit + 1) == null);
    try std.testing.expect(plainCount(.plain, null) == null);
    for ([_]Digits{ .negative, .fractional, .overflow }) |digits| {
        try std.testing.expect(plainCount(digits, 0) == null);
    }
}

pub const Literal = enum { true_value, false_value, null_value };

pub fn decodeString(bytes: []const u8, start: usize, sink: anytype) Error!usize {
    var at = start;
    while (at < bytes.len) {
        const plain = plainLength(bytes[at..]);
        if (plain != 0) {
            sink.append(bytes[at..][0..plain], null);
            at += plain;
            continue;
        }
        at = switch (bytes[at]) {
            '"' => return at,
            0...0x1f => return error.InvalidJsonString,
            '\\' => try escape(bytes, at + 1, sink),
            else => try sequence(bytes, at, sink),
        };
    }
    return at;
}

fn escape(bytes: []const u8, at: usize, sink: anytype) Error!usize {
    if (at == bytes.len) return error.UnexpectedJsonEnd;
    const value: u8 = switch (bytes[at]) {
        '"', '\\', '/' => bytes[at],
        'b' => 0x08,
        'f' => 0x0c,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'u' => return unicodeEscape(bytes, at + 1, sink),
        else => return error.InvalidJsonEscape,
    };
    sink.append(&.{value}, value);
    return at + 1;
}

fn unicodeEscape(bytes: []const u8, at: usize, sink: anytype) Error!usize {
    const value = try hex(bytes, at);
    var end = at + 4;
    const scalar = switch (value) {
        0xdc00...0xdfff => return error.InvalidJsonSurrogate,
        0xd800...0xdbff => pair: {
            for ("\\u", 0..) |expected, index| {
                if (end + index == bytes.len) return error.UnexpectedJsonEnd;
                if (bytes[end + index] != expected) return error.InvalidJsonSurrogate;
            }
            const low = try hex(bytes, end + 2);
            if (low < 0xdc00 or low > 0xdfff) return error.InvalidJsonSurrogate;
            end += 6;
            break :pair 0x10000 + ((value - 0xd800) << 10) + (low - 0xdc00);
        },
        else => value,
    };
    var encoded: [4]u8 = undefined;
    const count = std.unicode.utf8Encode(scalar, &encoded) catch unreachable;
    sink.append(encoded[0..count], scalar);
    return end;
}

fn hex(bytes: []const u8, at: usize) Error!u21 {
    var value: u21 = 0;
    for (at..at + 4) |index| {
        if (index == bytes.len) return error.UnexpectedJsonEnd;
        value = value * 16 + (std.fmt.charToDigit(bytes[index], 16) catch return error.InvalidJsonEscape);
    }
    return value;
}

fn sequence(bytes: []const u8, at: usize, sink: anytype) Error!usize {
    const length = std.unicode.utf8ByteSequenceLength(bytes[at]) catch return error.InvalidJsonUtf8;
    for (at + 1..at + length) |index| {
        if (index == bytes.len) return error.UnexpectedJsonEnd;
        switch (bytes[index]) {
            0...0x1f => return error.InvalidJsonString,
            '"', '\\' => return error.InvalidJsonUtf8,
            else => {},
        }
    }
    const encoded = bytes[at..][0..length];
    sink.append(encoded, std.unicode.utf8Decode(encoded) catch return error.InvalidJsonUtf8);
    return at + length;
}

fn plainLength(bytes: []const u8) usize {
    const lanes = 16;
    const Chunk = @Vector(lanes, u8);
    var count: usize = 0;
    while (count + lanes <= bytes.len) : (count += lanes) {
        const chunk: Chunk = bytes[count..][0..lanes].*;
        const stops = (chunk == @as(Chunk, @splat('"'))) | (chunk == @as(Chunk, @splat('\\'))) |
            (chunk < @as(Chunk, @splat(0x20))) | (chunk >= @as(Chunk, @splat(0x80)));
        const mask: u16 = @bitCast(stops);
        if (mask != 0) return count + @ctz(mask);
    }
    return for (bytes[count..], count..) |byte, at| {
        if (byte == '"' or byte == '\\' or byte < 0x20 or byte >= 0x80) break at;
    } else bytes.len;
}

pub const Scalar = struct {
    bytes: [12]u8 = undefined,
    length: u4 = 0,
    needed: u4 = 0,

    pub fn push(self: *Scalar, byte: u8, sink: anytype) Error!u4 {
        if (self.length == 0) self.needed = if (byte == '\\') 2 else if (byte >= 0x80)
            std.unicode.utf8ByteSequenceLength(byte) catch return error.InvalidJsonUtf8
        else
            1;
        self.bytes[self.length] = byte;
        self.length += 1;
        if (self.length == 2 and self.bytes[0] == '\\' and byte == 'u') self.needed = 6;
        if (self.length == 6 and self.needed == 6) {
            const value = try hex(self.bytes[0..6], 2);
            if (value >= 0xd800 and value <= 0xdbff) self.needed = 12;
        }
        if (self.length < self.needed) return 0;
        _ = try decodeString(self.bytes[0..self.length], 0, sink);
        defer self.length = 0;
        return self.length;
    }
};

pub const Reader = struct {
    offset: u64,
    state: State,
    depth: u8,
    arrays: std.bit_set.IntegerBitSet(max_depth + 1),
    in_key: bool,
    string_start: u64,
    decoded: u64,
    text_bytes: [max_text_bytes]u8 = undefined,
    literal: u4,
    integer: ?u64,
    digits: Digits,

    const literal_tails = "rue\x00alse\x00ull\x00";

    const State = enum {
        document,
        key_or_close,
        key,
        colon,
        value,
        value_or_close,
        after_value,
        string,
        minus,
        zero,
        integer_digits,
        fraction_start,
        fraction,
        exponent_start,
        exponent_sign,
        exponent,
        literal,
        done,
    };

    pub fn read(self: *Reader, bytes: []const u8, handler: anytype) Error!void {
        self.init();
        while (self.offset < bytes.len) : (self.offset += 1) {
            if (self.state != .string) {
                try self.step(bytes[@intCast(self.offset)], handler);
                continue;
            }
            self.offset = try decodeString(bytes, @intCast(self.offset), self);
            if (self.offset == bytes.len) break;
            self.state = self.endString(handler);
        }
        if (self.state == .done) return;
        const value_due = self.state == .value or self.state == .value_or_close;
        return if (value_due and self.depth > max_depth) error.JsonTooDeep else error.UnexpectedJsonEnd;
    }

    pub fn readSource(self: *Reader, source: anytype, handler: anytype) !void {
        self.init();
        var scalar: Scalar = .{};
        while (try source.peek()) |byte| {
            _ = try source.take();
            try self.push(&scalar, byte, handler);
        }
        try self.finish(&scalar);
    }

    pub fn push(self: *Reader, scalar: *Scalar, byte: u8, handler: anytype) Error!void {
        if (self.state != .string) {
            try self.step(byte, handler);
            self.offset += 1;
            return;
        }
        if (scalar.length == 0 and byte == '"') {
            self.state = self.endString(handler);
            self.offset += 1;
            return;
        }
        self.offset += try scalar.push(byte, self);
    }

    pub fn finish(self: *Reader, scalar: *const Scalar) Error!void {
        if (scalar.length != 0) {
            _ = try decodeString(scalar.bytes[0..scalar.length], 0, self);
            return error.UnexpectedJsonEnd;
        }
        if (self.state != .done) return error.UnexpectedJsonEnd;
    }

    pub fn init(self: *Reader) void {
        self.* = .{
            .offset = 0,
            .state = .document,
            .depth = 0,
            .arrays = .empty,
            .in_key = false,
            .string_start = 0,
            .decoded = 0,
            .literal = 0,
            .integer = null,
            .digits = .plain,
        };
    }

    pub fn text(self: *const Reader) ?[]const u8 {
        return if (self.decoded <= max_text_bytes) self.text_bytes[0..@intCast(self.decoded)] else null;
    }

    pub fn inArray(self: *const Reader, depth: u8) bool {
        return depth != 0 and self.arrays.isSet(depth - 1);
    }

    pub fn decodedPrefix(self: *const Reader) []const u8 {
        return self.text_bytes[0..@intCast(@min(self.decoded, max_text_bytes))];
    }

    pub fn literalValue(self: *const Reader) Literal {
        return switch (self.literal) {
            3 => .true_value,
            8 => .false_value,
            12 => .null_value,
            else => unreachable,
        };
    }

    pub fn string(self: *const Reader) Range {
        return .{ .start = self.string_start, .length = self.offset - self.string_start };
    }

    fn step(self: *Reader, byte: u8, handler: anytype) Error!void {
        self.state = switch (self.state) {
            .document => if (space(byte)) .document else try self.startDocument(byte, handler),
            .key_or_close => if (space(byte)) .key_or_close else switch (byte) {
                '"' => self.startString(true),
                '}' => self.close(handler, false),
                else => return error.ExpectedJsonString,
            },
            .key => if (space(byte)) .key else if (byte != '"') return error.ExpectedJsonString else self.startString(true),
            .colon => if (space(byte)) .colon else if (byte != ':') return error.UnexpectedJsonDelimiter else .value,
            .value => if (space(byte)) .value else try self.beginValue(byte, handler),
            .value_or_close => if (space(byte)) .value_or_close else if (byte == ']') self.close(handler, true) else try self.beginValue(byte, handler),
            .after_value => try self.afterValue(byte, handler),
            .string => unreachable,
            .minus => switch (byte) {
                '0' => .zero,
                '1'...'9' => .integer_digits,
                else => return error.InvalidJsonNumber,
            },
            .zero => switch (byte) {
                '0'...'9' => return error.InvalidJsonNumber,
                else => try self.numberTail(byte, handler),
            },
            .integer_digits => switch (byte) {
                '0'...'9' => self.addDigit(byte),
                else => try self.numberTail(byte, handler),
            },
            .fraction_start => if (std.ascii.isDigit(byte)) .fraction else return error.InvalidJsonNumber,
            .fraction => switch (byte) {
                '0'...'9' => .fraction,
                'e', 'E' => .exponent_start,
                else => try self.endNumber(byte, handler),
            },
            .exponent_start => switch (byte) {
                '+', '-' => .exponent_sign,
                '0'...'9' => .exponent,
                else => return error.InvalidJsonNumber,
            },
            .exponent_sign => if (std.ascii.isDigit(byte)) .exponent else return error.InvalidJsonNumber,
            .exponent => if (std.ascii.isDigit(byte)) .exponent else try self.endNumber(byte, handler),
            .literal => try self.literalByte(byte, handler),
            .done => if (space(byte)) .done else return error.TrailingJson,
        };
    }

    fn startDocument(self: *Reader, byte: u8, handler: anytype) Error!State {
        if (byte != '{') return error.UnexpectedJsonDelimiter;
        handler.begin(self, .object, 0);
        return self.open(false);
    }

    fn beginValue(self: *Reader, byte: u8, handler: anytype) Error!State {
        if (self.depth > max_depth) return error.JsonTooDeep;
        const kind: Kind = switch (byte) {
            '{' => .object,
            '[' => .array,
            '"' => .string,
            '-', '0'...'9' => .number,
            't', 'f', 'n' => .literal,
            else => return error.InvalidJsonValue,
        };
        handler.begin(self, kind, self.depth);
        return switch (byte) {
            '{' => self.open(false),
            '[' => self.open(true),
            '"' => self.startString(false),
            '-' => blk: {
                self.integer = null;
                self.digits = self.digits.next(.start_negative);
                break :blk .minus;
            },
            '0'...'9' => blk: {
                self.integer = byte - '0';
                self.digits = self.digits.next(.start_plain);
                break :blk if (byte == '0') .zero else .integer_digits;
            },
            't' => self.startLiteral("rue"),
            'f' => self.startLiteral("alse"),
            'n' => self.startLiteral("ull"),
            else => unreachable,
        };
    }

    fn open(self: *Reader, array: bool) State {
        self.arrays.setValue(self.depth, array);
        self.depth += 1;
        return if (array) .value_or_close else .key_or_close;
    }

    fn close(self: *Reader, handler: anytype, array: bool) State {
        self.depth -= 1;
        handler.end(self, if (array) .array else .object, self.depth);
        return if (self.depth == 0) .done else .after_value;
    }

    fn endString(self: *Reader, handler: anytype) State {
        if (self.in_key) {
            handler.key(self, self.depth);
            return .colon;
        }
        handler.end(self, .string, self.depth);
        return .after_value;
    }

    fn afterValue(self: *Reader, byte: u8, handler: anytype) Error!State {
        if (space(byte)) return .after_value;
        const array = self.inArray(self.depth);
        return switch (byte) {
            ',' => if (array) .value else .key,
            '}' => if (array) return error.UnexpectedJsonDelimiter else self.close(handler, false),
            ']' => if (array) self.close(handler, true) else return error.UnexpectedJsonDelimiter,
            else => return error.UnexpectedJsonDelimiter,
        };
    }

    fn numberTail(self: *Reader, byte: u8, handler: anytype) Error!State {
        return switch (byte) {
            '.' => self.fractional(.fraction_start),
            'e', 'E' => self.fractional(.exponent_start),
            else => try self.endNumber(byte, handler),
        };
    }

    fn fractional(self: *Reader, next: State) State {
        self.integer = null;
        self.digits = self.digits.next(.fraction);
        return next;
    }

    fn addDigit(self: *Reader, byte: u8) State {
        if (self.integer) |value| {
            const tens = std.math.mul(u64, value, 10) catch return self.overflow();
            self.integer = std.math.add(u64, tens, byte - '0') catch return self.overflow();
        }
        return .integer_digits;
    }

    fn overflow(self: *Reader) State {
        self.integer = null;
        self.digits = self.digits.next(.overflow);
        return .integer_digits;
    }

    fn endNumber(self: *Reader, byte: u8, handler: anytype) Error!State {
        handler.end(self, .number, self.depth);
        return self.afterValue(byte, handler);
    }

    fn literalByte(self: *Reader, byte: u8, handler: anytype) Error!State {
        if (byte != literal_tails[self.literal]) return error.InvalidJsonLiteral;
        self.literal += 1;
        if (literal_tails[self.literal] != 0) return .literal;
        handler.end(self, .literal, self.depth);
        return .after_value;
    }

    fn startLiteral(self: *Reader, comptime tail: []const u8) State {
        self.literal = comptime std.mem.indexOf(u8, literal_tails, tail ++ "\x00").?;
        return .literal;
    }

    fn startString(self: *Reader, key: bool) State {
        self.in_key = key;
        self.string_start = self.offset + 1;
        self.decoded = 0;
        return .string;
    }

    fn append(self: *Reader, bytes: []const u8, scalar: ?u21) void {
        _ = scalar;
        if (self.decoded < max_text_bytes) {
            const kept = @min(bytes.len, max_text_bytes - @as(usize, @intCast(self.decoded)));
            @memcpy(self.text_bytes[@intCast(self.decoded)..][0..kept], bytes[0..kept]);
        }
        self.decoded += bytes.len;
    }
};

pub const Text = struct {
    bytes: [max_text_bytes]u8 = undefined,
    length: u64,

    pub fn slice(self: *const Text) ?[]const u8 {
        return if (self.length <= max_text_bytes) self.bytes[0..@intCast(self.length)] else null;
    }

    fn append(self: *Text, bytes: []const u8, scalar: ?u21) void {
        _ = scalar;
        if (self.length < max_text_bytes) {
            const kept = @min(bytes.len, max_text_bytes - @as(usize, @intCast(self.length)));
            @memcpy(self.bytes[@intCast(self.length)..][0..kept], bytes[0..kept]);
        }
        self.length += bytes.len;
    }
};

pub fn stringAt(document: []const u8, start: usize) struct { contents: Range, end: usize } {
    std.debug.assert(document[start] == '"');
    var at = start + 1;
    while (true) {
        at = std.mem.indexOfAnyPos(u8, document, at, "\\\"").?;
        if (document[at] == '"') return .{ .contents = .{ .start = start + 1, .length = at - start - 1 }, .end = at + 1 };
        at += 2;
    }
}

pub const Value = struct { end: usize, string: ?Range };

pub fn valueAt(document: []const u8, start: usize) Value {
    if (document[start] != '"') return .{ .end = valueEnd(document, start), .string = null };
    const found = stringAt(document, start);
    return .{ .end = found.end, .string = found.contents };
}

pub fn valueEnd(document: []const u8, start: usize) usize {
    var at = start;
    var depth: usize = 0;
    while (true) {
        switch (document[at]) {
            '"' => at = stringAt(document, at).end,
            '{', '[' => {
                depth += 1;
                at += 1;
            },
            '}', ']' => {
                depth -= 1;
                at += 1;
            },
            else => {
                if (depth != 0) {
                    at += 1;
                    continue;
                }
                while (at < document.len and std.mem.indexOfScalar(u8, ",}] \t\r\n", document[at]) == null) at += 1;
                return at;
            },
        }
        if (depth == 0) return at;
    }
}

pub fn skipSpace(document: []const u8, at: usize) usize {
    var index = at;
    while (space(document[index])) index += 1;
    return index;
}

pub fn decodeContents(contents: []const u8, sink: anytype) void {
    std.debug.assert((decodeString(contents, 0, sink) catch unreachable) == contents.len);
}

pub fn decode(contents: []const u8, out: *Text) void {
    out.length = 0;
    decodeContents(contents, out);
}

pub fn decodedTag(comptime E: type, contents: []const u8) ?E {
    if (std.mem.indexOfScalar(u8, contents, '\\') == null) return std.meta.stringToEnum(E, contents);
    var text: Text = .{ .length = 0 };
    decode(contents, &text);
    return std.meta.stringToEnum(E, text.slice() orelse return null);
}

fn space(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\r', '\n' => true,
        else => false,
    };
}

const Recorder = struct {
    buffer: [4096]u8 = undefined,
    length: usize = 0,

    fn events(self: *const Recorder) []const u8 {
        return self.buffer[0..self.length];
    }

    fn key(self: *Recorder, reader: *const Reader, depth: u8) void {
        self.print("k{d}", .{depth});
        self.string(reader);
        self.print(" ", .{});
    }

    fn begin(self: *Recorder, reader: *const Reader, kind: Kind, depth: u8) void {
        _ = reader;
        self.print("{c}{d} ", .{ "OASNL"[@backingInt(kind)], depth });
    }

    fn end(self: *Recorder, reader: *const Reader, kind: Kind, depth: u8) void {
        self.print("{c}{d}", .{ "oasnl"[@backingInt(kind)], depth });
        if (kind == .string) self.string(reader);
        if (kind == .number) self.print("={?d}", .{reader.integer});
        self.print(" ", .{});
    }

    fn string(self: *Recorder, reader: *const Reader) void {
        const range = reader.string();
        self.print("[{d},{d}]{?s}", .{ range.start, range.length, reader.text() });
    }

    fn print(self: *Recorder, comptime format: []const u8, args: anytype) void {
        self.length += (std.fmt.bufPrint(self.buffer[self.length..], format, args) catch @panic("recorder full")).len;
    }
};

fn readForTesting(document: []const u8, recorder: *Recorder) bool {
    var reader: Reader = undefined;
    reader.read(document, recorder) catch return false;
    return true;
}

const Nesting = struct {
    buffer: [512]u8 = undefined,
    length: usize = 0,

    fn events(self: *const Nesting) []const u8 {
        return self.buffer[0..self.length];
    }

    fn key(self: *Nesting, reader: *const Reader, depth: u8) void {
        self.print("k{d}{s}={s} ", .{ depth, container(reader, depth), reader.decodedPrefix() });
    }

    fn begin(self: *Nesting, reader: *const Reader, kind: Kind, depth: u8) void {
        self.print("{c}{d}{s} ", .{ "OASNL"[@backingInt(kind)], depth, container(reader, depth) });
    }

    fn end(self: *Nesting, reader: *const Reader, kind: Kind, depth: u8) void {
        switch (kind) {
            .string => self.print("s{d}={s} ", .{ depth, reader.decodedPrefix() }),
            .object, .array => self.print("{c}{d} ", .{ "oa"[@backingInt(kind)], depth }),
            .number, .literal => {},
        }
    }

    fn container(reader: *const Reader, depth: u8) []const u8 {
        return if (reader.inArray(depth)) "a" else "o";
    }

    fn print(self: *Nesting, comptime format: []const u8, args: anytype) void {
        self.length += (std.fmt.bufPrint(self.buffer[self.length..], format, args) catch @panic("nesting probe full")).len;
    }
};

fn repeat(comptime text: []const u8, comptime count: usize) []const u8 {
    comptime var out: []const u8 = "";
    inline for (0..count) |_| out = out ++ text;
    return out;
}

const Classified = struct {
    numbers: [classified_capacity]struct { digits: Digits, integer: ?u64 } = undefined,
    count: usize = 0,

    const classified_capacity = 32;

    fn key(self: *Classified, reader: *const Reader, depth: u8) void {
        _ = self;
        _ = reader;
        _ = depth;
    }

    fn begin(self: *Classified, reader: *const Reader, kind: Kind, depth: u8) void {
        _ = self;
        _ = reader;
        _ = kind;
        _ = depth;
    }

    fn end(self: *Classified, reader: *const Reader, kind: Kind, depth: u8) void {
        _ = depth;
        if (kind != .number) return;
        self.numbers[self.count] = .{ .digits = reader.digits, .integer = reader.integer };
        self.count += 1;
    }
};

test "CM-78 the JSON reader accepts exactly RFC 8259 numbers, literals, strings and nesting, and classifies each number" {
    const numbers = [_]struct { []const u8, Digits, ?u64 }{
        .{ "0", .plain, 0 },
        .{ "7", .plain, 7 },
        .{ "18446744073709551615", .plain, 18446744073709551615 },
        .{ "18446744073709551616", .overflow, null },
        .{ "99999999999999999999999", .overflow, null },
        .{ "-0", .negative, null },
        .{ "-5", .negative, null },
        .{ "-18446744073709551616", .negative, null },
        .{ "0.5", .fractional, null },
        .{ "1.5", .fractional, null },
        .{ "1E+2", .fractional, null },
        .{ "18446744073709551615e0", .fractional, null },
        .{ "1.18446744073709551616", .fractional, null },
        .{ "18446744073709551616.5", .overflow, null },
        .{ "-1.5", .negative, null },
        .{ "-1e2", .negative, null },
    };
    const document = comptime blk: {
        var text: []const u8 = "{\"a\":[";
        for (numbers, 0..) |row, index| text = text ++ (if (index == 0) "" else ",") ++ row[0];
        break :blk text ++ "]}";
    };
    var reader: Reader = undefined;
    var classified: Classified = .{};
    try reader.read(document, &classified);
    try std.testing.expectEqual(numbers.len, classified.count);
    for (numbers, classified.numbers[0..classified.count]) |row, got| {
        try std.testing.expectEqual(row[1], got.digits);
        try std.testing.expectEqual(row[2], got.integer);
    }
    const documents = [_][]const u8{
        "{}",                                      " \t\r\n{ } \n",                   "{\"a\":1}",
        "{\"a\":[1,-2,3.5e+2,0,true,false,null]}", "{\"a\":{\"b\":{\"c\":[[],{}]}}}", "{\"a\\u0062\":\"\\ud83d\\ude00\\n\\/\"}",
        "{\"é\":\"日本\"}",
        "{\"a\":-0.0E-0}",                         "{\"a\":18446744073709551616}",    "[]",
        "1",                                       "\"a\"",                           "",
        "{",                                       "{\"a\"}",                         "{\"a\":}",
        "{\"a\":1,}",                              "{,}",                             "{\"a\":01}",
        "{\"a\":1.}",                              "{\"a\":.5}",                      "{\"a\":1e}",
        "{\"a\":-}",                               "{\"a\":+1}",                      "{\"a\":tru}",
        "{\"a\":truex}",                           "{\"a\":nul}",                     "{\"a\":\"\x01\"}",
        "{\"a\":\"\\x\"}",                         "{\"a\":\"\\u12\"}",               "{\"a\":\"\\ud800\"}",
        "{\"a\":\"\\ud800\\u0041\"}",              "{\"a\":\"\\udc00\"}",             "{\"a\":\"\xc3\"}",
        "{\"a\":\"\xc0\x80\"}",                    "{\"a\":\"\xed\xa0\x80\"}",        "{\"a\":\"\xf4\x90\x80\x80\"}",
        "{\"a\":\"\xff\"}",                        "{\"a\":\"\xe6\x97\"}",            "{\"a\":1}x",
        "{\"a\":1}{}",                             "{\"a\":[1}",                      "{\"a\":{]}",
        "{1:2}",                                   "{\"a\" 1}",                       "{\"a\":1 \"b\":2}",
        "{\"a\":\"b\"",                            "{\"a\":[1,2",                     "{\"a\":1.2.3}",
        "{\"a\":0.1.2.3}",                         "{\"a\":1.2.3e4}",                 "{\"a\":1e2.3}",
        "{\"a\":1e2e3}",                           "{\"a\":1.5E+2.5}",                "{\"a\":[1.5,2e3,1E+2,-0e-0,0.25]}",
    };
    for (documents) |document_case| try expectReadAsStd(document_case);
    try expectNumbersAsStd();
}

fn expectNumbersAsStd() !void {
    const alphabet = "01-+.eE";
    var spelling: [5]u8 = undefined;
    var buffer: [16]u8 = undefined;
    for (1..spelling.len + 1) |length| {
        for (0..std.math.pow(usize, alphabet.len, length)) |index| {
            var rest = index;
            for (spelling[0..length]) |*byte| {
                byte.* = alphabet[rest % alphabet.len];
                rest /= alphabet.len;
            }
            for ([_][2][]const u8{ .{ "{\"a\":", "}" }, .{ "{\"a\":[", ",1]}" } }) |wrapper| {
                try expectReadAsStd(try std.fmt.bufPrint(&buffer, "{s}{s}{s}", .{ wrapper[0], spelling[0..length], wrapper[1] }));
            }
        }
    }
}

fn expectReadAsStd(document: []const u8) !void {
    const expected = document.len != 0 and std.mem.trimStart(u8, document, " \t\r\n")[0] == '{' and
        try std.json.validate(std.testing.allocator, document);
    var recorder: Recorder = .{};
    try std.testing.expectEqual(expected, readForTesting(document, &recorder));
    const Source = struct {
        bytes: []const u8,
        position: usize = 0,
        pub fn peek(self: *@This()) !?u8 {
            return if (self.position < self.bytes.len) self.bytes[self.position] else null;
        }
        pub fn take(self: *@This()) !u8 {
            defer self.position += 1;
            return self.bytes[self.position];
        }
    };
    var source: Source = .{ .bytes = document };
    var reader: Reader = undefined;
    var streamed: Recorder = .{};
    const accepted = if (reader.readSource(&source, &streamed)) |_| true else |_| false;
    try std.testing.expectEqual(expected, accepted);
    if (accepted) try std.testing.expectEqualStrings(recorder.events(), streamed.events());
}

test "both readers fail a document that ends inside an escape for its first invalid byte" {
    for ([_]struct { []const u8, Error }{
        .{ "{\"a\":\"\\ud83d\\ude\x92", error.InvalidJsonEscape },
        .{ "{\"a\":\"\\ud83dx", error.InvalidJsonSurrogate },
        .{ "{\"a\":\"\\ud83d\\ud8", error.UnexpectedJsonEnd },
    }) |case| {
        var reader: Reader = undefined;
        var recorder: Recorder = .{};
        try std.testing.expectError(case[1], reader.read(case[0], &recorder));
        var source: struct {
            bytes: []const u8,
            at: usize = 0,
            pub fn peek(self: *@This()) !?u8 {
                return if (self.at < self.bytes.len) self.bytes[self.at] else null;
            }
            pub fn take(self: *@This()) !u8 {
                defer self.at += 1;
                return self.bytes[self.at];
            }
        } = .{ .bytes = case[0] };
        try std.testing.expectError(case[1], reader.readSource(&source, &recorder));
    }
}

test "the reader reports keys and values with their depths, ranges and decoded starts" {
    var recorder: Recorder = .{};
    try std.testing.expect(readForTesting("{\"co\\u0064e\":\"x\\n\",\"n\":[7,1.5,-1],\"t\":true}", &recorder));
    try std.testing.expectEqualStrings(
        "O0 k1[2,9]code S1 s1[14,3]x\n k1[20,1]n A1 N2 n2=7 N2 n2=null N2 n2=null a1 k1[35,1]t L1 l1 o0 ",
        recorder.events(),
    );
    const long = comptime "{\"" ++ repeat("k", max_text_bytes + 1) ++ "\":\"" ++ repeat("v", max_text_bytes) ++ "\"}";
    recorder.length = 0;
    try std.testing.expect(readForTesting(long, &recorder));
    try std.testing.expectEqualStrings(
        "O0 k1[2,65]null S1 s1[70,64]" ++ comptime repeat("v", max_text_bytes) ++ " o0 ",
        recorder.events(),
    );
}

test "a value nests at most max_depth deep" {
    var buffer: [2 * max_depth + 8]u8 = undefined;
    for ([_]usize{ max_depth - 1, max_depth }) |arrays| {
        var writer: std.Io.Writer = .fixed(&buffer);
        try writer.writeAll("{\"a\":");
        for (0..arrays) |_| try writer.writeByte('[');
        try writer.writeByte('1');
        for (0..arrays) |_| try writer.writeByte(']');
        try writer.writeByte('}');
        var recorder: Recorder = .{};
        try std.testing.expectEqual(arrays + 1 <= max_depth, readForTesting(writer.buffered(), &recorder));
    }
}

test "CM-77 a reader reports array nesting and the kept prefix of the current string at every depth" {
    const long_key = comptime repeat("k", max_text_bytes + 1);
    const long_value = comptime repeat("v", max_text_bytes + 1);
    const kept_key = comptime repeat("k", max_text_bytes);
    const kept_value = comptime repeat("v", max_text_bytes);
    const rows = .{
        .{ "{\"a\":[1,\"x\",{\"k\":[true]}]}", "O0o k1o=a A1o N2a S2a s2=x O2a k3o=k A3o L4a a3 o2 a1 o0 " },
        .{ "{\"a\":[{\"b\":[null,{}]}],\"c\":\"v\"}", "O0o k1o=a A1o O2a k3o=b A3o L4a O4a o4 a3 o2 a1 k1o=c S1o s1=v o0 " },
        .{ "{\"" ++ long_key ++ "\":[{\"" ++ long_key ++ "\":\"" ++ long_value ++ "\"}]}", "O0o k1o=" ++ kept_key ++ " A1o O2a k3o=" ++ kept_key ++ " S3o s3=" ++ kept_value ++ " o2 a1 o0 " },
    };
    inline for (rows) |row| {
        var probe: Nesting = .{};
        var reader: Reader = undefined;
        try reader.read(row[0], &probe);
        try std.testing.expectEqualStrings(row[1], probe.events());
    }
}

test "plain runs end at the first quote, backslash, control or non-ASCII byte at every position" {
    var bytes: [40]u8 = undefined;
    for ([_]u8{ '"', '\\', 0x00, 0x1f, 0x80, 0xff }) |stop| {
        for (0..bytes.len + 1) |at| {
            for (&bytes, 0..) |*byte, index| byte.* = ([_]u8{ 0x20, 0x21, 'a', 0x7e, 0x7f })[index % 5];
            if (at < bytes.len) bytes[at] = stop;
            try std.testing.expectEqual(at, plainLength(&bytes));
        }
    }
}
