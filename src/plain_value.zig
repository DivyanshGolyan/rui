//! Plain values: the Events and Effects a client core takes and returns, which another client, in
//! another runtime, must be able to send and receive. A plain type is a bool, number, enum, void,
//! fixed array, struct or tagged union of plain types, or an optional of one. It holds no pointer,
//! slice, function, error or untagged union, so it means the same thing once copied, and it
//! round-trips through JSON (`expectRoundTrip`). Pure: no I/O.

const std = @import("std");

/// Whether `T` is plain.
pub fn isPlain(comptime T: type) bool {
    return firstNotPlain(T) == null;
}

/// A compile error naming the first part of `T` that is not plain.
pub fn assertPlain(comptime T: type) void {
    if (comptime firstNotPlain(T)) |part| @compileError(@typeName(T) ++ " is not plain: it holds " ++ part);
}

fn firstNotPlain(comptime T: type) ?[]const u8 {
    return switch (@typeInfo(T)) {
        .bool, .int, .float, .void => null,
        .@"enum" => |info| if (info.mode == .exhaustive) null else "a non-exhaustive enum " ++ @typeName(T),
        .array => |info| firstNotPlain(info.child),
        .optional => |info| firstNotPlain(info.child),
        .@"struct" => |info| {
            inline for (info.field_types) |field| if (firstNotPlain(field)) |part| return part;
            return null;
        },
        .@"union" => |info| {
            if (info.tag_type == null) return "an untagged union " ++ @typeName(T);
            inline for (info.field_types) |field| if (firstNotPlain(field)) |part| return part;
            return null;
        },
        else => @typeName(T),
    };
}

/// Every tag of a plain union, or one value of any other plain type, survives a JSON round trip.
pub fn expectRoundTrip(comptime T: type) !void {
    comptime assertPlain(T);
    switch (@typeInfo(T)) {
        .@"union" => |info| inline for (0..info.field_names.len) |tag| try expectSame(T, sample(T, tag)),
        else => try expectSame(T, sample(T, 1)),
    }
}

fn expectSame(comptime T: type, value: T) !void {
    const allocator = std.testing.allocator;
    const text = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(text);
    const parsed = try std.json.parseFromSlice(T, allocator, text, .{});
    defer parsed.deinit();
    if (!std.meta.eql(value, parsed.value)) {
        std.debug.print("{s} changed in a JSON round trip: {s}\n", .{ @typeName(T), text });
        return error.TestExpectedEqual;
    }
}

/// A value with every byte set: `seed` picks the union tag and enum value at the top level, and
/// nested unions take their first tag.
fn sample(comptime T: type, comptime seed: usize) T {
    return switch (@typeInfo(T)) {
        .bool => seed % 2 == 1,
        .int => |info| if (info.bits == 0) 0 else @intCast(@min(seed + 'a', std.math.maxInt(T))),
        .float => @floatFromInt(seed),
        .void => {},
        .@"enum" => |info| @enumFromInt(info.field_values[seed % info.field_values.len]),
        .array => |info| @splat(sample(info.child, seed)),
        .optional => |info| sample(info.child, seed),
        .@"struct" => |info| value: {
            var value: T = undefined;
            inline for (info.field_names, info.field_types) |name, Field| @field(value, name) = sample(Field, seed);
            break :value value;
        },
        .@"union" => |info| @unionInit(T, info.field_names[seed % info.field_names.len], sample(info.field_types[seed % info.field_types.len], 0)),
        else => comptime unreachable,
    };
}

test "plain types are values that mean the same once copied" {
    const Mode = enum { idle, busy };
    const Ok = union(enum) { none, mode: Mode, sizes: [2]u16, id: ?[16]u8, nested: struct { wide: bool, at: i32 } };
    try std.testing.expect(isPlain(Ok));
    try std.testing.expect(!isPlain(struct { text: []const u8 }));
    try std.testing.expect(!isPlain(struct { next: *u8 }));
    try std.testing.expect(!isPlain(union { a: u8, b: u16 }));
    try std.testing.expect(!isPlain(struct { failed: anyerror }));
    try std.testing.expect(!isPlain(struct { run: *const fn () void }));
    try std.testing.expect(!isPlain(enum(u8) { a, _ }));
    try expectRoundTrip(Ok);
    try expectRoundTrip(struct { count: u64, ratio: f64, mode: ?Mode });
}
