const std = @import("std");

pub const Key = [32]u8;

pub const Cache = struct {
    io: std.Io,
    file: std.Io.File,
    budget: u64,
    cursor: u64 = 0,
    entries: [256]Entry = undefined,
    count: usize = 0,

    const Entry = struct {
        key: Key,
        offset: u64,
        len: usize,
        checksum: u64,
    };

    pub fn init(io: std.Io, file: std.Io.File, budget_bytes: u64) Cache {
        return .{ .io = io, .file = file, .budget = budget_bytes };
    }

    pub fn close(self: *Cache) void {
        self.file.close(self.io);
    }

    fn find(self: *const Cache, key: Key) ?usize {
        for (self.entries[0..self.count], 0..) |entry, i| {
            if (std.mem.eql(u8, &entry.key, &key)) return i;
        }
        return null;
    }

    fn remove(self: *Cache, i: usize) void {
        std.mem.copyForwards(Entry, self.entries[i..], self.entries[i + 1 .. self.count]);
        self.count -= 1;
    }

    fn available(self: *const Cache) u64 {
        if (self.count == 0) return self.budget;
        const oldest = self.entries[0].offset;
        if (oldest >= self.cursor) return oldest - self.cursor;
        return self.budget - self.cursor + oldest;
    }

    pub fn put(self: *Cache, key: Key, bytes: []const u8) !void {
        if (bytes.len == 0 or bytes.len > self.budget) return;
        if (self.find(key)) |i| self.remove(i);
        while (self.count == self.entries.len or self.available() < bytes.len) self.remove(0);

        const first = @min(bytes.len, self.budget - self.cursor);
        try self.file.writePositionalAll(self.io, bytes[0..first], self.cursor);
        if (first < bytes.len) try self.file.writePositionalAll(self.io, bytes[first..], 0);

        self.entries[self.count] = .{
            .key = key,
            .offset = self.cursor,
            .len = bytes.len,
            .checksum = std.hash.Wyhash.hash(0, bytes),
        };
        self.count += 1;
        self.cursor = if (first == self.budget - self.cursor) bytes.len - first else self.cursor + first;
    }

    pub fn get(self: *Cache, allocator: std.mem.Allocator, key: Key) !?[]u8 {
        const i = self.find(key) orelse return null;
        const entry = self.entries[i];
        const bytes = try allocator.alloc(u8, entry.len);
        errdefer allocator.free(bytes);
        const first = @min(bytes.len, self.budget - entry.offset);
        if (try self.file.readPositionalAll(self.io, bytes[0..first], entry.offset) == first and
            (first == bytes.len or try self.file.readPositionalAll(self.io, bytes[first..], 0) == bytes.len - first) and
            std.hash.Wyhash.hash(0, bytes) == entry.checksum) return bytes;

        allocator.free(bytes);
        self.remove(i);
        return null;
    }
};

const testing = std.testing;
const a: Key = @splat(1);
const b: Key = @splat(2);
const c: Key = @splat(3);

fn expectHit(cache: *Cache, key: Key, expected: []const u8) !void {
    const bytes = try cache.get(testing.allocator, key) orelse return error.MissingEntry;
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, expected, bytes);
}

test "render scratch shares file pressure and preserves caller copies across eviction" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "scratch", .{ .read = true });
    defer file.close(io);
    try tmp.dir.deleteFile(io, "scratch");
    var cache = Cache.init(io, file, 8);
    try cache.put(a, "abc");
    try cache.put(b, "def");
    const copy = (try cache.get(testing.allocator, a)).?;
    defer testing.allocator.free(copy);
    try cache.put(c, "12345");
    try testing.expectEqualStrings("abc", copy);
    try testing.expect(try cache.get(testing.allocator, a) == null);
    try expectHit(&cache, b, "def");
    try expectHit(&cache, c, "12345");
    try cache.put(b, "oversized");
    try expectHit(&cache, b, "def");
    try cache.put(b, "new");
    try expectHit(&cache, b, "new");
    try expectHit(&cache, c, "12345");
    try cache.put(a, "12345678");
    try expectHit(&cache, a, "12345678");
    try testing.expect(try cache.get(testing.allocator, b) == null);
    try testing.expect(try cache.get(testing.allocator, c) == null);
    try testing.expectEqual(8, try file.length(io));
}

test "render scratch rejects corrupt and truncated entries and accepts fresh replacements" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "scratch", .{ .read = true });
    defer file.close(io);
    var cache = Cache.init(io, file, 8);
    try cache.put(a, "first");
    try cache.put(b, "two");
    try file.writePositionalAll(io, "X", 1);
    try testing.expect(try cache.get(testing.allocator, a) == null);
    try expectHit(&cache, b, "two");
    try file.setLength(io, 0);
    try testing.expect(try cache.get(testing.allocator, b) == null);
    try cache.put(a, "fresh");
    try expectHit(&cache, a, "fresh");
}

test "render scratch never publishes a failed write" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "scratch", .{});
    file.close(io);
    const reader = try tmp.dir.openFile(io, "scratch", .{});
    defer reader.close(io);
    var cache = Cache.init(io, reader, 10);
    try testing.expectError(error.NotOpenForWriting, cache.put(a, "png"));
    try testing.expect(try cache.get(testing.allocator, a) == null);
}

test "render scratch bounds the index even with spare disk space" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "scratch", .{ .read = true });
    defer file.close(io);
    var cache = Cache.init(io, file, 4096);
    try cache.put(a, "old");
    for (0..cache.entries.len) |i| {
        var key: Key = @splat(0);
        std.mem.writeInt(u64, key[0..8], i, .little);
        try cache.put(key, "x");
    }
    try testing.expect(try cache.get(testing.allocator, a) == null);
    try expectHit(&cache, @splat(0), "x");
}
