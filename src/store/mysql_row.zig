const std = @import("std");
const connection = @import("../connection.zig");
const Bounded = @import("../bounded.zig").Bounded;
const isBounded = @import("../bounded.zig").isBounded;
const mysql = @import("wire/mysql.zig");
const rsql = @import("rsql.zig");
const session_state = @import("../session_state.zig");
const isBlob = rsql.isBlob;

/// MySQL: character set 63 is `binary`, a column of bytes, not text. Numbers
/// carry it too, so a column of bytes is a string type with it.
const binary_charset = 63;

pub const Kind = enum(u8) {
    integer,
    bytes,
    other,
};

pub fn kindOf(column: mysql.Column) Kind {
    return switch (column.type) {
        // MySQL: SUM of integers returns a DECIMAL; its digits
        // parse as an integer only when it has no fraction.
        .tiny, .short, .long, .longlong, .int24, .decimal, .newdecimal => .integer,
        .varchar, .var_string, .string, .tiny_blob, .medium_blob, .long_blob, .blob => if (column.charset == binary_charset) .bytes else .other,
        else => .other,
    };
}

pub fn columnCount(comptime Row: type) usize {
    var count: usize = 0;
    inline for (@typeInfo(Row).@"struct".field_types) |Field| count += if (Field == rsql.SessionHead) rsql.session_head_names.len else 1;
    return count;
}

pub fn Columns(comptime Row: type) type {
    return struct { kinds: [columnCount(Row)]Kind };
}

pub fn readColumns(comptime Row: type, source: anytype, count: u16) !Columns(Row) {
    if (count != comptime columnCount(Row)) return error.CorruptStore;
    var columns: Columns(Row) = undefined;
    for (&columns.kinds) |*kind| switch (try source.next()) {
        .column => |column| kind.* = kindOf(column),
        else => return error.ProtocolViolation,
    };
    return columns;
}

pub fn decodeRow(comptime Row: type, columns: *const Columns(Row), source: anytype, row: *Row) !void {
    return decodeRowSeeing(Row, columns, source, row, null);
}

pub fn decodeRowSeeing(comptime Row: type, columns: *const Columns(Row), source: anytype, row: *Row, heads: ?*rsql.HeadsRead) !void {
    comptime var column: usize = 0;
    const info = @typeInfo(Row).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        if (Field == rsql.SessionHead) {
            const head = try decodeHead(columns.kinds[column..][0..rsql.session_head_names.len], source, &@field(row, name));
            rsql.HeadsRead.recordInto(heads, &@field(row, name).ref, head);
            column += rsql.session_head_names.len;
        } else {
            try decodeValue(Field, columns.kinds[column], try nextValue(source), source, &@field(row, name));
            column += 1;
        }
    }
}

fn nextValue(source: anytype) !?u32 {
    return switch (try source.next()) {
        .value => |len| len,
        else => error.ProtocolViolation,
    };
}

fn readBytes(source: anytype, destination: []u8) !void {
    var filled: usize = 0;
    while (filled < destination.len) switch (try source.next()) {
        .bytes => |bytes| {
            if (bytes.len > destination.len - filled) return error.ProtocolViolation;
            @memcpy(destination[filled..][0..bytes.len], bytes);
            filled += bytes.len;
        },
        else => return error.ProtocolViolation,
    };
}

fn skipBytes(source: anytype, len: usize) !void {
    var skipped: usize = 0;
    while (skipped < len) switch (try source.next()) {
        .bytes => |bytes| {
            if (bytes.len > len - skipped) return error.ProtocolViolation;
            skipped += bytes.len;
        },
        else => return error.ProtocolViolation,
    };
}

fn readCount(kind: Kind, len: ?u32, source: anytype) !u64 {
    const n = len orelse return error.CorruptStore;
    const max_digits = comptime std.fmt.count("{d}", .{std.math.maxInt(i64)});
    if (kind != .integer or n == 0 or n > max_digits) return error.CorruptStore;
    var digits: [max_digits]u8 = undefined;
    try readBytes(source, digits[0..n]);
    var value: u64 = 0;
    for (digits[0..n]) |digit| {
        if (digit < '0' or digit > '9') return error.CorruptStore;
        value = value * 10 + (digit - '0');
    }
    if (value > std.math.maxInt(i64)) return error.CorruptStore;
    return value;
}

