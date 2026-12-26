const std = @import("std");

pub const version = 1;
const list_growth_bytes = 256;

pub fn Scratch(comptime max_bytes: usize) type {
    return [2 * max_bytes + list_growth_bytes]u8;
}

pub fn encode(stored: anytype, out: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(out);
    var json: std.json.Stringify = .{ .writer = &writer };
    write(stored, &json) catch unreachable;
    return writer.buffered();
}

fn write(stored: anytype, json: *std.json.Stringify) !void {
    const fields = @typeInfo(@TypeOf(stored)).@"struct";
    try json.beginObject();
    inline for (fields.field_names, fields.field_types, fields.field_attrs) |name, Field, attrs| {
        const value = @field(stored, name);
        const absent = if (attrs.defaultValue(Field)) |default| if (@typeInfo(Field) == .optional) value == null else value == default else false;
        if (!absent) {
            try json.objectField(name);
            try json.write(value);
        }
    }
    try json.endObject();
}

pub fn decode(comptime Stored: type, text: []const u8, scratch: []u8) ?Stored {
    var fixed: std.heap.FixedBufferAllocator = .init(scratch);
    var scanner: std.json.Scanner = .initCompleteInput(fixed.allocator(), text);
    const stored = object(Stored, fixed.allocator(), &scanner) catch return null;
    return if (stored.v == version) stored else null;
}

fn object(comptime Stored: type, allocator: std.mem.Allocator, scanner: *std.json.Scanner) !Stored {
    const Field = std.meta.FieldEnum(Stored);
    var stored: Stored = undefined;
    var seen: std.enums.EnumSet(Field) = .empty;
    if (try scanner.next() != .object_begin) return error.Invalid;
    while (true) {
        const name = switch (try scanner.nextAlloc(allocator, .alloc_if_needed)) {
            .object_end => break,
            inline .string, .allocated_string => |bytes| bytes,
            else => return error.Invalid,
        };
        switch (std.meta.stringToEnum(Field, name) orelse return error.Invalid) {
            inline else => |field| {
                if (seen.contains(field)) return error.Invalid;
                seen.insert(field);
                @field(stored, @tagName(field)) = try exact(@FieldType(Stored, @tagName(field)), try scanner.nextAlloc(allocator, .alloc_if_needed));
            },
        }
    }
    if (try scanner.next() != .end_of_document) return error.Invalid;
    const fields = @typeInfo(Stored).@"struct";
    inline for (fields.field_names, fields.field_types, fields.field_attrs) |name, Value, attrs| {
        if (!seen.contains(@field(Field, name))) @field(stored, name) = attrs.defaultValue(Value) orelse return error.Invalid;
    }
    return stored;
}

fn exact(comptime Value: type, token: std.json.Token) !Value {
    const T = switch (@typeInfo(Value)) {
        .optional => |optional| optional.child,
        else => Value,
    };
    return switch (token) {
        .true, .false => if (T == bool) token == .true else error.Invalid,
        inline .number, .allocated_number => |digits| if (@typeInfo(T) == .int) try std.fmt.parseInt(T, digits, 10) else error.Invalid,
        inline .string, .allocated_string => |bytes| switch (@typeInfo(T)) {
            .@"enum" => std.meta.stringToEnum(T, bytes) orelse error.Invalid,
            .pointer => bytes,
            else => error.Invalid,
        },
        .null => if (@typeInfo(Value) == .optional) null else error.Invalid,
        else => error.Invalid,
    };
}

test "a stored value reads back only as the fields and types it was written with" {
    const Stored = struct { v: u64, name: ?[]const u8 = null, count: ?u8 = null, kind: ?enum { one, two } = null, open: ?bool = null, cut: bool = false };
    const whole: Stored = .{ .v = version, .name = "a\"b\n", .count = 255, .kind = .two, .open = false, .cut = true };
    var written: [128]u8 = undefined;
    var scratch: Scratch(written.len) = undefined;
    try std.testing.expectEqualDeep(whole, decode(Stored, encode(whole, &written), &scratch).?);
    try std.testing.expectEqualDeep(Stored{ .v = version }, decode(Stored, "{\"v\": 1, \"name\": null}", &scratch).?);
    for ([_][]const u8{
        "",                          "1",                           "{}",                     "{\"v\":2}",
        "{\"v\":\"1\"}",             "{\"v\":1.0}",                 "{\"v\":1}{}",            "{\"v\":1,\"v\":1}",
        "{\"v\":1,\"extra\":1}",     "{\"v\":1,\"name\":[97]}",     "{\"v\":null}",           "{\"v\":1,\"name\":7}",
        "{\"v\":1,\"count\":\"7\"}", "{\"v\":1,\"count\":256}",     "{\"v\":1,\"kind\":1}",   "{\"v\":1,\"kind\":\"three\"}",
        "{\"v\":1,\"open\":1}",      "{\"v\":1,\"open\":\"true\"}", "{\"v\":1,\"cut\":null}",
    }) |text| try std.testing.expectEqual(null, decode(Stored, text, &scratch));
}
