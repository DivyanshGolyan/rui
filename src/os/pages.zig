const std = @import("std");

/// Returns `count` items in fresh anonymous pages: every byte is zero and no
/// page is resident until first written. Allocator.alloc promises neither,
/// because ReleaseSafe fills new memory with 0xAA and an init loop writes
/// every page, so callers whose empty state is all zero bytes use this.
pub fn mapZeroed(comptime T: type, count: usize) ![]T {
    if (count == 0) return &.{};
    const bytes = try std.posix.mmap(
        null,
        try std.math.mul(usize, @sizeOf(T), count),
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    return @as([*]T, @ptrCast(@alignCast(bytes.ptr)))[0..count];
}

pub fn unmapZeroed(items: anytype) void {
    if (items.len == 0) return;
    std.posix.munmap(@alignCast(std.mem.sliceAsBytes(items)));
}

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
            unmapZeroed(self.items);
            self.* = .{ .items = &.{} };
        }
    };
}

pub fn Mapped(comptime T: type) type {
    return struct {
        value: *T,

        pub fn map() !@This() {
            return .{ .value = &(try mapZeroed(T, 1))[0] };
        }

        pub fn unmap(self: @This()) void {
            unmapZeroed(@as(*[1]T, self.value));
        }
    };
}

pub fn mapWritable(io: std.Io, file: std.Io.File, length: usize) ![]align(std.heap.page_size_min) u8 {
    if (length == 0) return &.{};
    if (try file.length(io) < length) return error.FileShorter;
    return std.posix.mmap(null, length, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, file.handle, 0);
}

pub fn mapReadOnly(io: std.Io, file: std.Io.File, length: u64) ![]align(std.heap.page_size_min) const u8 {
    if (length == 0) return &.{};
    if (try file.length(io) < length) return error.FileShorter;
    return mapReadOnlyAhead(file, length);
}

pub fn mapReadOnlyAhead(file: std.Io.File, length: u64) ![]align(std.heap.page_size_min) const u8 {
    if (length == 0) return &.{};
    const count = std.math.cast(usize, length) orelse return error.FileTooBig;
    return std.posix.mmap(null, count, .{ .READ = true }, .{ .TYPE = .SHARED }, file.handle, 0);
}

pub fn unmapReadOnly(bytes: []align(std.heap.page_size_min) const u8) void {
    if (bytes.len != 0) std.posix.munmap(bytes);
}

test "a mapped value starts zero and its pages return at unmap" {
    const Scratch = struct { window: [64 * 1024]u8, count: usize };
    const mapped = try Mapped(Scratch).map();
    try std.testing.expectEqual(@as(usize, 0), mapped.value.count);
    try std.testing.expect(std.mem.allEqual(u8, &mapped.value.window, 0));
    mapped.value.window[mapped.value.window.len - 1] = 1;
    mapped.unmap();
    try std.testing.expectEqual(@as(usize, 0), (try mapZeroed(Scratch, 0)).len);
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

test "a file maps read-only as its bytes, and an empty length maps nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "body", .{ .read = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, "0123456789");
    const bytes = try mapReadOnly(std.testing.io, file, 4);
    defer unmapReadOnly(bytes);
    try std.testing.expectEqualStrings("0123", bytes);
    const empty = try mapReadOnly(std.testing.io, file, 0);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    unmapReadOnly(empty);
    try std.testing.expectError(error.FileShorter, mapReadOnly(std.testing.io, file, 11));
}

test "a write after the map is visible through it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "growing", .{ .read = true });
    defer file.close(std.testing.io);
    const page = std.heap.pageSize();
    const mapped = try mapReadOnlyAhead(file, 3 * page);
    defer unmapReadOnly(mapped);
    const Piece = struct {
        var bytes: [std.heap.page_size_max + 8]u8 = undefined;
    };
    var written: usize = 0;
    for ([_]usize{ 5, page - 5, page + 7, 1 }) |count| {
        const piece = Piece.bytes[0..count];
        for (piece, written..) |*byte, index| byte.* = @truncate(index * 7 + 1);
        try file.writeStreamingAll(std.testing.io, piece);
        try std.testing.expectEqualSlices(u8, piece, mapped[written..][0..count]);
        written += count;
    }
}
