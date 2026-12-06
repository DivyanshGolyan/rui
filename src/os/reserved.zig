const std = @import("std");

/// Address space for up to `capacity` items, of which only the first `committed`
/// are usable. Reserving costs no memory and no commit charge, so the reservation can be
/// sized for a large maximum; `grow` makes more items usable without moving any, so
/// pointers into the region stay valid. Grown items start as zero bytes.
pub fn Reserved(comptime T: type) type {
    return struct {
        const Self = @This();

        items: []T,
        committed: usize = 0,

        pub fn reserve(capacity: usize) !Self {
            if (capacity == 0) return .{ .items = &.{} };
            const bytes = try std.posix.mmap(
                null,
                try std.math.mul(usize, @sizeOf(T), capacity),
                .{},
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                -1,
                0,
            );
            return .{ .items = @as([*]T, @ptrCast(@alignCast(bytes.ptr)))[0..capacity] };
        }

        /// Makes the first `count` items usable; never shrinks.
        pub fn grow(self: *Self, count: usize) !void {
            std.debug.assert(count <= self.items.len);
            if (count <= self.committed) return;
            const base = @intFromPtr(self.items.ptr);
            const from = std.mem.alignBackward(usize, base + self.committed * @sizeOf(T), std.heap.pageSize());
            const to = @min(
                std.mem.alignForward(usize, base + count * @sizeOf(T), std.heap.pageSize()),
                std.mem.alignForward(usize, base + self.items.len * @sizeOf(T), std.heap.pageSize()),
            );
            if (std.c.mprotect(@ptrFromInt(from), to - from, .{ .READ = true, .WRITE = true }) != 0) return error.OutOfMemory;
            self.committed = count;
        }

        pub fn usable(self: *const Self) []T {
            return self.items[0..self.committed];
        }

        pub fn release(self: *Self) void {
            if (self.items.len != 0) std.posix.munmap(@alignCast(std.mem.sliceAsBytes(self.items)));
            self.* = .{ .items = &.{} };
        }
    };
}

test "a reservation grows in place, zeroed, and only its usable items are writable" {
    const Item = struct { bytes: [3000]u8 };
    var region = try Reserved(Item).reserve(1000);
    defer region.release();
    try std.testing.expectEqual(@as(usize, 0), region.usable().len);
    try region.grow(3);
    const first = &region.usable()[0];
    try std.testing.expect(std.mem.allEqual(u8, &region.usable()[2].bytes, 0));
    region.usable()[2].bytes[2999] = 7;
    try region.grow(1000);
    try std.testing.expectEqual(first, &region.usable()[0]);
    try std.testing.expectEqual(@as(u8, 7), region.usable()[2].bytes[2999]);
    try std.testing.expect(std.mem.allEqual(u8, &region.usable()[999].bytes, 0));
    try region.grow(5);
    try std.testing.expectEqual(@as(usize, 1000), region.usable().len);
    var empty = try Reserved(Item).reserve(0);
    try empty.grow(0);
    empty.release();
}
