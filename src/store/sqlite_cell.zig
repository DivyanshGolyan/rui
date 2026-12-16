const std = @import("std");
const connection = @import("../connection.zig");
const isBounded = @import("../bounded.zig").isBounded;
const row_value = @import("row_value.zig");
const isBlob = row_value.isBlob;

pub const Cell = union(enum) {
    null,
    integer: i64,
    real: []const u8,
    text: []const u8,
    blob: []const u8,
};

pub fn width(comptime T: type) comptime_int {
    return if (T == row_value.SessionHead) 6 else 1;
}

pub fn decode(comptime T: type, cells: *const [width(T)]Cell, out: *T) error{CorruptStore}!void {
    if (T == row_value.SessionHead) {
        var digits: [max_integer_bytes]u8 = undefined;
        const ref = text(cells[0], &digits);
        if (ref.len != @sizeOf(@FieldType(row_value.SessionHead, "ref"))) return error.CorruptStore;
        out.* = .{
            .ref = ref[0..@sizeOf(@FieldType(row_value.SessionHead, "ref"))].*,
            .workspace_key = try positive(cells[1]),
            .next_position = try positive(cells[2]),
        };
        return;
    }
    return value(T, cells[0], out);
}

const max_integer_bytes = std.fmt.count("{d}", .{std.math.minInt(i64)});

fn text(cell: Cell, digits: *[max_integer_bytes]u8) []const u8 {
    return switch (cell) {
        .null => "",
        .integer => |integer| std.fmt.bufPrint(digits, "{d}", .{integer}) catch unreachable,
        .real, .text, .blob => |found| found,
    };
}

fn count(cell: Cell) error{CorruptStore}!u64 {
    const integer = switch (cell) {
        .integer => |integer| integer,
        else => return error.CorruptStore,
    };
    return std.math.cast(u64, integer) orelse error.CorruptStore;
}

fn positive(cell: Cell) error{CorruptStore}!row_value.Positive {
    const integer = try count(cell);
    if (integer == 0) return error.CorruptStore;
    return .of(integer);
}

fn blobOf(cell: Cell) error{CorruptStore}![]const u8 {
    return switch (cell) {
        .blob => |blob| blob,
        else => error.CorruptStore,
    };
}

fn value(comptime T: type, cell: Cell, out: *T) error{CorruptStore}!void {
    if (T == row_value.SessionHead) @compileError("rsql: a SessionHead is a Row field of its own, never optional or behind a pointer");
    var digits: [max_integer_bytes]u8 = undefined;
    if (T == row_value.Positive) {
        out.* = try positive(cell);
        return;
    }
    if (comptime isBounded(T)) return out.set(text(cell, &digits)) catch error.CorruptStore;
    if (T == connection.Name) {
        out.* = connection.Name.parse(text(cell, &digits)) orelse return error.CorruptStore;
        return;
    }
    if (T == row_value.Spill) {
        if (cell == .null) {
            out.bytes = null;
            return;
        }
        const blob = try blobOf(cell);
        const into = out.room.take(blob.len) orelse {
            out.bytes = null;
            return;
        };
        @memcpy(into, blob);
        out.bytes = into;
        return;
    }
    if (comptime isBlob(T)) {
        const blob = try blobOf(cell);
        if (blob.len > T.blob_capacity) return error.CorruptStore;
        @memcpy(out.bytes[0..blob.len], blob);
        out.len = @intCast(blob.len);
        return;
    }
    switch (@typeInfo(T)) {
        .pointer => |pointer| {
            comptime std.debug.assert(pointer.size == .one);
            try value(pointer.child, cell, out.*);
        },
        .optional => |optional| {
            if (cell == .null) {
                out.* = null;
            } else if (comptime isBounded(optional.child) or isBlob(optional.child)) {
                out.* = optional.child{ .len = 0 };
                try value(optional.child, cell, &out.*.?);
            } else {
                var present: optional.child = undefined;
                try value(optional.child, cell, &present);
                out.* = present;
            }
        },
        .bool => out.* = switch (try count(cell)) {
            0 => false,
            1 => true,
            else => return error.CorruptStore,
        },
        .int => |info| out.* = if (info.signedness == .signed) signed: {
            const integer = switch (cell) {
                .integer => |integer| integer,
                else => return error.CorruptStore,
            };
            break :signed std.math.cast(T, integer) orelse return error.CorruptStore;
        } else std.math.cast(T, try count(cell)) orelse return error.CorruptStore,
        .@"enum" => out.* = std.meta.stringToEnum(T, text(cell, &digits)) orelse return error.CorruptStore,
        .array => |array| {
            comptime std.debug.assert(array.child == u8);
            const blob = try blobOf(cell);
            if (blob.len != array.len) return error.CorruptStore;
            @memcpy(out, blob);
        },
        else => @compileError("rsql: " ++ @typeName(T) ++ " is not a typed statement value"),
    }
}

const Tag = enum { open, closed_for_good };

