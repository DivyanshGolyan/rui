const std = @import("std");

/// std.mem: `Allocator.create` writes 0xAA over every byte in ReleaseSafe.
pub fn createUnfilled(allocator: std.mem.Allocator, comptime T: type) error{OutOfMemory}!*T {
    const bytes = allocator.rawAlloc(@sizeOf(T), .of(T), @returnAddress()) orelse return error.OutOfMemory;
    return @ptrCast(@alignCast(bytes));
}

/// std.mem: `Allocator.alloc` and `Allocator.free` fill the same way.
pub fn allocUnfilled(allocator: std.mem.Allocator, comptime T: type, count: usize) error{OutOfMemory}![]T {
    const size = std.math.mul(usize, @sizeOf(T), count) catch return error.OutOfMemory;
    const bytes = allocator.rawAlloc(size, .of(T), @returnAddress()) orelse return error.OutOfMemory;
    const items: [*]T = @ptrCast(@alignCast(bytes));
    return items[0..count];
}

pub fn freeUnfilled(allocator: std.mem.Allocator, comptime T: type, items: []T) void {
    allocator.rawFree(std.mem.sliceAsBytes(items), .of(T), @returnAddress());
}

pub fn initUnfilled(target: anytype, given: anytype, comptime unfilled: []const []const u8) void {
    const T = @typeInfo(@TypeOf(target)).pointer.child;
    const info = @typeInfo(T).@"struct";
    inline for (unfilled) |name| if (!@hasField(T, name)) @compileError(@typeName(T) ++ " has no field " ++ name);
    inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
        if (comptime @hasField(@TypeOf(given), name)) {
            @field(target, name) = @field(given, name);
        } else if (comptime !contains(unfilled, name)) {
            const default: *const Field = @ptrCast(@alignCast(attrs.default_value_ptr orelse @compileError(@typeName(T) ++ "." ++ name ++ " needs a value")));
            @field(target, name) = default.*;
        }
    }
}

fn contains(comptime names: []const []const u8, comptime wanted: []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, name, wanted)) return true;
    return false;
}

test "an unfilled value takes its given fields and defaults and leaves the rest alone" {
    const Item = struct { given: u8, defaulted: u8 = 7, large: [64]u8 = undefined };
    const items = try allocUnfilled(std.testing.allocator, Item, 2);
    defer freeUnfilled(std.testing.allocator, Item, items);
    for (items) |*item| {
        item.large = @splat(0x5a);
        initUnfilled(item, .{ .given = 3 }, &.{"large"});
        try std.testing.expectEqual(Item{ .given = 3, .defaulted = 7, .large = @splat(0x5a) }, item.*);
    }
}
