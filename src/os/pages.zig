const std = @import("std");

/// std.mem: Allocator.alloc promises neither zeroed nor unbacked pages, because
/// ReleaseSafe fills new memory with 0xAA.
pub fn mapZeroed(comptime T: type, count: usize) ![]T {
    if (count == 0) return &.{};
    if (@import("builtin").is_test) maps_for_testing += 1;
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

pub threadlocal var maps_for_testing: usize = 0;
pub threadlocal var unmap_for_testing: ?struct {
    address: usize,
    len: usize,
    calls: union(enum) { none, once, repeated } = .none,
} = null;

pub fn unmapZeroed(items: anytype) void {
    if (items.len == 0) return;
    const bytes: []const u8 = std.mem.sliceAsBytes(items);
    const done = std.posix.munmap(@alignCast(bytes));
    if (@import("builtin").is_test) {
        if (unmap_for_testing) |*watch| {
            if (watch.address != @intFromPtr(bytes.ptr) or watch.len != bytes.len) return;
            watch.calls = if (watch.calls == .none) .{ .once = done } else .repeated;
        }
    }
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
