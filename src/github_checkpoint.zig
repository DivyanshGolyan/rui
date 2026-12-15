const std = @import("std");
const scratch = @import("github_watch_file.zig");
const Pool = scratch.Pool;
const File = scratch.File;

pub const Storage = struct {
    committed: *File,
    staging: *File,
    slots: [32]?Slot = @splat(null),
    pending: ?usize = null,
    sink: File.Writer = undefined,
    stream: *std.Io.Writer = undefined,
    output: [4096]u8 = undefined,
    source: File.Reader = undefined,
    input: [4096]u8 = undefined,

    const Slot = struct { start: u64, end: u64 };

    pub fn init(pool: *Pool) Storage {
        return .{ .committed = pool.file(.checkpoint_a), .staging = pool.file(.checkpoint_b) };
    }

    pub fn begin(self: *Storage, index: usize) !void {
        self.pending = null;
        if (index >= self.slots.len) return error.InvalidSourceIndex;
        try self.staging.truncate(0);
        self.stream = self.sink.open(self.staging, 0, &self.output);
        self.pending = index;
    }

    pub fn writer(self: *Storage) *std.Io.Writer {
        std.debug.assert(self.pending != null);
        return self.stream;
    }

    pub fn commit(self: *Storage, index: usize) !void {
        if (self.pending != index) return error.InvalidSourceIndex;
        self.pending = null;
        try self.sink.finish();
        var next = self.slots;
        next[index] = .{ .start = 0, .end = self.staging.length };
        for (self.slots, 0..) |entry, i| {
            if (i == index) continue;
            const slot = entry orelse continue;
            const start = self.staging.length;
            var offset = slot.start;
            while (offset < slot.end) {
                const bytes = self.output[0..@intCast(@min(self.output.len, slot.end - offset))];
                try self.committed.readAt(offset, bytes);
                try self.staging.writeAt(self.staging.length, bytes);
                offset += bytes.len;
            }
            next[i] = .{ .start = start, .end = self.staging.length };
        }
        std.mem.swap(*File, &self.committed, &self.staging);
        self.slots = next;
    }

    pub fn reader(self: *Storage, index: usize) !*std.Io.Reader {
        return self.readerAt(index, 0);
    }

    pub fn readerAt(self: *Storage, index: usize, offset: u64) !*std.Io.Reader {
        if (index >= self.slots.len) return error.InvalidSourceIndex;
        const slot = self.slots[index] orelse return error.EndOfStream;
        if (offset > slot.end - slot.start) return error.EndOfStream;
        return self.source.range(self.committed, slot.start + offset, slot.end, &self.input);
    }
};

pub const TestPool = struct {
    tmp: std.testing.TmpDir,
    usage: std.atomic.Value(u64),
    pool: Pool,

    pub fn open(self: *TestPool) !*Pool {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.usage = .init(0);
        self.pool = try Pool.open(std.testing.io, self.tmp.dir, 1, .{ .used = &self.usage, .limit = std.math.maxInt(u64) });
        return &self.pool;
    }

    pub fn deinit(self: *TestPool) void {
        self.pool.deinit();
        self.tmp.cleanup();
    }
};

fn replace(storage: *Storage, index: usize, bytes: []const u8) !void {
    try storage.begin(index);
    try storage.writer().writeAll(bytes);
    try storage.commit(index);
}

fn expectSlot(storage: *Storage, index: usize, bytes: []const u8) !void {
    const input = try storage.reader(index);
    var remaining = bytes;
    while (remaining.len != 0) {
        const n = @min(remaining.len, 512);
        try std.testing.expectEqualStrings(remaining[0..n], try input.take(n));
        remaining = remaining[n..];
    }
    try std.testing.expectError(error.EndOfStream, input.takeByte());
}

test "GitHub checkpoints isolate sources and simultaneous watches sharing a scratch budget" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var usage = std.atomic.Value(u64).init(7);
    const budget = @import("ScratchBudget.zig"){ .used = &usage, .limit = 65536 };
    {
        var pool = try Pool.open(std.testing.io, tmp.dir, 1, budget);
        defer pool.deinit();
        var first = Storage.init(&pool);
        try std.testing.expectError(error.EndOfStream, first.reader(0));
        try std.testing.expectError(error.InvalidSourceIndex, first.begin(32));
        const large: [9000]u8 = @splat('a');
        try replace(&first, 31, &large);
        try std.testing.expectEqual(9007, usage.load(.acquire));
        {
            var other = try Pool.open(std.testing.io, tmp.dir, 2, budget);
            defer other.deinit();
            var second = Storage.init(&other);
            try replace(&second, 31, "other");
            try std.testing.expectEqual(9012, usage.load(.acquire));
            var names = tmp.dir.iterate();
            try std.testing.expect(try names.next(std.testing.io) == null);
            try replace(&first, 0, "zero");
            try expectSlot(&first, 0, "zero");
            try expectSlot(&first, 31, &large);
            try replace(&first, 31, "");
            try expectSlot(&first, 31, "");
            try expectSlot(&first, 0, "zero");
            try expectSlot(&second, 31, "other");
        }
        try first.begin(1);
        try std.testing.expectEqual(11, usage.load(.acquire));
    }
    try std.testing.expectEqual(7, usage.load(.acquire));
}

test "GitHub checkpoints preserve every slot after abandoned writes, failed flush and failed copy" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var usage = std.atomic.Value(u64).init(0);
    var pool = try Pool.open(std.testing.io, tmp.dir, 3, .{ .used = &usage, .limit = 4096 + 8 });
    defer pool.deinit();
    var storage = Storage.init(&pool);
    try replace(&storage, 1, "keep");
    try replace(&storage, 0, "old");
    try storage.begin(0);
    try storage.writer().writeAll("partial");
    try storage.writer().flush();
    try expectSlot(&storage, 0, "old");
    try std.testing.expectError(error.WriteFailed, replace(&storage, 0, "too large"));
    try expectSlot(&storage, 0, "old");
    try std.testing.expectError(error.ScratchCapacityExceeded, replace(&storage, 0, "large"));
    try expectSlot(&storage, 0, "old");
    try expectSlot(&storage, 1, "keep");
    try replace(&storage, 0, "new");
    try expectSlot(&storage, 0, "new");
    try expectSlot(&storage, 1, "keep");
}

test "GitHub checkpoint offsets stay relative to the committed source while its replacement streams" {
    var fixture: TestPool = undefined;
    const pool = try fixture.open();
    defer fixture.deinit();
    var storage = Storage.init(pool);
    try replace(&storage, 2, "before");
    try replace(&storage, 0, "prefix");
    try storage.begin(2);
    try storage.writer().writeAll("next");
    try storage.writer().flush();
    try storage.writer().writeAll("-");
    const input = try storage.readerAt(2, 2);
    try storage.writer().writeAll(try input.take(4));
    try std.testing.expectError(error.EndOfStream, (try storage.readerAt(2, 6)).takeByte());
    try std.testing.expectError(error.EndOfStream, storage.readerAt(2, std.math.maxInt(u64)));
    try storage.commit(2);
    try expectSlot(&storage, 2, "next-fore");
    try expectSlot(&storage, 0, "prefix");
}