fn readSigned(kind: Kind, len: ?u32, source: anytype) !i64 {
    const n = len orelse return error.CorruptStore;
    const max_bytes = comptime std.fmt.count("{d}", .{std.math.minInt(i64)});
    if (kind != .integer or n == 0 or n > max_bytes) return error.CorruptStore;
    var text: [max_bytes]u8 = undefined;
    try readBytes(source, text[0..n]);
    if (text[0] == '+') return error.CorruptStore;
    return std.fmt.parseInt(i64, text[0..n], 10) catch error.CorruptStore;
}

fn readPositive(kind: Kind, len: ?u32, source: anytype) !rsql.Positive {
    const value = try readCount(kind, len, source);
    if (value == 0) return error.CorruptStore;
    return .of(value);
}

fn readText(len: ?u32, source: anytype, destination: []u8) ![]const u8 {
    const n = len orelse return error.CorruptStore;
    if (n > destination.len) return error.CorruptStore;
    try readBytes(source, destination[0..n]);
    if (!std.unicode.utf8ValidateSlice(destination[0..n])) return error.CorruptStore;
    return destination[0..n];
}

fn decodeHead(kinds: *const [rsql.session_head_names.len]Kind, source: anytype, out: *rsql.SessionHead) !rsql.HeadsRead.Head {
    var ref: @FieldType(rsql.SessionHead, "ref") = undefined;
    if ((try readText(try nextValue(source), source, &ref)).len != ref.len) return error.CorruptStore;
    out.ref = ref;
    out.workspace_key = try readPositive(kinds[1], try nextValue(source), source);
    out.next_position = try readPositive(kinds[2], try nextValue(source), source);
    var head: rsql.HeadsRead.Head = .{ .state = try readState(kinds[3], try nextValue(source), source), .provider = undefined, .importing = undefined };
    head.provider = @as(connection.Name, undefined);
    try decodeValue(connection.Name, kinds[4], try nextValue(source), source, &head.provider.?);
    try decodeValue(bool, kinds[5], try nextValue(source), source, &head.importing);
    return head;
}

fn readState(kind: Kind, len: ?u32, source: anytype) !?session_state.State {
    const n = len orelse return null;
    var bytes: [session_state.detail.max_bytes]u8 = undefined;
    if (kind != .bytes or n > bytes.len) return error.CorruptStore;
    try readBytes(source, bytes[0..n]);
    return session_state.detail.decode(bytes[0..n]);
}

fn maxTagBytes(comptime Enum: type) usize {
    var maximum: usize = 0;
    for (std.meta.tags(Enum)) |value| maximum = @max(maximum, @tagName(value).len);
    return maximum;
}