fn decoded(comptime T: type, cell: Cell) error{CorruptStore}!T {
    var out: T = undefined;
    try decode(T, &.{cell}, &out);
    return out;
}

test "each field type accepts only the cells its column may hold" {
    const Bounded = @import("../bounded.zig").Bounded;
    const real: Cell = .{ .real = "1.5" };
    const cells = [_]Cell{ .null, .{ .integer = -1 }, .{ .integer = 0 }, .{ .integer = 1 }, .{ .integer = 2 }, .{ .integer = std.math.maxInt(i64) }, .{ .integer = std.math.minInt(i64) }, real, .{ .text = "open" }, .{ .text = "\xff" }, .{ .blob = "abc" }, .{ .blob = "" } };
    for (cells) |cell| {
        const integer: ?i64 = if (cell == .integer) cell.integer else null;
        const blob: ?[]const u8 = if (cell == .blob) cell.blob else null;

        if (decoded(row_value.Positive, cell)) |found| {
            try std.testing.expectEqual(@as(u64, @intCast(integer.?)), found.get());
        } else |_| try std.testing.expect(integer == null or integer.? <= 0);

        if (decoded(bool, cell)) |found| {
            try std.testing.expectEqual(integer.? == 1, found);
        } else |_| try std.testing.expect(integer == null or (integer.? != 0 and integer.? != 1));

        if (decoded(u8, cell)) |found| {
            try std.testing.expectEqual(integer.?, found);
        } else |_| try std.testing.expect(integer == null or integer.? < 0 or integer.? > 255);

        if (decoded(i8, cell)) |found| {
            try std.testing.expectEqual(integer.?, found);
        } else |_| try std.testing.expect(integer == null or integer.? < -128 or integer.? > 127);

        if (decoded(i64, cell)) |found| {
            try std.testing.expectEqual(integer.?, found);
        } else |_| try std.testing.expect(integer == null);

        if (decoded(u64, cell)) |found| {
            try std.testing.expectEqual(integer.?, @as(i64, @intCast(found)));
        } else |_| try std.testing.expect(integer == null or integer.? < 0);

        if (decoded([3]u8, cell)) |found| {
            try std.testing.expectEqualStrings(blob.?, &found);
        } else |_| try std.testing.expect(blob == null or blob.?.len != 3);

        if (decoded(row_value.Blob(3), cell)) |found| {
            try std.testing.expectEqualStrings(blob.?, found.slice());
        } else |_| try std.testing.expect(blob == null);

        if (decoded(row_value.Blob(2), cell)) |found| {
            try std.testing.expectEqualStrings(blob.?, found.slice());
        } else |_| try std.testing.expect(blob == null or blob.?.len > 2);

        if (decoded(Tag, cell)) |found| {
            try std.testing.expectEqual(Tag.open, found);
        } else |_| try std.testing.expect(cell != .text or !std.mem.eql(u8, cell.text, "open"));

        const label = decoded(Bounded(20), cell) catch {
            try std.testing.expect(cell == .text and std.mem.eql(u8, cell.text, "\xff"));
            continue;
        };
        const expected_label: []const u8 = switch (cell) {
            .null => "",
            .integer => |value_found| try std.fmt.allocPrint(std.testing.allocator, "{d}", .{value_found}),
            .real, .text, .blob => |found| found,
        };
        defer if (cell == .integer) std.testing.allocator.free(expected_label);
        try std.testing.expectEqualStrings(expected_label, label.slice());
    }
}

test "a text field coerces the cell the way SQLite reads it as text, and refuses what does not fit" {
    const Bounded = @import("../bounded.zig").Bounded;
    const cases = [_]struct { cell: Cell, text: ?[]const u8 }{
        .{ .cell = .null, .text = "" },
        .{ .cell = .{ .integer = 42 }, .text = "42" },
        .{ .cell = .{ .integer = -7 }, .text = "-7" },
        .{ .cell = .{ .real = "2.5" }, .text = "2.5" },
        .{ .cell = .{ .text = "abcd" }, .text = "abcd" },
        .{ .cell = .{ .text = "abcde" }, .text = null },
        .{ .cell = .{ .text = "caf\xc3" }, .text = null },
        .{ .cell = .{ .blob = "ab" }, .text = "ab" },
        .{ .cell = .{ .integer = 12345 }, .text = null },
    };
    for (cases) |case| {
        if (case.text) |expected| {
            const found = try decoded(Bounded(4), case.cell);
            try std.testing.expectEqualStrings(expected, found.slice());
        } else try std.testing.expectError(error.CorruptStore, decoded(Bounded(4), case.cell));
    }
    const minimum = try decoded(Bounded(20), .{ .integer = std.math.minInt(i64) });
    try std.testing.expectEqualStrings("-9223372036854775808", minimum.slice());
    try std.testing.expectEqualStrings("anthropic", (try decoded(connection.Name, .{ .text = "anthropic" })).slice());
    try std.testing.expectError(error.CorruptStore, decoded(connection.Name, .{ .text = "" }));
    try std.testing.expectError(error.CorruptStore, decoded(connection.Name, .null));
    try std.testing.expectEqual(Tag.closed_for_good, try decoded(Tag, .{ .text = "closed_for_good" }));
    try std.testing.expectError(error.CorruptStore, decoded(Tag, .{ .integer = 0 }));
}

