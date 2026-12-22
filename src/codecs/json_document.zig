const std = @import("std");
const json = @import("json.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Error = json.Error;

pub fn check(bytes: []const u8) Error!void {
    var reader: json.Reader = undefined;
    try reader.read(bytes, Ignore{});
}

const Ignore = struct {
    pub fn key(_: Ignore, _: *json.Reader, _: u8) void {}
    pub fn begin(_: Ignore, _: *json.Reader, _: json.Kind, _: u8) void {}
    pub fn end(_: Ignore, _: *json.Reader, _: json.Kind, _: u8) void {}
};

pub const Kind = enum { object, array, string, number, true_value, false_value, null_value };

pub fn kind(value: []const u8) Kind {
    return switch (value[0]) {
        '{' => .object,
        '[' => .array,
        '"' => .string,
        't' => .true_value,
        'f' => .false_value,
        'n' => .null_value,
        else => .number,
    };
}

pub const Member = struct {
    key: []const u8,
    value: []const u8,
};

pub const Members = struct {
    object: []const u8,
    at: usize,

    pub fn init(object: []const u8) Members {
        std.debug.assert(object[0] == '{');
        return .{ .object = object, .at = 1 };
    }

    pub fn next(self: *Members) ?Member {
        var at = json.skipSpace(self.object, self.at);
        if (self.object[at] == ',') at = json.skipSpace(self.object, at + 1);
        if (self.object[at] == '}') {
            self.at = at;
            return null;
        }
        const key = json.stringAt(self.object, at);
        at = json.skipSpace(self.object, key.end);
        std.debug.assert(self.object[at] == ':');
        at = json.skipSpace(self.object, at + 1);
        const end = json.valueEnd(self.object, at);
        self.at = end;
        return .{ .key = slice(self.object, key.contents), .value = self.object[at..end] };
    }
};

pub const Items = struct {
    array: []const u8,
    at: usize,

    pub fn init(array: []const u8) Items {
        std.debug.assert(array[0] == '[');
        return .{ .array = array, .at = 1 };
    }

    pub fn next(self: *Items) ?[]const u8 {
        var at = json.skipSpace(self.array, self.at);
        if (self.array[at] == ',') at = json.skipSpace(self.array, at + 1);
        if (self.array[at] == ']') {
            self.at = at;
            return null;
        }
        const end = json.valueEnd(self.array, at);
        self.at = end;
        return self.array[at..end];
    }
};

fn slice(document: []const u8, range: anytype) []const u8 {
    return document[@intCast(range.start)..][0..@intCast(range.length)];
}

pub fn keyIs(written: []const u8, name: []const u8) bool {
    if (std.mem.indexOfScalar(u8, written, '\\') == null) return std.mem.eql(u8, written, name);
    var text: json.Text = .{ .length = 0 };
    json.decode(written, &text);
    return std.mem.eql(u8, text.slice() orelse return false, name);
}

pub fn member(object: []const u8, name: []const u8) ?[]const u8 {
    var members = Members.init(object);
    while (members.next()) |found| {
        if (keyIs(found.key, name)) return found.value;
    }
    return null;
}

pub fn contents(string: []const u8) []const u8 {
    std.debug.assert(kind(string) == .string);
    return string[1 .. string.len - 1];
}

pub fn writeDecoded(writer: *std.Io.Writer, string_contents: []const u8) std.Io.Writer.Error!void {
    var sink: Sink = .{ .writer = writer };
    json.decodeContents(string_contents, &sink);
    return sink.failure orelse {};
}

pub fn decodedLength(string_contents: []const u8) usize {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    writeDecoded(&counter.writer, string_contents) catch unreachable;
    return @intCast(counter.fullCount());
}

const Sink = struct {
    writer: *std.Io.Writer,
    failure: ?std.Io.Writer.Error = null,

    pub fn append(self: *Sink, bytes: []const u8, _: ?u21) void {
        if (self.failure != null) return;
        self.writer.writeAll(bytes) catch |err| {
            self.failure = err;
        };
    }
};

pub fn writeString(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    std.debug.assert(std.unicode.utf8ValidateSlice(text));
    try writer.writeByte('"');
    var start: usize = 0;
    for (text, 0..) |byte, index| {
        if (byte != '"' and byte != '\\' and byte >= 0x20) continue;
        try writer.writeAll(text[start..index]);
        switch (byte) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => try writer.print("\\u{x:0>4}", .{byte}),
        }
        start = index + 1;
    }
    try writer.writeAll(text[start..]);
    try writer.writeByte('"');
}

