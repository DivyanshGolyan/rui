const std = @import("std");
const output = @import("output_record.zig");

pub const capacity = 32;
pub const max_bytes = 4096;
const max_integer = std.math.maxInt(i64);
const Error = error{CorruptStore};

pub const Part = struct {
    ordinal: u64,
    array: u8,
    kind: u8,
    text_length: ?u64 = null,
    text_content_id: ?u64 = null,
    extras_content_id: u64,
};

pub fn pageIndex(ordinal: u64) u64 {
    return ordinal / capacity;
}

const Page = struct {
    index: u64,
    slots: [capacity]?Part = @splat(null),

    fn put(self: *Page, part: Part) Error!void {
        if (part.ordinal > max_integer or pageIndex(part.ordinal) != self.index) return error.CorruptStore;
        const slot = &self.slots[@intCast(part.ordinal % capacity)];
        if (slot.* != null) return error.CorruptStore;
        const kind = std.enums.fromInt(output.PartKind, part.kind) orelse return error.CorruptStore;
        const hosted_target = 3;
        const valid_array = switch (kind) {
            .opaque_block => part.array == @backingInt(output.PartArray.content) or part.array == @backingInt(output.PartArray.summary) or part.array == hosted_target,
            .summary_text => part.array == @backingInt(output.PartArray.summary),
            .output_text, .refusal, .reasoning_text => part.array == @backingInt(output.PartArray.content),
        };
        if (!valid_array) return error.CorruptStore;
        if ((part.text_length != null) != (kind == .output_text or kind == .refusal)) return error.CorruptStore;
        if ((part.text_content_id != null) != (kind == .summary_text or kind == .reasoning_text)) return error.CorruptStore;
        if ((part.text_length orelse 0) > max_integer) return error.CorruptStore;
        if (part.text_content_id) |id| if (id == 0 or id > max_integer) return error.CorruptStore;
        if (part.extras_content_id == 0 or part.extras_content_id > max_integer) return error.CorruptStore;
        slot.* = part;
    }
};

pub fn encode(page: u64, parts: []const Part, buffer: *[max_bytes]u8) Error![]const u8 {
    if (parts.len == 0 or parts.len > capacity) return error.CorruptStore;
    var ordered: Page = .{ .index = page };
    for (parts) |part| try ordered.put(part);
    var writer = std.Io.Writer.fixed(buffer);
    writer.writeByte('[') catch return error.CorruptStore;
    for (&ordered.slots) |*slot| {
        const part = slot.* orelse continue;
        if (writer.buffered().len > 1) writer.writeByte(',') catch return error.CorruptStore;
        std.json.Stringify.value(.{ part.ordinal, part.array, part.kind, part.text_length, part.text_content_id, part.extras_content_id }, .{}, &writer) catch return error.CorruptStore;
    }
    writer.writeByte(']') catch return error.CorruptStore;
    return writer.buffered();
}

pub const Reference = enum { text_content_id, extras_content_id };

pub fn leadingReferenceSql(comptime column: []const u8, comptime reference: Reference) []const u8 {
    const index = switch (reference) {
        .text_content_id => "4",
        .extras_content_id => "5",
    };
    return "@json_int(" ++ column ++ ",'$[0][" ++ index ++ "]')";
}

pub fn decode(page: u64, bytes: []const u8, buffer: *[capacity]Part) Error![]const Part {
    if (bytes.len > max_bytes) return error.CorruptStore;
    var scratch: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    var scanner = std.json.Scanner.initCompleteInput(fixed.allocator(), bytes);
    defer scanner.deinit();
    if (try next(&scanner) != .array_begin) return error.CorruptStore;
    var ordered: Page = .{ .index = page };
    while (true) {
        switch (try next(&scanner)) {
            .array_end => break,
            .array_begin => {},
            else => return error.CorruptStore,
        }
        const part: Part = .{
            .ordinal = try integer(u64, try next(&scanner)),
            .array = try integer(u8, try next(&scanner)),
            .kind = try integer(u8, try next(&scanner)),
            .text_length = try nullable(try next(&scanner)),
            .text_content_id = try nullable(try next(&scanner)),
            .extras_content_id = try integer(u64, try next(&scanner)),
        };
        if (try next(&scanner) != .array_end) return error.CorruptStore;
        try ordered.put(part);
    }
    if (try next(&scanner) != .end_of_document) return error.CorruptStore;
    var count: usize = 0;
    for (&ordered.slots) |*slot| {
        buffer[count] = slot.* orelse continue;
        count += 1;
    }
    if (count == 0) return error.CorruptStore;
    return buffer[0..count];
}

fn next(scanner: *std.json.Scanner) Error!std.json.Token {
    return scanner.next() catch error.CorruptStore;
}

fn integer(comptime T: type, token: std.json.Token) Error!T {
    if (token != .number) return error.CorruptStore;
    return std.fmt.parseUnsigned(T, token.number, 10) catch error.CorruptStore;
}

fn nullable(token: std.json.Token) Error!?u64 {
    return if (token == .null) null else try integer(u64, token);
}