fn decodeValue(comptime T: type, kind: Kind, len: ?u32, source: anytype, out: *T) !void {
    if (T == rsql.SessionHead) @compileError("rsql: a SessionHead is a Row field of its own, never optional or behind a pointer");
    if (T == rsql.Positive) {
        out.* = try readPositive(kind, len, source);
        return;
    }
    if (comptime isBounded(T)) {
        out.len = (try readText(len, source, &out.bytes)).len;
        return;
    }
    if (T == connection.Name) {
        var text: [connection.max_name_bytes]u8 = undefined;
        out.* = connection.Name.parse(try readText(len, source, &text)) orelse return error.CorruptStore;
        return;
    }
    if (T == rsql.Spill) {
        const n = len orelse {
            out.bytes = null;
            return;
        };
        if (kind != .bytes) return error.CorruptStore;
        const into = out.room.take(n) orelse {
            try skipBytes(source, n);
            out.bytes = null;
            return;
        };
        try readBytes(source, into);
        out.bytes = into;
        return;
    }
    if (comptime isBlob(T)) {
        const n = len orelse return error.CorruptStore;
        if (kind != .bytes or n > T.blob_capacity) return error.CorruptStore;
        try readBytes(source, out.bytes[0..n]);
        out.len = @intCast(n);
        return;
    }
    switch (@typeInfo(T)) {
        .pointer => |pointer| {
            comptime std.debug.assert(pointer.size == .one);
            try decodeValue(pointer.child, kind, len, source, out.*);
        },
        .optional => |optional| {
            if (len == null) {
                out.* = null;
            } else if (comptime isBounded(optional.child) or isBlob(optional.child)) {
                out.* = optional.child{ .len = 0 };
                try decodeValue(optional.child, kind, len, source, &out.*.?);
            } else {
                var present: optional.child = undefined;
                try decodeValue(optional.child, kind, len, source, &present);
                out.* = present;
            }
        },
        .bool => out.* = switch (try readCount(kind, len, source)) {
            0 => false,
            1 => true,
            else => return error.CorruptStore,
        },
        .int => |info| out.* = std.math.cast(T, if (info.signedness == .signed) try readSigned(kind, len, source) else try readCount(kind, len, source)) orelse return error.CorruptStore,
        .@"enum" => {
            var tag: [maxTagBytes(T)]u8 = undefined;
            out.* = std.meta.stringToEnum(T, try readText(len, source, &tag)) orelse return error.CorruptStore;
        },
        .array => |array| {
            comptime std.debug.assert(array.child == u8);
            if (kind != .bytes or len != array.len) return error.CorruptStore;
            try readBytes(source, out);
        },
        else => @compileError("rsql: " ++ @typeName(T) ++ " is not a typed statement value"),
    }
}

const Script = struct {
    events: []const mysql.Event,
    split: usize,
    at: usize = 0,
    offset: usize = 0,

    pub fn next(self: *Script) error{EndOfScript}!mysql.Event {
        if (self.at == self.events.len) return error.EndOfScript;
        const event = self.events[self.at];
        if (event != .bytes) {
            self.at += 1;
            return event;
        }
        const rest = event.bytes[self.offset..];
        const n = @min(rest.len, self.split);
        self.offset += n;
        if (self.offset == event.bytes.len) {
            self.at += 1;
            self.offset = 0;
        }
        return .{ .bytes = rest[0..n] };
    }
};

fn testColumn(column_type: mysql.ColumnType, charset: u16) mysql.Event {
    return .{ .column = .{ .name = "c", .type = column_type, .flags = @bitCast(@as(u16, 0)), .charset = charset } };
}

const utf8mb4_0900_bin = 309;
const integer_column = testColumn(.longlong, binary_charset);
const bytes_column = testColumn(.blob, binary_charset);
const text_column = testColumn(.var_string, utf8mb4_0900_bin);

fn testValue(comptime text: []const u8) [if (text.len == 0) 1 else 2]mysql.Event {
    return if (text.len == 0) .{.{ .value = 0 }} else .{ .{ .value = text.len }, .{ .bytes = text } };
}

fn decodeAll(comptime Row: type, events: []const mysql.Event, row: *Row, heads: *rsql.HeadsRead) !void {
    var largest: usize = 1;
    for (events) |event| {
        if (event == .bytes) largest = @max(largest, event.bytes.len);
    }
    for (1..largest + 1) |split| {
        var script: Script = .{ .events = events, .split = split };
        const columns = try readColumns(Row, &script, @intCast(columnCount(Row)));
        try decodeRowSeeing(Row, &columns, &script, row, heads);
        try std.testing.expectEqual(events.len, script.at);
    }
}

const Tag = enum { open, closed_for_good };

