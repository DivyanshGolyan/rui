const std = @import("std");
const ScratchBudget = @import("ScratchBudget.zig");
const named_scratch = @import("named_scratch.zig");

const page_size = 4096;
const zero_page: [page_size]u8 = @splat(0);

pub const Pool = struct {
    io: std.Io,
    handle: std.Io.File,
    budget: ScratchBudget,
    charged: u64 = 0,
    metadata: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    files: std.EnumArray(File.Role, File) = .initFill(.{}),
    owners: std.ArrayList(Owner) = .empty,

    const Owner = packed struct(u32) { role: File.Role, page: u29 };

    pub fn open(io: std.Io, dir: std.Io.Dir, action: u64, budget: ScratchBudget) !Pool {
        var name_buffer: [96]u8 = undefined;
        const name = try named_scratch.NumericName.@"pr-watch".format(&name_buffer, action, 1);
        const handle = try dir.createFile(io, name, .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600) });
        errdefer handle.close(io);
        try dir.deleteFile(io, name);
        return .{ .io = io, .handle = handle, .budget = budget };
    }

    pub fn file(self: *Pool, role: File.Role) *File {
        const result = self.files.getPtr(role);
        result.pool = self;
        result.role = role;
        return result;
    }

    pub fn deinit(self: *Pool) void {
        self.handle.close(self.io);
        self.budget.release(self.charged);
        self.metadata.deinit();
        self.* = undefined;
    }

    fn trim(self: *Pool) !void {
        const end = if (self.owners.getLastOrNull()) |tail|
            (self.owners.items.len - 1) * @as(u64, page_size) + self.files.getPtr(tail.role).pageUsed(tail.page)
        else
            0;
        if (end == self.charged) return;
        try self.handle.setLength(self.io, end);
        self.budget.release(self.charged - end);
        self.charged = end;
    }
};