test "packed parts order sparse MySQL tuples and emit canonical JSON" {
    const first: Part = .{ .ordinal = 0, .array = 1, .kind = 1, .text_length = 0, .extras_content_id = 1 };
    const last: Part = .{ .ordinal = 31, .array = 3, .kind = 0, .extras_content_id = 2 };
    var parts: [capacity]Part = undefined;
    const rows = try decode(0, " [[31, 3, 0, null, null, 2], [0, 1, 1, 0, null, 1]]\n", &parts);
    try std.testing.expectEqualDeep(@as([]const Part, &.{ first, last }), rows);
    var bytes: [max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("[[0,1,1,0,null,1],[31,3,0,null,null,2]]", try encode(0, &.{ last, first }, &bytes));
}

test "a leading reference path names the first tuple's text and extras ids" {
    var bytes: [max_bytes]u8 = undefined;
    const encoded = try encode(0, &.{.{ .ordinal = 0, .array = 2, .kind = 3, .text_content_id = 7, .extras_content_id = 9 }}, &bytes);
    const tuples = try std.json.parseFromSlice([]const [6]?u64, std.testing.allocator, encoded, .{});
    defer tuples.deinit();
    try std.testing.expectEqualStrings("@json_int(e.item_parts,'$[0][4]')", comptime leadingReferenceSql("e.item_parts", .text_content_id));
    try std.testing.expectEqual(@as(?u64, 7), tuples.value[0][4]);
    try std.testing.expectEqualStrings("@json_int(e.item_parts,'$[0][5]')", comptime leadingReferenceSql("e.item_parts", .extras_content_id));
    try std.testing.expectEqual(@as(?u64, 9), tuples.value[0][5]);
}

test "packed parts split at ordinal 32 and retain every catalog shape" {
    try std.testing.expectEqual(0, pageIndex(31));
    try std.testing.expectEqual(1, pageIndex(32));
    const expected: []const Part = &.{
        .{ .ordinal = 32, .array = 1, .kind = 0, .extras_content_id = 1 },
        .{ .ordinal = 33, .array = 2, .kind = 0, .extras_content_id = 2 },
        .{ .ordinal = 34, .array = 3, .kind = 0, .extras_content_id = 3 },
        .{ .ordinal = 35, .array = 1, .kind = 1, .text_length = max_integer, .extras_content_id = 4 },
        .{ .ordinal = 36, .array = 1, .kind = 2, .text_length = 7, .extras_content_id = 5 },
        .{ .ordinal = 37, .array = 2, .kind = 3, .text_content_id = 9, .extras_content_id = 6 },
        .{ .ordinal = 38, .array = 1, .kind = 4, .text_content_id = 10, .extras_content_id = 7 },
    };
    var bytes: [max_bytes]u8 = undefined;
    var parts: [capacity]Part = undefined;
    const encoded = try encode(1, expected, &bytes);
    try std.testing.expectEqualDeep(expected, try decode(1, encoded, &parts));
    try std.testing.expectError(error.CorruptStore, decode(0, encoded, &parts));
    try std.testing.expectError(error.CorruptStore, encode(0, expected, &bytes));
    try std.testing.expectError(error.CorruptStore, encode(1, &.{ expected[0], expected[0] }, &bytes));
    try std.testing.expectError(error.CorruptStore, encode(1, &.{}, &bytes));
}

test "packed parts fit the last full page of signed SQL integers" {
    var expected: [32]Part = undefined;
    for (&expected, 0..) |*part, i| part.* = .{
        .ordinal = @as(u64, max_integer - 31) + i,
        .array = 1,
        .kind = 4,
        .text_content_id = max_integer,
        .extras_content_id = max_integer,
    };
    var bytes: [4096]u8 = undefined;
    var parts: [32]Part = undefined;
    const page = pageIndex(max_integer);
    const encoded = try encode(page, &expected, &bytes);
    try std.testing.expectEqualDeep(@as([]const Part, &expected), try decode(page, encoded, &parts));
}

test "packed parts reject oversized pages before trimming whitespace" {
    var bytes: [4097]u8 = @splat(' ');
    const one = "[[0,1,0,null,null,1]]";
    @memcpy(bytes[0..one.len], one);
    var parts: [capacity]Part = undefined;
    try std.testing.expectEqual(1, (try decode(0, bytes[0..4096], &parts)).len);
    try std.testing.expectError(error.CorruptStore, decode(0, &bytes, &parts));
}

test "packed parts reject malformed tuples, duplicate ordinals and invalid fields" {
    var parts: [capacity]Part = undefined;
    for ([_][]const u8{
        "",                         "[]",                      "{}",                                        "[null]",                               "[[]]",                                    "[[0,1,0,null,null,1]",    "[[0,1,0,null,null,1]]x",
        "[[0,1,0,null,null]]",      "[[0,1,0,null,null,1,2]]", "[[0,1,0,null,null,1],[0,2,0,null,null,2]]", "[[32,1,0,null,null,1]]",               "[[-1,1,0,null,null,1]]",                  "[[0.0,1,0,null,null,1]]", "[[\"0\",1,0,null,null,1]]",
        "[[0,0,0,null,null,1]]",    "[[0,4,0,null,null,1]]",   "[[0,257,0,null,null,1]]",                   "[[0,1,5,null,null,1]]",                "[[0,2,1,1,null,1]]",                      "[[0,3,2,0,null,1]]",      "[[0,1,3,null,1,1]]",
        "[[0,2,4,null,1,1]]",       "[[0,1,0,0,null,1]]",      "[[0,1,1,null,null,1]]",                     "[[0,1,2,0,1,1]]",                      "[[0,2,3,null,null,1]]",                   "[[0,1,4,null,0,1]]",      "[[0,1,0,null,null,0]]",
        "[[0,1,0,null,null,null]]", "[[0,1,1,-1,null,1]]",     "[[0,1,1,9223372036854775808,null,1]]",      "[[0,1,4,null,9223372036854775808,1]]", "[[0,1,0,null,null,9223372036854775808]]",
    }) |bytes| try std.testing.expectError(error.CorruptStore, decode(0, bytes, &parts));
    try std.testing.expectError(error.CorruptStore, decode(288230376151711744, "[[9223372036854775808,1,0,null,null,1]]", &parts));
}