test "a row decodes each field type, its values streamed in pieces" {
    const Row = struct {
        id: rsql.Positive,
        count: u32,
        flag: bool,
        tag: Tag,
        digest: [3]u8,
        head: rsql.SessionHead,
        label: Bounded(8),
        blob: rsql.Blob(4),
        missing: ?u64,
        absent_label: ?Bounded(4),
        present_label: ?Bounded(4),
        into: *Bounded(16),
    };
    const events = [_]mysql.Event{
        integer_column, integer_column, integer_column, text_column, bytes_column, text_column,    integer_column, integer_column,
        bytes_column,   bytes_column,   integer_column, text_column, bytes_column, integer_column, text_column,    text_column,
        text_column,
    } ++ testValue("9223372036854775807") ++ testValue("0") ++ testValue("1") ++ testValue("closed_for_good") ++ testValue("\x00\xff\x10") ++
        testValue("abc123") ++ testValue("7") ++ testValue("8") ++ testValue(session_state.detail.idle_text) ++ testValue("codex") ++ testValue("1") ++ testValue("é!") ++ testValue("") ++
        [_]mysql.Event{ .{ .value = null }, .{ .value = null } } ++ testValue("ok") ++ testValue("in place");
    var target: Bounded(16) = .{ .len = 0 };
    var row: Row = undefined;
    row.into = &target;
    var heads: rsql.HeadsRead = .{};
    try decodeAll(Row, &events, &row, &heads);
    try std.testing.expectEqual(std.math.maxInt(i64), row.id.get());
    try std.testing.expectEqual(0, row.count);
    try std.testing.expect(row.flag);
    try std.testing.expectEqual(Tag.closed_for_good, row.tag);
    try std.testing.expectEqualSlices(u8, "\x00\xff\x10", &row.digest);
    try std.testing.expectEqualSlices(u8, "abc123", &row.head.ref);
    try std.testing.expectEqual(7, row.head.workspace_key.get());
    try std.testing.expectEqual(8, row.head.next_position.get());
    try std.testing.expectEqual(@as(?rsql.HeadsRead.Found, .{ .state = .idle }), heads.find(&row.head.ref));
    const committed = heads.committed(&row.head.ref).?;
    try std.testing.expectEqualStrings("codex", committed.provider.?.slice());
    try std.testing.expect(committed.importing);
    try std.testing.expectEqualStrings("é!", row.label.slice());
    try std.testing.expectEqual(0, row.blob.len);
    try std.testing.expectEqual(null, row.missing);
    try std.testing.expectEqual(null, row.absent_label);
    try std.testing.expectEqualStrings("ok", row.present_label.?.slice());
    try std.testing.expectEqualStrings("in place", target.slice());
}

test "Spill bytes land in the room in column order, and bytes that do not fit read as absent and are skipped" {
    const Row = struct { first: rsql.Spill, second: rsql.Spill, after: u64 };
    const Case = struct { room: usize, first_null: bool = false, first: ?[]const u8, second: ?[]const u8 };
    const cases = [_]Case{
        .{ .room = 7, .first = "abcd", .second = "xyz" },
        .{ .room = 6, .first = "abcd", .second = null },
        .{ .room = 3, .first = null, .second = "xyz" },
        .{ .room = 0, .first = null, .second = null },
        .{ .room = 3, .first_null = true, .first = null, .second = "xyz" },
    };
    for (cases) |case| {
        const first: []const mysql.Event = if (case.first_null) &.{.{ .value = null }} else &testValue("abcd");
        const events = [_]mysql.Event{ bytes_column, bytes_column, integer_column } ++ testValue("xyz") ++ testValue("5");
        const all = try std.mem.concat(std.testing.allocator, mysql.Event, &.{ events[0..3], first, events[3..] });
        defer std.testing.allocator.free(all);
        for (1..5) |split| {
            var storage: [8]u8 = undefined;
            var room: rsql.Spill.Room = .{ .free = storage[0..case.room] };
            var row: Row = undefined;
            var script: Script = .{ .events = all, .split = split };
            const columns = try readColumns(Row, &script, @intCast(columnCount(Row)));
            rsql.startSpills(Row, &row, &room);
            try decodeRow(Row, &columns, &script, &row);
            try std.testing.expectEqual(all.len, script.at);
            try expectSpill(case.first, row.first.bytes);
            try std.testing.expectEqual(5, row.after);
            try expectSpill(case.second, row.second.bytes);
            if (row.second.bytes) |bytes| try std.testing.expectEqual(storage[if (row.first.bytes) |taken| taken.len else 0..].ptr, bytes.ptr);
        }
    }
}