pub const File = struct {
    pool: *Pool = undefined,
    role: Role = undefined,
    length: u64 = 0,
    pages: std.ArrayList(u32) = .empty,

    pub const Role = enum(u3) { baseline, events, pages, runs, statuses, checkpoint_a, checkpoint_b };

    pub fn writeAt(self: *File, offset: u64, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        const end = try std.math.add(u64, offset, bytes.len);
        const old_length = self.length;
        errdefer if (self.length > old_length) self.truncate(old_length) catch {};
        if (end > old_length) {
            try self.grow(end);
            const old_tail_gap = @min(offset -| old_length, (page_size - old_length % page_size) % page_size);
            if (old_tail_gap != 0) try self.writeMapped(old_length, zero_page[0..@intCast(old_tail_gap)]);
        }
        try self.writeMapped(offset, bytes);
    }

    fn grow(self: *File, end: u64) !void {
        const pool = self.pool;
        const last = std.math.cast(u29, (end - 1) / page_size) orelse return error.ScratchCapacityExceeded;
        const page_count = @as(usize, last) + 1;
        const extra = page_count - self.pages.items.len;
        const physical_count = pool.owners.items.len + extra;
        if (physical_count > std.math.maxInt(u32)) return error.ScratchCapacityExceeded;
        const physical_last = if (extra == 0) self.pages.items[last] else physical_count - 1;
        const extent = physical_last * @as(u64, page_size) + (end - 1) % page_size + 1;
        const charge = extent -| pool.charged;
        if (charge != 0 and !pool.budget.allocate(charge)) return error.ScratchCapacityExceeded;
        errdefer pool.budget.release(charge);
        try self.pages.ensureUnusedCapacity(pool.metadata.allocator(), extra);
        try pool.owners.ensureUnusedCapacity(pool.metadata.allocator(), extra);
        pool.charged += charge;
        while (self.pages.items.len < page_count) {
            const logical: u29 = @intCast(self.pages.items.len);
            self.pages.appendAssumeCapacity(@intCast(pool.owners.items.len));
            pool.owners.appendAssumeCapacity(.{ .role = self.role, .page = logical });
        }
        self.length = end;
    }

    fn writeMapped(self: *File, offset: u64, bytes: []const u8) !void {
        const pool = self.pool;
        var pos = offset;
        var remaining = bytes;
        while (remaining.len != 0) {
            const available = @min(remaining.len, page_size - @as(usize, @intCast(pos % page_size)));
            try pool.handle.writePositionalAll(pool.io, remaining[0..available], self.physicalOffset(pos));
            remaining = remaining[available..];
            pos += available;
        }
    }

    fn physicalOffset(self: *const File, offset: u64) u64 {
        return @as(u64, self.pages.items[@intCast(offset / page_size)]) * page_size + offset % page_size;
    }

    pub fn readAt(self: *const File, offset: u64, bytes: []u8) !void {
        if (offset > self.length or bytes.len > self.length - offset) return error.EndOfStream;
        const pool = self.pool;
        var pos = offset;
        var remaining = bytes;
        while (remaining.len != 0) {
            const available = @min(remaining.len, page_size - @as(usize, @intCast(pos % page_size)));
            if (try pool.handle.readPositionalAll(pool.io, remaining[0..available], self.physicalOffset(pos)) != available) return error.EndOfStream;
            remaining = remaining[available..];
            pos += available;
        }
    }

    fn pageUsed(self: *const File, page: u29) usize {
        return @intCast(@min(page_size, self.length - @as(u64, page) * page_size));
    }

    pub fn truncate(self: *File, length: u64) !void {
        std.debug.assert(length <= self.length);
        const pool = self.pool;
        const page_count = length / page_size + @intFromBool(length % page_size != 0);
        var buffer: [page_size]u8 = undefined;
        while (self.pages.items.len > page_count) {
            const freed = self.pages.getLast();
            const tail_index = pool.owners.items.len - 1;
            if (freed != tail_index) {
                const owner = pool.owners.getLast();
                const source = pool.files.getPtr(owner.role);
                const payload = buffer[0..source.pageUsed(owner.page)];
                if (try pool.handle.readPositionalAll(pool.io, payload, tail_index * @as(u64, page_size)) != payload.len) return error.EndOfStream;
                try pool.handle.writePositionalAll(pool.io, payload, freed * @as(u64, page_size));
                source.pages.items[owner.page] = freed;
                pool.owners.items[freed] = owner;
            }
            _ = pool.owners.pop();
            _ = self.pages.pop();
            self.length = self.pages.items.len * @as(u64, page_size);
        }
        self.length = length;
        try pool.trim();
    }

    pub const Reader = struct {
        file: *const File,
        offset: u64,
        end: u64,
        interface: std.Io.Reader,

        pub fn open(self: *Reader, file: *const File, offset: u64, buffer: []u8) *std.Io.Reader {
            return self.range(file, offset, file.length, buffer);
        }

        pub fn range(self: *Reader, file: *const File, offset: u64, end: u64, buffer: []u8) *std.Io.Reader {
            std.debug.assert(end <= file.length);
            self.* = .{ .file = file, .offset = offset, .end = end, .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 } };
            return &self.interface;
        }

        pub fn logicalPos(self: *const Reader) u64 {
            return self.offset - (self.interface.end - self.interface.seek);
        }

        fn stream(interface: *std.Io.Reader, destination: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *Reader = @alignCast(@fieldParentPtr("interface", interface));
            if (self.offset >= self.end) return error.EndOfStream;
            const available: usize = @intCast(@min(self.end - self.offset, page_size));
            const count = limit.minInt(available);
            if (count == 0) return 0;
            const output = try destination.writableSliceGreedy(1);
            const n = @min(count, output.len);
            self.file.readAt(self.offset, output[0..n]) catch return error.ReadFailed;
            destination.advance(n);
            self.offset += n;
            return n;
        }
    };

    pub const Writer = struct {
        file: *File,
        offset: u64,
        interface: std.Io.Writer,

        pub fn open(self: *Writer, file: *File, offset: u64, buffer: []u8) *std.Io.Writer {
            self.* = .{ .file = file, .offset = offset, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
            return &self.interface;
        }

        pub fn finish(self: *Writer) !void {
            try self.interface.flush();
            try self.file.truncate(self.offset);
        }

        fn put(self: *Writer, bytes: []const u8) std.Io.Writer.Error!void {
            self.file.writeAt(self.offset, bytes) catch return error.WriteFailed;
            self.offset += bytes.len;
        }

        fn drain(interface: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *Writer = @alignCast(@fieldParentPtr("interface", interface));
            try self.put(interface.buffered());
            interface.end = 0;
            var written: usize = 0;
            for (data[0 .. data.len - 1]) |bytes| {
                try self.put(bytes);
                written += bytes.len;
            }
            for (0..splat) |_| {
                try self.put(data[data.len - 1]);
                written += data[data.len - 1].len;
            }
            return written;
        }
    };
};

