const std = @import("std");

/// std.mem: `Allocator.create` writes 0xAA over every byte in ReleaseSafe.
pub fn createUnfilled(allocator: std.mem.Allocator, comptime T: type) error{OutOfMemory}!*T {
    const bytes = allocator.rawAlloc(@sizeOf(T), .of(T), @returnAddress()) orelse return error.OutOfMemory;
    return @ptrCast(@alignCast(bytes));
}