fn expectSpill(want: ?[]const u8, got: ?[]const u8) !void {
    if (want) |bytes| try std.testing.expectEqualStrings(bytes, got.?) else try std.testing.expectEqual(null, got);
}

fn expectCorrupt(comptime Field: type, kind: mysql.Event, events: []const mysql.Event) !void {
    const Row = struct { field: Field };
    var script: Script = .{ .events = events, .split = 1 };
    const columns: Columns(Row) = .{ .kinds = .{kindOf(kind.column)} };
    var row: Row = undefined;
    try std.testing.expectError(error.CorruptStore, decodeRow(Row, &columns, &script, &row));
}

test "a value that breaks its field's type is CorruptStore" {
    try expectCorrupt(u64, integer_column, &testValue("-1"));
    try expectCorrupt(u64, integer_column, &testValue("9223372036854775808"));
    try expectCorrupt(u64, integer_column, &testValue("12345678901234567890"));
    try expectCorrupt(u64, integer_column, &testValue("1.5"));
    try expectCorrupt(u64, integer_column, &testValue(""));
    try expectCorrupt(u64, text_column, &testValue("1"));
    try expectCorrupt(u8, integer_column, &testValue("256"));
    try expectCorrupt(rsql.Positive, integer_column, &testValue("0"));
    try expectCorrupt(bool, integer_column, &testValue("2"));
    try expectCorrupt(u64, integer_column, &.{.{ .value = null }});
    try expectCorrupt([2]u8, text_column, &testValue("ab"));
    try expectCorrupt([2]u8, testColumn(.long, binary_charset), &testValue("12"));
    try expectCorrupt([2]u8, bytes_column, &testValue("abc"));
    try expectCorrupt(rsql.Blob(2), bytes_column, &testValue("abc"));
    try expectCorrupt(rsql.Blob(2), text_column, &testValue("ab"));
    try expectCorrupt(Bounded(2), text_column, &testValue("abc"));
    try expectCorrupt(Bounded(2), text_column, &testValue("\xff"));
    try expectCorrupt(Tag, text_column, &testValue("shut"));
    try expectCorrupt(Tag, text_column, &testValue("closed_for_good!"));
    try expectCorrupt(Bounded(2), text_column, &.{.{ .value = null }});
}

test "a Session head whose numbers are damaged still names its Session" {
    const Row = struct { head: rsql.SessionHead };
    const events = testValue("abc123") ++ testValue("0");
    var script: Script = .{ .events = &events, .split = 1 };
    const columns: Columns(Row) = .{ .kinds = .{ .other, .integer, .integer, .bytes, .other, .integer } };
    var row: Row = undefined;
    try std.testing.expectError(error.CorruptStore, decodeRow(Row, &columns, &script, &row));
    try std.testing.expectEqualStrings("abc123", &row.head.ref);
}

test "a result of another column count is CorruptStore" {
    const Row = struct { a: u64, head: rsql.SessionHead };
    var script: Script = .{ .events = &.{}, .split = 1 };
    try std.testing.expectError(error.CorruptStore, readColumns(Row, &script, 2));
    try std.testing.expectEqual(7, columnCount(Row));
}

test "column kinds: integers and DECIMAL, bytes by the binary character set" {
    try std.testing.expectEqual(Kind.integer, kindOf(testColumn(.newdecimal, binary_charset).column));
    try std.testing.expectEqual(Kind.integer, kindOf(testColumn(.tiny, binary_charset).column));
    try std.testing.expectEqual(Kind.bytes, kindOf(testColumn(.var_string, binary_charset).column));
    try std.testing.expectEqual(Kind.bytes, kindOf(testColumn(.medium_blob, binary_charset).column));
    try std.testing.expectEqual(Kind.other, kindOf(testColumn(.medium_blob, utf8mb4_0900_bin).column));
    try std.testing.expectEqual(Kind.other, kindOf(testColumn(.datetime, binary_charset).column));
}