test "PR watch scratch shares one charge, compacts released pages, and reuses capacity" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var usage = std.atomic.Value(u64).init(10);
    {
        var pool = try Pool.open(io, tmp.dir, 19, .{ .used = &usage, .limit = 10 + 3 * page_size });
        defer pool.deinit();
        var names = tmp.dir.iterate();
        try std.testing.expect(try names.next(io) == null);
        try std.testing.expectEqual(10, usage.load(.acquire));
        const baseline = pool.file(.baseline);
        const events = pool.file(.events);
        const pages = pool.file(.pages);
        try baseline.writeAt(page_size + 2, "base");
        try baseline.writeAt(0, "first");
        try events.writeAt(0, "event");
        try std.testing.expectEqual(10 + 2 * page_size + 5, usage.load(.acquire));
        try std.testing.expectError(error.ScratchCapacityExceeded, pages.writeAt(0, "full"));
        try std.testing.expectEqual(0, pages.length);
        try baseline.truncate(3);
        try std.testing.expectEqual(10 + page_size + 5, usage.load(.acquire));
        try baseline.truncate(0);
        try std.testing.expectEqual(15, usage.load(.acquire));
        try pages.writeAt(0, "page");
        var event: [5]u8 = undefined;
        try events.readAt(0, &event);
        try std.testing.expectEqualStrings("event", &event);
        try events.truncate(0);
        try std.testing.expectEqual(14, usage.load(.acquire));
    }
    try std.testing.expectEqual(10, usage.load(.acquire));
}

test "PR watch scratch zeroes regrowth across translated pages and reports buffered reader position" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var usage = std.atomic.Value(u64).init(0);
    var pool = try Pool.open(io, tmp.dir, 20, .{ .used = &usage, .limit = 5 * page_size });
    defer pool.deinit();
    const events = pool.file(.events);
    const baseline = pool.file(.baseline);
    try baseline.writeAt(page_size - 3, "end");
    try events.writeAt(page_size - 3, "old");
    try baseline.truncate(0);
    try baseline.writeAt(0, "interleaved");
    try events.truncate(page_size - 3);
    var output: [5]u8 = undefined;
    var sink: File.Writer = undefined;
    const writer = sink.open(events, page_size + 1, &output);
    try writer.writeAll("new");
    try sink.finish();

    var input: [8]u8 = undefined;
    var source: File.Reader = undefined;
    const reader = source.open(events, page_size - 3, &input);
    try std.testing.expectEqualStrings("\x00\x00", try reader.take(2));
    try std.testing.expectEqual(page_size - 1, source.logicalPos());
    var rest: [5]u8 = undefined;
    try reader.readSliceAll(&rest);
    try std.testing.expectEqualStrings("\x00\x00new", &rest);
    try std.testing.expectEqual(page_size + 4, source.logicalPos());
    try std.testing.expectError(error.EndOfStream, reader.takeByte());
    try events.writeAt(page_size - 1, "\x03\x00new");
    const direct = source.open(events, page_size - 1, &.{});
    var bytes: [3]u8 = undefined;
    const event = try @import("github_watch_events.zig").readEvent(direct, &bytes);
    try std.testing.expectEqualStrings("new", event);
    try std.testing.expectEqual(page_size + 4, source.logicalPos());
}