test "an optional field is null only for a null cell, and a pointer field decodes into its target" {
    const Bounded = @import("../bounded.zig").Bounded;
    try std.testing.expectEqual(@as(?u64, null), try decoded(?u64, .null));
    try std.testing.expectEqual(@as(?u64, 3), try decoded(?u64, .{ .integer = 3 }));
    try std.testing.expectError(error.CorruptStore, decoded(?u64, .{ .text = "3" }));
    try std.testing.expect((try decoded(?Bounded(4), .null)) == null);
    try std.testing.expectEqualStrings("", (try decoded(?Bounded(4), .{ .text = "" })).?.slice());
    try std.testing.expectEqualStrings("ab", (try decoded(?row_value.Blob(4), .{ .blob = "ab" })).?.slice());
    try std.testing.expect((try decoded(?row_value.Blob(4), .null)) == null);
    try std.testing.expectError(error.CorruptStore, decoded(?row_value.Blob(4), .{ .text = "ab" }));
    try std.testing.expectEqual(@as(?bool, true), try decoded(?bool, .{ .integer = 1 }));
    var target: Bounded(8) = .{};
    var pointer: *Bounded(8) = &target;
    try decode(*Bounded(8), &.{.{ .text = "into" }}, &pointer);
    try std.testing.expectEqualStrings("into", target.slice());
    try std.testing.expectError(error.CorruptStore, decode(*Bounded(8), &.{.{ .text = "too long!" }}, &pointer));
}

test "a Spill field copies a blob into its room while it fits, and reads null or too-large bytes as absent" {
    var storage: [4]u8 = undefined;
    var room: row_value.Spill.Room = .{ .free = &storage };
    var out: row_value.Spill = .{ .room = &room };
    try decode(row_value.Spill, &.{.{ .blob = "abc" }}, &out);
    try std.testing.expectEqualStrings("abc", out.bytes.?);
    try decode(row_value.Spill, &.{.{ .blob = "de" }}, &out);
    try std.testing.expectEqual(null, out.bytes);
    try decode(row_value.Spill, &.{.{ .blob = "f" }}, &out);
    try std.testing.expectEqualStrings("f", out.bytes.?);
    try std.testing.expectEqual(storage[3..].ptr, out.bytes.?.ptr);
    try decode(row_value.Spill, &.{.null}, &out);
    try std.testing.expectEqual(null, out.bytes);
    try std.testing.expectError(error.CorruptStore, decode(row_value.Spill, &.{.{ .text = "g" }}, &out));
}

test "a Session head takes six cells: a full-length ref, two positive numbers, and the state, provider and importing the shell reads" {
    const ref: [@sizeOf(@FieldType(row_value.SessionHead, "ref"))]u8 = @splat('a');
    const short = ref[1..];
    const Case = struct { cells: [6]Cell, accepted: bool };
    const cases = [_]Case{
        .{ .cells = .{ .{ .text = &ref }, .{ .integer = 1 }, .{ .integer = 2 }, .null, .null, .null }, .accepted = true },
        .{ .cells = .{ .{ .blob = &ref }, .{ .integer = 1 }, .{ .integer = 2 }, .null, .null, .null }, .accepted = true },
        .{ .cells = .{ .{ .text = short }, .{ .integer = 1 }, .{ .integer = 2 }, .null, .null, .null }, .accepted = false },
        .{ .cells = .{ .null, .{ .integer = 1 }, .{ .integer = 2 }, .null, .null, .null }, .accepted = false },
        .{ .cells = .{ .{ .text = &ref }, .{ .integer = 0 }, .{ .integer = 2 }, .null, .null, .null }, .accepted = false },
        .{ .cells = .{ .{ .text = &ref }, .{ .integer = 1 }, .{ .integer = -2 }, .null, .null, .null }, .accepted = false },
        .{ .cells = .{ .{ .text = &ref }, .null, .{ .integer = 2 }, .null, .null, .null }, .accepted = false },
        .{ .cells = .{ .{ .text = &ref }, .{ .integer = 1 }, .{ .text = "2" }, .null, .null, .null }, .accepted = false },
    };
    for (cases) |case| {
        var head: row_value.SessionHead = undefined;
        if (case.accepted) {
            try decode(row_value.SessionHead, &case.cells, &head);
            try std.testing.expectEqualSlices(u8, &ref, &head.ref);
            try std.testing.expectEqual(@as(u64, 1), head.workspace_key.get());
            try std.testing.expectEqual(@as(u64, 2), head.next_position.get());
        } else try std.testing.expectError(error.CorruptStore, decode(row_value.SessionHead, &case.cells, &head));
    }
    try std.testing.expectEqual(6, width(row_value.SessionHead));
    try std.testing.expectEqual(1, width(?u64));
}
