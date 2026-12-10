const std = @import("std");

pub fn Reserved(comptime T: type) type {
    return struct {
        const Self = @This();

        items: []T = &.{},
        committed: std.atomic.Value(usize) = .init(0),
        mapped: bool = false,

        pub const empty: Self = .{};

        pub fn reserve(capacity_items: usize) !Self {
            if (capacity_items == 0) return .empty;
            const bytes = try std.posix.mmap(
                null,
                try std.math.mul(usize, @sizeOf(T), capacity_items),
                .{},
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                -1,
                0,
            );
            return .{ .items = @as([*]T, @ptrCast(@alignCast(bytes.ptr)))[0..capacity_items], .mapped = true };
        }

        pub fn fixed(items: []T) Self {
            return .{ .items = items, .committed = .init(items.len) };
        }

        pub fn grow(self: *Self, count: usize) !void {
            std.debug.assert(count <= self.items.len);
            const committed = self.committed.load(.monotonic);
            if (count <= committed) return;
            std.debug.assert(self.mapped);
            const base = @intFromPtr(self.items.ptr);
            const from = std.mem.alignBackward(usize, base + committed * @sizeOf(T), std.heap.pageSize());
            const to = @min(
                std.mem.alignForward(usize, base + count * @sizeOf(T), std.heap.pageSize()),
                std.mem.alignForward(usize, base + self.items.len * @sizeOf(T), std.heap.pageSize()),
            );
            if (std.c.mprotect(@ptrFromInt(from), to - from, .{ .READ = true, .WRITE = true }) != 0) return error.OutOfMemory;
            self.committed.store(count, .release);
        }

        pub fn usable(self: *const Self) []T {
            return self.items[0..self.committed.load(.acquire)];
        }

        pub fn capacity(self: *const Self) usize {
            return self.items.len;
        }

        pub fn release(self: *Self) void {
            if (self.mapped) std.posix.munmap(@alignCast(std.mem.sliceAsBytes(self.items)));
            self.* = .empty;
        }
    };
}

test "a region over every kind of storage grows to the running maximum, in place, zeroed, and keeps what was written" {
    const Item = struct { bytes: [3000]u8 };
    var caller_items: [4]Item = @splat(.{ .bytes = @splat(9) });
    const Case = struct { capacity: usize, fixed: bool, grows: []const usize };
    const cases = [_]Case{
        .{ .capacity = 0, .fixed = false, .grows = &.{ 0, 0 } },
        .{ .capacity = 1000, .fixed = false, .grows = &.{ 0, 1, 3, 2, 999, 1000, 5 } },
        .{ .capacity = 1, .fixed = false, .grows = &.{ 1, 1 } },
        .{ .capacity = caller_items.len, .fixed = true, .grows = &.{ 0, 2, caller_items.len } },
    };
    for (cases) |case| {
        var region: Reserved(Item) = if (case.fixed) .fixed(&caller_items) else try .reserve(case.capacity);
        try std.testing.expectEqual(case.capacity, region.capacity());
        var most: usize = if (case.fixed) case.capacity else 0;
        try std.testing.expectEqual(most, region.usable().len);
        const base = region.items.ptr;
        for (case.grows) |count| {
            const before = most;
            try region.grow(count);
            most = @max(most, count);
            try std.testing.expectEqual(most, region.usable().len);
            try std.testing.expectEqual(base, region.usable().ptr);
            if (!case.fixed) for (region.usable()[before..most]) |item| try std.testing.expect(std.mem.allEqual(u8, &item.bytes, 0));
            for (region.usable()[0..before]) |item| try std.testing.expectEqual(@as(u8, if (case.fixed) 9 else 7), item.bytes[2999]);
            for (region.usable()) |*item| item.bytes[2999] = if (case.fixed) 9 else 7;
        }
        region.release();
        try std.testing.expectEqual(@as(usize, 0), region.capacity());
    }
    for (caller_items) |item| try std.testing.expectEqual(@as(u8, 9), item.bytes[0]);
}

test "a reader on another thread that sees a usable length can write every item below it" {
    const Item = struct { bytes: [4096]u8 };
    const capacity_items = 64;
    var region = try Reserved(Item).reserve(capacity_items);
    defer region.release();
    const Reader = struct {
        fn run(shared: *const Reserved(Item)) void {
            while (true) {
                const seen = shared.usable();
                if (seen.len != 0) seen[seen.len - 1].bytes[4095] = 1;
                if (seen.len == capacity_items) return;
            }
        }
    };
    const reader = try std.Thread.spawn(.{}, Reader.run, .{&region});
    for (1..capacity_items + 1) |count| try region.grow(count);
    reader.join();
    try std.testing.expectEqual(@as(u8, 1), region.usable()[capacity_items - 1].bytes[4095]);
}