pub const Meaning = struct {
    path: [json.max_depth + 1][32]u8,
    position: [json.max_depth + 1]u64,
    key_digest: [32]u8,
    number_start: usize,
    bytes: []const u8,
    sum: u256,

    const Tag = enum(u8) { member, element, object, array, string, number, literal };

    pub fn digest(self: *Meaning, object: []const u8) [32]u8 {
        self.bytes = object;
        self.sum = 0;
        var reader: json.Reader = undefined;
        reader.read(object, self) catch unreachable;
        var out: [32]u8 = undefined;
        std.mem.writeInt(u256, &out, self.sum, .little);
        return out;
    }

    pub fn key(self: *Meaning, reader: *json.Reader, _: u8) void {
        var hash: Sha256 = .init(.{});
        self.decoded(&hash, reader);
        self.key_digest = hash.finalResult();
    }

    pub fn begin(self: *Meaning, reader: *json.Reader, value: json.Kind, depth: u8) void {
        if (depth == 0) {
            self.path[0] = @splat(0);
        } else {
            var hash: Sha256 = .init(.{});
            hash.update(&self.path[depth - 1]);
            if (reader.inArray(depth)) {
                hash.update(&.{@backingInt(Tag.element)});
                hash.update(&std.mem.toBytes(std.mem.nativeToLittle(u64, self.position[depth - 1])));
                self.position[depth - 1] += 1;
            } else {
                hash.update(&.{@backingInt(Tag.member)});
                hash.update(&self.key_digest);
            }
            self.path[depth] = hash.finalResult();
        }
        switch (value) {
            .object, .array => {
                self.position[depth] = 0;
                var hash = self.leaf(depth, if (value == .object) .object else .array);
                self.add(&hash);
            },
            .number => self.number_start = @intCast(reader.offset),
            .string, .literal => {},
        }
    }

    pub fn end(self: *Meaning, reader: *json.Reader, value: json.Kind, depth: u8) void {
        var hash: Sha256 = undefined;
        switch (value) {
            .object, .array => return,
            .string => {
                hash = self.leaf(depth, .string);
                self.decoded(&hash, reader);
            },
            .number => {
                hash = self.leaf(depth, .number);
                hash.update(self.bytes[self.number_start..@intCast(reader.offset)]);
            },
            .literal => {
                hash = self.leaf(depth, .literal);
                hash.update(&.{@backingInt(reader.literalValue())});
            },
        }
        self.add(&hash);
    }

    fn leaf(self: *const Meaning, depth: u8, tag: Tag) Sha256 {
        var hash: Sha256 = .init(.{});
        hash.update(&self.path[depth]);
        hash.update(&.{@backingInt(tag)});
        return hash;
    }

    fn add(self: *Meaning, hash: *Sha256) void {
        self.sum +%= std.mem.readInt(u256, &hash.finalResult(), .little);
    }

    fn decoded(self: *const Meaning, hash: *Sha256, reader: *const json.Reader) void {
        var sink: HashSink = .{ .hash = hash };
        json.decodeContents(slice(self.bytes, reader.string()), &sink);
    }

    const HashSink = struct {
        hash: *Sha256,

        pub fn append(self: *HashSink, bytes: []const u8, _: ?u21) void {
            self.hash.update(bytes);
        }
    };
};

test "a meaning digest ignores spelling, spacing and member order, and nothing else" {
    const equal = [_][2][]const u8{
        .{ "{\"a\":1,\"b\":[2,3]}", " { \"b\" : [ 2 , 3 ] , \"a\" : 1 } " },
        .{ "{\"a\":{\"b\":{},\"c\":[]}}", "{\"a\":{\"c\":[\n],\"b\":{\t}}}" },
        .{ "{\"key\":\"é/\\n\"}", "{\"k\\u0065y\":\"\\u00e9\\/\\u000a\"}" },
        .{ "{\"a\":[{\"x\":true,\"y\":null}]}", "{\"a\":[{\"y\":null,\"x\":true}]}" },
    };
    const unequal = [_][2][]const u8{
        .{ "{\"a\":[1,2]}", "{\"a\":[2,1]}" },
        .{ "{\"a\":1}", "{\"b\":1}" },
        .{ "{\"a\":1}", "{\"a\":1,\"b\":null}" },
        .{ "{\"a\":\"x\"}", "{\"a\":\"y\"}" },
        .{ "{\"a\":\"1\"}", "{\"a\":1}" },
        .{ "{\"a\":\"true\"}", "{\"a\":true}" },
        .{ "{\"a\":true}", "{\"a\":false}" },
        .{ "{\"a\":false}", "{\"a\":null}" },
        .{ "{\"a\":1}", "{\"a\":1.0}" },
        .{ "{\"a\":10}", "{\"a\":1e1}" },
        .{ "{\"a\":[]}", "{\"a\":{}}" },
        .{ "{\"a\":[]}", "{}" },
        .{ "{\"a\":[[1],2]}", "{\"a\":[[1,2]]}" },
        .{ "{\"a\":{\"b\":1},\"c\":{}}", "{\"a\":{},\"c\":{\"b\":1}}" },
        .{ "{\"a\":[{\"x\":1},{\"y\":2}]}", "{\"a\":[{\"y\":2},{\"x\":1}]}" },
        .{ "{\"a\":1,\"a\":1}", "{\"a\":1}" },
    };
    var meaning: Meaning = undefined;
    inline for (.{ .{ &equal, true }, .{ &unequal, false } }) |table| {
        for (table[0]) |pair| {
            errdefer std.debug.print("{s} and {s}\n", .{ pair[0], pair[1] });
            try std.testing.expectEqual(table[1], std.mem.eql(u8, &meaning.digest(pair[0]), &meaning.digest(pair[1])));
        }
    }
}

test "members and items walk a checked message without copying it" {
    const message = " { \"a\" : [1, \"two\" , {\"x\":null}] ,\"b\\u0063\":true,\"a\":false } ";
    try check(message);
    const object = message[1 .. message.len - 1];
    var members = Members.init(object);
    const first = members.next().?;
    try std.testing.expectEqualStrings("a", first.key);
    try std.testing.expectEqual(Kind.array, kind(first.value));
    var items = Items.init(first.value);
    try std.testing.expectEqualStrings("1", items.next().?);
    try std.testing.expectEqualStrings("two", contents(items.next().?));
    try std.testing.expectEqualStrings("{\"x\":null}", items.next().?);
    try std.testing.expectEqual(null, items.next());
    const second = members.next().?;
    try std.testing.expect(keyIs(second.key, "bc"));
    try std.testing.expectEqual(Kind.true_value, kind(second.value));
    try std.testing.expectEqualStrings("false", members.next().?.value);
    try std.testing.expectEqual(null, members.next());

    try std.testing.expectEqualStrings("true", member(object, "bc").?);
    try std.testing.expectEqualStrings("[1, \"two\" , {\"x\":null}]", member(object, "a").?);
    try std.testing.expectEqual(null, member(object, "c"));
    var empty = Members.init("{ }");
    try std.testing.expectEqual(null, empty.next());
    var none = Items.init("[ ]");
    try std.testing.expectEqual(null, none.next());
}

test "strings decode and encode" {
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeDecoded(&writer, "a\\\"b\\u00e9\\n");
    try std.testing.expectEqualStrings("a\"b\xc3\xa9\n", writer.buffered());
    try std.testing.expectEqual(@as(usize, 6), decodedLength("a\\\"b\\u00e9\\n"));

    writer = .fixed(&buffer);
    try writeString(&writer, "q\"\\\n\r\t\x01\xc3\xa9");
    try std.testing.expectEqualStrings("\"q\\\"\\\\\\n\\r\\t\\u0001\xc3\xa9\"", writer.buffered());
    var check_buffer: [80]u8 = undefined;
    const wrapped = try std.fmt.bufPrint(&check_buffer, "{{\"k\":{s}}}", .{writer.buffered()});
    try check(wrapped);
}

test "check refuses what is not one object" {
    try std.testing.expectError(error.UnexpectedJsonDelimiter, check("[1]"));
    try std.testing.expectError(error.UnexpectedJsonEnd, check("{\"a\":"));
    try std.testing.expectError(error.TrailingJson, check("{} {}"));
}
