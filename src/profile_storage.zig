const std = @import("std");
const Record = @import("profile_record.zig").Record;
const Io = std.Io;
pub const min_bytes: u64 = 1024 * 1024;
pub const default_bytes: u64 = 256 * min_bytes;
pub const max_bytes: u64 = 4096 * min_bytes;
pub const Host = enum(u64) { pending, partial, observed, mixed };
pub const Status = struct {
    enabled: bool = false,
    generation: u64 = 0,
    limit_bytes: u64 = default_bytes,
    used_bytes: u64 = 0,
    records: u64 = 0,
    evicted: u64 = 0,
    dropped: u64 = 0,
    oldest_ms: ?i64 = null,
    newest_ms: ?i64 = null,
    host: Host = .pending,
};
pub const Snapshot = Timing.Contents;
pub const Action = union(enum) { enable: ?u64, timings, memory, disable, clear };

pub const Changes = struct {
    const Outcome = enum { unchanged, committed, uncertain, cleanup_uncertain };
    timings: Outcome = .unchanged,
    memory: Outcome = .unchanged,

    pub fn unchanged(self: Changes) bool {
        return self.timings == .unchanged and self.memory == .unchanged;
    }
};

const private_file = @import("private_file.zig");
const c = @import("posix");
const OpenMode = enum { inspect, write, create };

fn open(io: Io, path: []const u8, mode: OpenMode) !Io.File {
    if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidProfilePath;
    if (mode == .create) {
        const parent = std.fs.path.dirname(path) orelse return error.InvalidProfilePath;
        Io.Dir.cwd().createDir(io, parent, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
    var dir = try private_file.openParent(io, path);
    defer dir.close(io);
    return openAt(io, dir, std.fs.path.basename(path), mode);
}

fn openAt(io: Io, dir: Io.Dir, name: []const u8, mode: OpenMode) !Io.File {
    const file: Io.File = .{ .handle = try std.posix.openat(dir.handle, name, .{
        .ACCMODE = if (mode == .inspect) .RDONLY else .RDWR,
        .CREAT = mode == .create,
        .NONBLOCK = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, 0o600), .flags = .{ .nonblocking = true } };
    errdefer file.close(io);
    try private_file.validateFile(io, file);
    const stat = try file.stat(io);
    if (stat.nlink != 1 or stat.permissions.toMode() & 0o7777 != 0o600) return error.InsecureProfile;
    for (0..10) |_| {
        if (try file.tryLock(io, if (mode == .inspect) .shared else .exclusive)) break;
        try io.sleep(.fromMilliseconds(2), .awake);
    } else return error.ProfileBusy;
    return file;
}

pub threadlocal var test_fault: enum { none, reserve, payload, finalize } = .none;
const Timing = Ring(Record, "RUIprof1".*);
const MemoryRecord = @import("profile_memory.zig").Record;
const legacy_magic = "RUImem01".*;
const memory_magic = "RUImem02".*;
const Memory = Ring(MemoryRecord, memory_magic);

fn Ring(comptime Item: type, comptime magic: [8]u8) type {
    return struct {
        const Contents = struct { status: Status, records: []Item };

        const Header = extern struct {
            signature: [8]u8 = magic,
            generation: u64 = 0,
            enabled: u64 = 0,
            limit: u64 = if (Item == MemoryRecord) min_bytes else default_bytes,
            first: u64 = 0,
            count: u64 = 0,
            evicted: u64 = 0,
            dropped: u64 = 0,
            host: u64 = 0,
            checksum: u64 = 0,

            fn digest(h: *const Header) u64 {
                return std.hash.Wyhash.hash(0, std.mem.asBytes(h)[0..@offsetOf(Header, "checksum")]);
            }

            fn legacy(h: Header) bool {
                return Item == MemoryRecord and std.mem.eql(u8, &h.signature, &legacy_magic);
            }

            fn stride(h: Header) usize {
                return if (h.legacy()) MemoryRecord.legacy_size else @sizeOf(Item);
            }

            fn capacity(h: Header) u64 {
                return (h.limit - @sizeOf(Header)) / h.stride();
            }

            fn offset(h: Header, index: u64) u64 {
                return @sizeOf(Header) + index * h.stride();
            }

            fn indexAt(h: Header, position: u64) u64 {
                return (h.first + position) % h.capacity();
            }

            fn load(io: Io, file: Io.File) !Header {
                var h: Header = undefined;
                const n = try file.readPositionalAll(io, std.mem.asBytes(&h), 0);
                if (n == 0) return .{};
                if (n != @sizeOf(Header) or (!std.mem.eql(u8, &h.signature, &magic) and !h.legacy()) or h.digest() != h.checksum or
                    !validLimit(h.limit) or (Item == MemoryRecord and h.limit != min_bytes) or h.first >= h.capacity() or h.count > h.capacity() or h.enabled > 1 or
                    std.enums.fromInt(Host, h.host) == null) return error.InvalidProfile;
                return h;
            }

            fn writable(io: Io, file: Io.File, generation: u64) !Header {
                const h = try load(io, file);
                if (h.enabled == 0 or generation != h.generation) return error.ProfileChanged;
                return h;
            }

            fn commit(h: *Header, io: Io, file: Io.File) !void {
                h.checksum = h.digest();
                try file.writePositionalAll(io, std.mem.asBytes(h), 0);
            }

            fn observed(h: Header, io: Io, file: Io.File, old: Header) error{InvalidProfile}!Changes.Outcome {
                const actual = load(io, file) catch |err| switch (err) {
                    error.InvalidProfile => return error.InvalidProfile,
                    else => return .uncertain,
                };
                if (std.meta.eql(actual, old)) return .unchanged;
                return if (std.meta.eql(actual, h)) .committed else .uncertain;
            }

            fn restore(h: Header, io: Io, file: Io.File, old: Header, outcome: *Changes.Outcome) !void {
                var saved = old;
                saved.commit(io, file) catch |err| {
                    outcome.* = h.observed(io, file, saved) catch .uncertain;
                    return err;
                };
                outcome.* = .unchanged;
            }

            fn publish(h: *Header, io: Io, file: Io.File, old: Header, outcome: *Changes.Outcome) !void {
                h.commit(io, file) catch |err| {
                    outcome.* = h.observed(io, file, old) catch {
                        try h.restore(io, file, old, outcome);
                        return err;
                    };
                    return err;
                };
                outcome.* = .committed;
            }

            fn trim(h: Header, io: Io, file: Io.File, outcome: *Changes.Outcome) !void {
                if (h.count != 0) return;
                file.setLength(io, @sizeOf(Header)) catch |err| {
                    outcome.* = .cleanup_uncertain;
                    return err;
                };
            }

            fn describe(h: Header, io: Io, file: Io.File) !Status {
                var stat: c.struct_stat = undefined;
                if (c.fstat(file.handle, &stat) != 0) return error.StatFailed;
                var result: Status = .{
                    .generation = h.generation,
                    .enabled = h.enabled == 1,
                    .limit_bytes = h.limit,
                    .used_bytes = @as(u64, @intCast(stat.st_blocks)) * 512,
                    .records = h.count,
                    .evicted = h.evicted,
                    .dropped = h.dropped,
                    .host = @fromBackingInt(@intCast(h.host)),
                };
                if (h.count > 0) {
                    var one: [1]Item = undefined;
                    try h.readAt(io, file, h.first, &one);
                    result.oldest_ms = one[0].unix_ms;
                    try h.readAt(io, file, h.indexAt(h.count - 1), &one);
                    result.newest_ms = one[0].unix_ms;
                }
                return result;
            }

            fn readAt(h: Header, io: Io, file: Io.File, index: u64, out: []Item) !void {
                const expand = h.legacy();
                const size = h.stride();
                const bytes = std.mem.sliceAsBytes(out)[0 .. out.len * size];
                if (try file.readPositionalAll(io, bytes, h.offset(index)) != bytes.len) return error.InvalidProfile;
                var i = out.len;
                while (i > 0) {
                    i -= 1;
                    const raw = bytes[i * size ..];
                    const tag = raw[@offsetOf(Item, "phase")..][0..8];
                    if (std.enums.fromInt(@FieldType(Item, "phase"), std.mem.bytesToValue(u64, tag)) == null) return error.InvalidProfile;
                    if (Item == MemoryRecord and expand) {
                        const decoded = MemoryRecord.fromLegacy(raw[0..MemoryRecord.legacy_size]);
                        out[i] = decoded;
                    }
                }
            }

            fn readRange(h: Header, io: Io, file: Io.File, position: u64, out: []Item) !void {
                const start = h.indexAt(position);
                const split = @min(h.capacity() - start, out.len);
                if (split > 0) try h.readAt(io, file, start, out[0..split]);
                if (split < out.len) try h.readAt(io, file, 0, out[split..]);
            }
        };

        fn validLimit(limit: u64) bool {
            return limit >= min_bytes and limit <= max_bytes and limit % min_bytes == 0;
        }

        fn save(io: Io, file: Io.File, current: Header, records: []const Item, dropped: u64, comptime target: enum { live, staged }) !void {
            var h = current;
            if (records.len == 0 and dropped == 0) return;
            const overflow = (h.count + records.len) -| h.capacity();
            const removed = @min(h.count, overflow);
            const batch = records[overflow - removed ..];
            h.first = h.indexAt(removed);
            h.count -= removed;
            h.evicted +|= overflow;
            const previous_losses = h.dropped +| dropped;
            h.dropped = previous_losses +| batch.len;
            if (@import("builtin").is_test and test_fault == .reserve) return error.InputOutput;
            if (target == .staged) return publishBatch(io, file, &h, batch, previous_losses);
            try h.commit(io, file);
            if (batch.len == 0) return;
            publishBatch(io, file, &h, batch, previous_losses) catch return error.ProfileBatchDropped;
        }

        fn publishBatch(io: Io, file: Io.File, h: *Header, batch: []const Item, previous_losses: u64) !void {
            if (@import("builtin").is_test and test_fault == .payload) return error.InputOutput;
            const start = h.indexAt(h.count);
            const split = @min(h.capacity() - start, batch.len);
            try file.writePositionalAll(io, std.mem.sliceAsBytes(batch[0..split]), h.offset(start));
            if (split < batch.len) try file.writePositionalAll(io, std.mem.sliceAsBytes(batch[split..]), h.offset(0));
            if (Item == Record) for (batch) |r| switch (r.phase) {
                .host_handler => h.host |= @backingInt(Host.observed),
                .host_unavailable => h.host |= @backingInt(Host.partial),
                else => {},
            };
            if (Item == MemoryRecord) for (batch) |r| {
                if (r.attempt != 0) h.host |= @backingInt(if (r.host.lifetime != 0) Host.observed else Host.partial);
            };
            h.count += batch.len;
            h.dropped = previous_losses;
            if (@import("builtin").is_test and test_fault == .finalize) return error.InputOutput;
            try h.commit(io, file);
        }

        pub fn snapshot(io: Io, path: []const u8, gpa: std.mem.Allocator, max_records: usize) !Contents {
            const file = open(io, path, .inspect) catch |err| switch (err) {
                error.FileNotFound => return .{ .status = .{}, .records = &.{} },
                else => return err,
            };
            defer file.close(io);
            const h = try Header.load(io, file);
            const info = try h.describe(io, file);
            const records = try gpa.alloc(Item, @min(h.count, max_records));
            errdefer gpa.free(records);
            try h.readRange(io, file, h.count - records.len, records);
            return .{ .status = info, .records = records };
        }
    };
}

pub fn append(io: Io, path: []const u8, generation: u64, records: []const Record, dropped: u64) !void {
    const file = try open(io, path, .write);
    defer file.close(io);
    try Timing.save(io, file, try Timing.Header.writable(io, file, generation), records, dropped, .live);
}

pub const read = Timing.snapshot;
const memory_name = "memory.bin";

fn sidePath(path: []const u8, buf: []u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}/" ++ memory_name, .{std.fs.path.dirname(path) orelse return error.InvalidProfilePath});
}

const MemoryChange = struct {
    file: Io.File,
    old: Memory.Header,
    next: Memory.Header,

    fn restore(self: MemoryChange, io: Io, changes: *Changes) !void {
        if (changes.timings != .unchanged or changes.memory == .unchanged) return;
        try self.next.restore(io, self.file, self.old, &changes.memory);
    }
};

fn memoryConfig(io: Io, path: []const u8, old: Timing.Header, next: Timing.Header, action: Action) !?MemoryChange {
    if (action == .enable and old.enabled == 1) return null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = open(io, try sidePath(path, &buf), if (action == .memory) .create else .write) catch |err| switch (err) {
        error.FileNotFound => if (action != .memory) return null else return err,
        else => return err,
    };
    errdefer file.close(io);
    const previous = Memory.Header.load(io, file) catch |err| if (err == error.InvalidProfile and action == .clear) Memory.Header{} else return err;
    return .{ .file = file, .old = previous, .next = configuredMemory(previous, old, next, action) };
}

fn configuredMemory(previous: Memory.Header, old: Timing.Header, next: Timing.Header, action: Action) Memory.Header {
    var h = if (previous.generation == old.generation) previous else Memory.Header{};
    const recording = switch (action) {
        .memory => true,
        .timings, .disable => false,
        .enable, .clear => old.enabled == 1 and h.enabled == 1,
    };
    if (action == .clear) h = .{};
    if (recording and h.enabled == 0) h.host = 0;
    h.generation = next.generation;
    h.enabled = @intFromBool(recording);
    return h;
}

pub fn memory(io: Io, path: []const u8, gpa: std.mem.Allocator, count: usize) !Memory.Contents {
    const empty: Memory.Contents = .{ .status = .{ .limit_bytes = min_bytes }, .records = &.{} };
    const file = open(io, path, .inspect) catch |err| switch (err) {
        error.FileNotFound => return empty,
        else => return err,
    };
    defer file.close(io);
    const h = try Timing.Header.load(io, file);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var snapshot = try Memory.snapshot(io, try sidePath(path, &buf), gpa, count);
    if (snapshot.status.generation != h.generation or snapshot.status.limit_bytes != min_bytes) {
        gpa.free(snapshot.records);
        return empty;
    }
    if (h.enabled == 0) snapshot.status.enabled = false;
    return snapshot;
}

pub fn appendMemory(io: Io, path: []const u8, generation: u64, records: []const MemoryRecord, dropped: u64) !void {
    for ([_]OpenMode{ .inspect, .write }) |mode| {
        const file = try open(io, path, mode);
        defer file.close(io);
        _ = try Timing.Header.writable(io, file, generation);
        var dir = try private_file.openParent(io, path);
        defer dir.close(io);
        const samples = try openAt(io, dir, memory_name, .write);
        defer samples.close(io);
        const h = try Memory.Header.writable(io, samples, generation);
        if (records.len == 0 or !h.legacy()) return Memory.save(io, samples, h, records, dropped, .live);
        if (mode == .write) return migrateMemory(io, dir, samples, h, records, dropped);
    }
    unreachable;
}

fn migrateMemory(io: Io, dir: Io.Dir, file: Io.File, old: Memory.Header, records: []const MemoryRecord, dropped: u64) !void {
    var replacement = try dir.createFileAtomic(io, memory_name, .{ .permissions = .fromMode(0o600), .replace = true });
    defer replacement.deinit(io);
    try replacement.file.setPermissions(io, .fromMode(0o600));
    var h = old;
    h.signature = memory_magic;
    h.first = 0;
    h.count = @min(old.count, h.capacity() -| records.len);
    const removed = old.count - h.count;
    h.evicted +|= removed;
    var chunk: [32]MemoryRecord = undefined;
    var copied: u64 = 0;
    while (copied < h.count) {
        const batch = chunk[0..@min(chunk.len, h.count - copied)];
        try old.readRange(io, file, removed + copied, batch);
        try replacement.file.writePositionalAll(io, std.mem.sliceAsBytes(batch), h.offset(copied));
        copied += batch.len;
    }
    try Memory.save(io, replacement.file, h, records, dropped, .staged);
    try replacement.file.sync(io);
    try replacement.replace(io);
}

pub fn status(io: Io, path: []const u8) !Status {
    const file = open(io, path, .inspect) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    defer file.close(io);
    return (try Timing.Header.load(io, file)).describe(io, file);
}

fn configured(old: Timing.Header, action: Action) !Timing.Header {
    var h = old;
    switch (action) {
        .enable => |requested| {
            const limit = requested orelse h.limit;
            if (limit != h.limit and h.count != 0 and (limit < h.limit or h.first + h.count > h.capacity())) return error.ProfileClearRequired;
            h.limit = limit;
            h.enabled = 1;
        },
        .timings, .memory => h.enabled = 1,
        .disable => h.enabled = 0,
        .clear => h = .{ .limit = h.limit, .enabled = h.enabled },
    }
    if (h.count == 0) h.first = 0;
    if (h.enabled == 1 and old.enabled == 0) h.host = 0;
    return h;
}

fn createsHistory(action: Action) !bool {
    if (action == .enable) if (action.enable) |limit| {
        if (!Timing.validLimit(limit)) return error.InvalidProfileLimit;
    };
    return action == .enable or action == .timings or action == .memory;
}

fn requireMissingTimings(io: Io, path: []const u8) !void {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    return error.ProfileBusy;
}

pub fn configure(io: Io, path: []const u8, action: Action, changes: *Changes) !Status {
    changes.* = .{};
    const create = try createsHistory(action);
    const file = open(io, path, if (create) .create else .write) catch |err| switch (err) {
        error.FileNotFound => if (create) return err else null,
        else => return err,
    };
    defer if (file) |f| f.close(io);
    if (file == null and action == .disable) return .{};
    const old = if (file) |f| Timing.Header.load(io, f) catch |err| switch (err) {
        error.InvalidProfile => if (action == .clear) Timing.Header{} else return err,
        else => return err,
    } else Timing.Header{};
    var h = try configured(old, action);
    if (action == .clear or old.enabled != h.enabled) io.random(std.mem.asBytes(&h.generation));
    var failure: ?anyerror = null;
    var side = memoryConfig(io, path, old, h, action) catch |err| blk: {
        failure = err;
        break :blk null;
    };
    defer if (side) |m| m.file.close(io);
    if (side) |*m| {
        if (file == null) try requireMissingTimings(io, path);
        m.next.publish(io, m.file, m.old, &changes.memory) catch |err| {
            failure = err;
        };
    }
    if (file) |f| {
        if (failure == null or action == .disable) {
            if (failure != null and changes.memory != .committed) h.generation = old.generation;
            h.publish(io, f, old, &changes.timings) catch |err| {
                failure = err;
            };
        }
        if (changes.timings != .committed) {
            if (side) |m| try m.restore(io, changes);
            return failure.?;
        }
        h.trim(io, f, &changes.timings) catch |err| {
            failure = err;
        };
    }
    if (side) |m| {
        if (changes.memory == .committed) try m.next.trim(io, m.file, &changes.memory);
    }
    if (failure) |err| return err;
    return if (file) |f| h.describe(io, f) else .{};
}

const testing = std.testing;
pub fn testConfigure(io: Io, path: []const u8, action: Action) !Status {
    var changes: Changes = .{};
    return configure(io, path, action, &changes);
}

fn testPath(dir: Io.Dir, buf: []u8) ![]const u8 {
    const len = try dir.realPath(testing.io, buf);
    const suffix = "/.rui-profile/profile.bin";
    @memcpy(buf[len..][0..suffix.len], suffix);
    return buf[0 .. len + suffix.len];
}
const sample: Record = .{ .unix_ms = 1, .start_or_request = 2, .duration_ns = 3, .attempt = 4, .participant = 5, .phase = .host_handler };

test "profile storage pools clients and keeps the newest complete records across wrap" {
    if (!@import("os").supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(tmp.dir, &buf);
    try testing.expectEqual(Status{}, try status(io, path));
    try testing.expectError(error.InvalidProfileLimit, testConfigure(io, path, .{ .enable = 1 }));
    const on = try testConfigure(io, path, .{ .enable = min_bytes });
    const n = (Timing.Header{ .limit = min_bytes }).capacity();
    const batch = try testing.allocator.alloc(Record, n + 1);
    defer testing.allocator.free(batch);
    for (batch, 0..) |*r, i| {
        r.* = sample;
        r.unix_ms = @intCast(i);
    }
    try append(io, path, on.generation, batch[0 .. n - 1], 3);
    try testing.expectEqual(Host.observed, (try status(io, path)).host);
    var other = sample;
    other.participant = 8;
    other.phase = .host_unavailable;
    try append(io, path, on.generation, &.{ other, other }, 0);
    const snap = try read(io, path, testing.allocator, 3);
    defer testing.allocator.free(snap.records);
    try testing.expectEqualSlices(Record, &.{ batch[n - 2], other, other }, snap.records);
    try testing.expectEqual(Host.mixed, snap.status.host);
    try testing.expectEqual(on.generation, (try testConfigure(io, path, .{ .enable = null })).generation);
    try testing.expectEqual(1, snap.status.evicted);
    try testing.expectEqual(3, snap.status.dropped);
    try testing.expectEqual(1, snap.status.oldest_ms.?);
    try testing.expect(snap.status.used_bytes <= min_bytes and snap.status.used_bytes > 0);
    try testing.expectError(error.ProfileClearRequired, testConfigure(io, path, .{ .enable = default_bytes }));
    try append(io, path, on.generation, batch, 0);
    const all = try read(io, path, testing.allocator, batch.len);
    defer testing.allocator.free(all.records);
    try testing.expectEqualSlices(Record, batch[1..], all.records);
    try testing.expectEqual(n + 2, all.status.evicted);
    const cleared = try testConfigure(io, path, .clear);
    try testing.expect(cleared.enabled and cleared.records == 0 and cleared.used_bytes < min_bytes);
    try testing.expectError(error.ProfileChanged, append(io, path, on.generation, &.{sample}, 0));
    try append(io, path, cleared.generation, &.{other}, 0);
    try testing.expectEqual(Host.partial, (try status(io, path)).host);
    try append(io, path, cleared.generation, &.{sample}, 0);
    try testing.expectEqual(Host.mixed, (try status(io, path)).host);
    const off = try testConfigure(io, path, .disable);
    try testing.expect(!off.enabled and off.records == 2);
    try testing.expectError(error.ProfileChanged, append(io, path, cleared.generation, &.{sample}, 0));
    try testing.expectEqual(min_bytes, (try testConfigure(io, path, .{ .enable = null })).limit_bytes);
}

fn publish(path: []const u8, generation: u64) !void {
    var threaded: Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    for (0..20) |i| {
        var a = sample;
        a.unix_ms = @intCast(i);
        try append(threaded.io(), path, generation, &.{ a, a }, 0);
    }
}

test "profile storage live readers see whole batches and invalid phase tags fail closed" {
    if (!@import("os").supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(tmp.dir, &buf);
    const on = try testConfigure(io, path, .{ .enable = null });
    {
        const thread = try std.Thread.spawn(.{}, publish, .{ path, on.generation });
        defer thread.join();
        for (0..20) |_| {
            const view = try read(io, path, testing.allocator, 40);
            defer testing.allocator.free(view.records);
            try testing.expectEqual(0, view.records.len % 2);
            for (view.records, 0..) |r, i| try testing.expectEqual(@as(i64, @intCast(i / 2)), r.unix_ms);
        }
    }
    try testing.expectEqual(40, (try status(io, path)).records);
    const file = try tmp.dir.openFile(io, ".rui-profile/profile.bin", .{ .mode = .write_only });
    defer file.close(io);
    try file.writePositionalAll(io, &@as([8]u8, @splat(0xff)), (Timing.Header{}).offset(2) + @offsetOf(Record, "phase"));
    try testing.expectError(error.InvalidProfile, read(io, path, testing.allocator, 40));
    try file.setLength(io, 3);
    try testing.expectError(error.InvalidProfile, status(io, path));
    try testing.expect(!(try testConfigure(io, path, .clear)).enabled);
}

test "profile storage refuses hard links and permissive directories" {
    if (!@import("os").supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(tmp.dir, &buf);
    try tmp.dir.createDir(io, ".rui-profile", .fromMode(0o700));
    var dir = try tmp.dir.openDir(io, ".rui-profile", .{ .iterate = true });
    defer dir.close(io);
    try dir.setPermissions(io, .fromMode(0o750));
    try testing.expectError(error.InsecureCredentialDirectory, testConfigure(io, path, .{ .enable = null }));
    try dir.setPermissions(io, .fromMode(0o700));
    const other = try tmp.dir.createFile(io, "other", .{ .permissions = .fromMode(0o600) });
    defer other.close(io);
    try tmp.dir.hardLink("other", dir, "profile.bin", io, .{});
    try testing.expectError(error.InsecureProfile, testConfigure(io, path, .{ .enable = null }));
    try testing.expectEqual(0, (try other.stat(io)).size);
}

const memory_file = ".rui-profile/" ++ memory_name;
const legacy_capacity: comptime_int = (min_bytes - @sizeOf(Memory.Header)) / MemoryRecord.legacy_size;

fn memoryBytes(dir: Io.Dir) ![]u8 {
    return dir.readFileAlloc(testing.io, memory_file, testing.allocator, .limited(min_bytes + 1));
}

fn memorySample(ms: i64) MemoryRecord {
    return .{ .unix_ms = ms, .participant = 2, .phase = .paint, .trigger_ns = 3, .events = 4, .terminal = .{ .footprint = 1024 }, .attempt = 5, .host = .{ .lifetime = 6, .dispatch = 7 } };
}

fn seedLegacy(path: []const u8, count: usize) !u64 {
    const io = testing.io;
    const on = try testConfigure(io, path, .memory);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const file = try open(io, try sidePath(path, &buf), .write);
    defer file.close(io);
    var h: Memory.Header = .{
        .signature = "RUImem01".*,
        .generation = on.generation,
        .enabled = 1,
        .first = if (count == legacy_capacity) 3 else 0,
        .count = count,
        .evicted = 3,
        .dropped = 7,
        .host = @backingInt(Host.observed),
    };
    try h.commit(io, file);
    const samples = try testing.allocator.alloc([MemoryRecord.legacy_size]u8, count);
    defer testing.allocator.free(samples);
    for (0..count) |i| {
        const record = memorySample(@intCast(i));
        samples[(h.first + i) % legacy_capacity] = std.mem.asBytes(&record)[0..MemoryRecord.legacy_size].*;
    }
    try file.writePositionalAll(io, std.mem.sliceAsBytes(samples), @sizeOf(Memory.Header));
    return on.generation;
}

test "memory profile inspects wrapped v1 history and keeps the newest samples on the first v2 append" {
    if (!@import("os").supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(tmp.dir, &buf);
    const generation = try seedLegacy(path, legacy_capacity);
    const before = try memoryBytes(tmp.dir);
    defer testing.allocator.free(before);
    const old = try memory(io, path, testing.allocator, 5);
    defer testing.allocator.free(old.records);
    try testing.expectEqual(legacy_capacity, old.status.records);
    try testing.expectEqual(0, old.status.oldest_ms.?);
    try testing.expectEqual(legacy_capacity - 1, old.status.newest_ms.?);
    try testing.expectEqual(5, old.records.len);
    for (old.records, legacy_capacity - 5..) |r, i| try testing.expectEqual(memorySample(@intCast(i)), r);
    const inspected = try memoryBytes(tmp.dir);
    defer testing.allocator.free(inspected);
    try testing.expectEqualSlices(u8, before, inspected);
    try appendMemory(io, path, generation, &.{}, 2);
    try testing.expectEqual(legacy_capacity, (try memory(io, path, testing.allocator, 0)).status.records);
    var missing = memorySample(legacy_capacity);
    missing.host = .{};
    try appendMemory(io, path, generation, &.{ missing, memorySample(legacy_capacity + 1) }, 4);
    const capacity: comptime_int = (min_bytes - @sizeOf(Memory.Header)) / @sizeOf(MemoryRecord);
    const removed = legacy_capacity + 2 - capacity;
    const all = try memory(io, path, testing.allocator, legacy_capacity);
    defer testing.allocator.free(all.records);
    try testing.expectEqual(capacity, all.records.len);
    try testing.expectEqual(removed, all.status.oldest_ms.?);
    try testing.expectEqual(legacy_capacity + 1, all.status.newest_ms.?);
    try testing.expectEqual(removed + 3, all.status.evicted);
    try testing.expectEqual(13, all.status.dropped);
    try testing.expectEqual(Host.mixed, all.status.host);
    for (all.records, removed..) |r, i| try testing.expectEqual(if (i == legacy_capacity) missing else memorySample(@intCast(i)), r);
    const upgraded = try memoryBytes(tmp.dir);
    defer testing.allocator.free(upgraded);
    try testing.expectEqualStrings("RUImem02", upgraded[0..8]);
    try testing.expect(upgraded.len <= min_bytes);
    try appendMemory(io, path, generation, &.{memorySample(legacy_capacity + 2)}, 0);
    _ = try testConfigure(io, path, .disable);
    const retained = try memory(io, path, testing.allocator, 0);
    try testing.expect(!retained.status.enabled);
    try testing.expectEqual(removed + 4, retained.status.evicted);
    try testing.expectEqual(legacy_capacity + 2, retained.status.newest_ms.?);
}

test "memory profile failed migration leaves v1 intact for retry and rejects invalid phase tags" {
    if (!@import("os").supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(tmp.dir, &buf);
    const generation = try seedLegacy(path, 3);
    const before = try memoryBytes(tmp.dir);
    defer testing.allocator.free(before);
    const batch = [_]MemoryRecord{memorySample(3)};
    for ([_]@TypeOf(test_fault){ .reserve, .payload, .finalize }) |cut| {
        test_fault = cut;
        defer test_fault = .none;
        try testing.expectError(error.InputOutput, appendMemory(io, path, generation, &batch, 1));
    }
    var vtable = io.vtable.*;
    vtable.dirRename = struct {
        fn refuse(_: ?*anyopaque, _: Io.Dir, _: []const u8, _: Io.Dir, _: []const u8) Io.Dir.RenameError!void {
            return error.NoSpaceLeft;
        }
    }.refuse;
    var broken = io;
    broken.vtable = &vtable;
    try testing.expectError(error.NoSpaceLeft, appendMemory(broken, path, generation, &batch, 1));
    const after = try memoryBytes(tmp.dir);
    defer testing.allocator.free(after);
    try testing.expectEqualSlices(u8, before, after);
    const file = try tmp.dir.openFile(io, memory_file, .{ .mode = .write_only });
    defer file.close(io);
    const offset = @sizeOf(Memory.Header) + MemoryRecord.legacy_size + @offsetOf(MemoryRecord, "phase");
    try file.writePositionalAll(io, &@as([8]u8, @splat(0xff)), offset);
    try testing.expectError(error.InvalidProfile, memory(io, path, testing.allocator, 3));
    try testing.expectError(error.InvalidProfile, appendMemory(io, path, generation, &batch, 1));
    try file.writePositionalAll(io, before[offset..][0..8], offset);
    try appendMemory(io, path, generation, &batch, 1);
    const retry = try memory(io, path, testing.allocator, 4);
    defer testing.allocator.free(retry.records);
    try testing.expectEqualSlices(MemoryRecord, &.{ memorySample(0), memorySample(1), memorySample(2), memorySample(3) }, retry.records);
    try testing.expectEqual(3, retry.status.evicted);
    try testing.expectEqual(8, retry.status.dropped);
}

test "memory profile rechecks consent and concurrent appends before replacing v1" {
    if (!@import("os").supported) return error.SkipZigTest;
    const io = testing.io;
    const Race = struct {
        threadlocal var target: Io.File.INode = undefined;
        threadlocal var pending: ?[]const u8 = null;
        threadlocal var disable: bool = undefined;

        fn beforeLock(userdata: ?*anyopaque, file: Io.File, lock: Io.File.Lock) Io.File.LockError!bool {
            if (pending) |path| {
                if (lock == .exclusive and (file.stat(testing.io) catch unreachable).inode == target) {
                    pending = null;
                    if (disable) {
                        _ = testConfigure(testing.io, path, .disable) catch unreachable;
                        _ = testConfigure(testing.io, path, .memory) catch unreachable;
                    } else {
                        const timing = status(testing.io, path) catch unreachable;
                        appendMemory(testing.io, path, timing.generation, &.{memorySample(1)}, 0) catch unreachable;
                    }
                }
            }
            return testing.io.vtable.fileTryLock(userdata, file, lock);
        }
    };
    var vtable = io.vtable.*;
    vtable.fileTryLock = Race.beforeLock;
    var racing = io;
    racing.vtable = &vtable;
    for ([_]bool{ true, false }) |disable| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const path = try testPath(tmp.dir, &buf);
        const generation = try seedLegacy(path, 1);
        Race.target = (try tmp.dir.statFile(io, ".rui-profile/profile.bin", .{})).inode;
        Race.pending = path;
        defer Race.pending = null;
        Race.disable = disable;
        const result = appendMemory(racing, path, generation, &.{memorySample(2)}, 0);
        if (disable) try testing.expectError(error.ProfileChanged, result) else try result;
        const view = try memory(io, path, testing.allocator, 3);
        defer testing.allocator.free(view.records);
        const expected = [_]MemoryRecord{ memorySample(0), memorySample(1), memorySample(2) };
        try testing.expectEqualSlices(MemoryRecord, if (disable) expected[0..1] else &expected, view.records);
    }
}

test "memory profile stays bounded independently and old timing writers invalidate prior consent" {
    if (!@import("os").supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(tmp.dir, &buf);
    _ = try testConfigure(io, path, .{ .enable = min_bytes });
    try testing.expect(!(try memory(io, path, testing.allocator, 1)).status.enabled);
    const on = try testConfigure(io, path, .memory);
    const n = (Memory.Header{ .limit = min_bytes }).capacity();
    const batch = try testing.allocator.alloc(MemoryRecord, n + 1);
    defer testing.allocator.free(batch);
    @memset(batch, .{ .unix_ms = 1, .participant = 2, .phase = .paint, .trigger_ns = 3, .events = 4, .terminal = .{}, .attempt = 0, .host = .{} });
    batch[n].unix_ms = 7;
    try appendMemory(io, path, on.generation, batch, 2);
    try append(io, path, on.generation, &.{sample}, 0);
    const stored = try memory(io, path, testing.allocator, 1);
    defer testing.allocator.free(stored.records);
    try testing.expectEqual(7, stored.records[0].unix_ms);
    try testing.expectEqual(n, stored.status.records);
    try testing.expectEqual(1, stored.status.evicted);
    try testing.expectEqual(2, stored.status.dropped);
    try testing.expectEqual(1, (try status(io, path)).records);
    const off = try testConfigure(io, path, .disable);
    try testing.expectError(error.ProfileChanged, appendMemory(io, path, on.generation, batch, 0));
    const retained = try memory(io, path, testing.allocator, 0);
    try testing.expect(!retained.status.enabled);
    try testing.expectEqual(n, retained.status.records);
    _ = try testConfigure(io, path, .{ .enable = null });
    try testing.expect(!(try memory(io, path, testing.allocator, 0)).status.enabled);
    const again = try testConfigure(io, path, .memory);
    try testing.expect(off.generation != again.generation);
    {
        const file = try open(io, path, .write);
        defer file.close(io);
        var old = try Timing.Header.load(io, file);
        old.generation +%= 1;
        old.enabled = 0;
        try old.commit(io, file);
    }
    _ = try testConfigure(io, path, .{ .enable = null });
    const stale = try memory(io, path, testing.allocator, 0);
    try testing.expect(!stale.status.enabled);
    try testing.expectEqual(0, stale.status.records);
    _ = try testConfigure(io, path, .memory);
    const cleared = try testConfigure(io, path, .clear);
    const empty = try memory(io, path, testing.allocator, 0);
    try testing.expect(empty.status.enabled);
    try testing.expectEqual(0, empty.status.records);
    try testing.expectEqual(cleared.generation, empty.status.generation);
}

fn seedHistory(path: []const u8) !void {
    const on = try testConfigure(testing.io, path, .memory);
    try append(testing.io, path, on.generation, &.{sample}, 0);
    try appendMemory(testing.io, path, on.generation, &.{.{ .unix_ms = 2, .participant = 5, .phase = .paint, .trigger_ns = 3, .events = 1, .terminal = .{}, .attempt = 0, .host = .{} }}, 0);
}

test "profile configuration clears only existing private history even when timings are missing" {
    if (!@import("os").supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(tmp.dir, &buf);
    _ = try testConfigure(io, path, .clear);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".rui-profile", .{}));
    try seedHistory(path);
    try tmp.dir.deleteFile(io, ".rui-profile/profile.bin");
    const side = try tmp.dir.openFile(io, ".rui-profile/memory.bin", .{ .mode = .read_write });
    defer side.close(io);
    try side.setPermissions(io, .fromMode(0o640));
    try testing.expectError(error.InsecureCredentialFile, testConfigure(io, path, .clear));
    try side.setPermissions(io, .fromMode(0o600));
    try testing.expectEqual(1, (try Memory.Header.load(io, side)).count);
    _ = try testConfigure(io, path, .clear);
    try testing.expectEqual(0, (try Memory.Header.load(io, side)).count);
    try testing.expectEqual(@sizeOf(Memory.Header), (try side.stat(io)).size);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".rui-profile/profile.bin", .{}));
}

test "profile configuration refuses an orphan clear overtaken by memory enable" {
    if (!@import("os").supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(tmp.dir, &buf);
    _ = try testConfigure(io, path, .memory);
    try tmp.dir.deleteFile(io, ".rui-profile/profile.bin");
    const Enable = struct {
        threadlocal var pending: ?[]const u8 = null;

        fn beforeLock(userdata: ?*anyopaque, file: Io.File, lock: Io.File.Lock) Io.File.LockError!bool {
            if (pending) |target| {
                pending = null;
                seedHistory(target) catch unreachable;
            }
            return testing.io.vtable.fileTryLock(userdata, file, lock);
        }
    };
    Enable.pending = path;
    defer Enable.pending = null;
    var vtable = io.vtable.*;
    vtable.fileTryLock = Enable.beforeLock;
    var racing = io;
    racing.vtable = &vtable;
    var changes: Changes = .{};
    const result = configure(racing, path, .clear, &changes);
    const timing = try status(io, path);
    const side = (try memory(io, path, testing.allocator, 0)).status;
    try testing.expect(timing.enabled and side.enabled);
    try testing.expectEqual(1, timing.records);
    try testing.expectEqual(1, side.records);
    try testing.expectError(error.ProfileBusy, result);
    try testing.expect(changes.unchanged());
    try testing.expect((try testConfigure(io, path, .clear)).enabled);
    try testing.expect((try memory(io, path, testing.allocator, 0)).status.enabled);
}

const ConfigFault = struct {
    const Cut = enum { before_commit, partial_commit, after_commit, before_trim, after_trim };
    threadlocal var target: Io.File.INode = undefined;
    threadlocal var cut: ?Cut = null;

    fn interrupt(file: Io.File, where: Cut) !void {
        if (cut != where or (file.stat(testing.io) catch unreachable).inode != target) return;
        cut = null;
        return error.InputOutput;
    }

    fn write(userdata: ?*anyopaque, file: Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) Io.File.WritePositionalError!usize {
        if (cut == .partial_commit and (file.stat(testing.io) catch unreachable).inode == target) {
            cut = .before_commit;
            return testing.io.vtable.fileWritePositional(userdata, file, header, &.{data[0][0..@offsetOf(Timing.Header, "checksum")]}, splat, offset);
        }
        try interrupt(file, .before_commit);
        const n = try testing.io.vtable.fileWritePositional(userdata, file, header, data, splat, offset);
        try interrupt(file, .after_commit);
        return n;
    }

    fn failReadback(userdata: ?*anyopaque, file: Io.File, data: []const []u8, offset: u64) Io.File.ReadPositionalError!usize {
        if (cut == null and (file.stat(testing.io) catch unreachable).inode == target) return error.InputOutput;
        return testing.io.vtable.fileReadPositional(userdata, file, data, offset);
    }

    fn trim(userdata: ?*anyopaque, file: Io.File, size: u64) Io.File.SetLengthError!void {
        try interrupt(file, .before_trim);
        try testing.io.vtable.fileSetLength(userdata, file, size);
        try interrupt(file, .after_trim);
    }
};

fn retryConfiguration(action: Action, ring: enum { timings, memory }, cut: ConfigFault.Cut) !void {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(tmp.dir, &buf);
    const trimming = cut == .before_trim or cut == .after_trim;
    const seeded = !trimming or action == .clear;
    if (seeded) try seedHistory(path) else _ = try testConfigure(io, path, .memory);
    if (action == .memory or action == .enable or action == .timings) _ = try testConfigure(io, path, .disable);
    var vtable = io.vtable.*;
    vtable.fileWritePositional = ConfigFault.write;
    vtable.fileSetLength = ConfigFault.trim;
    const target = if (ring == .memory) ".rui-profile/memory.bin" else ".rui-profile/profile.bin";
    ConfigFault.target = (try tmp.dir.statFile(io, target, .{})).inode;
    ConfigFault.cut = cut;
    var broken = io;
    broken.vtable = &vtable;
    var changes: Changes = .{};
    try testing.expectError(error.InputOutput, configure(broken, path, action, &changes));
    const before = (try memory(io, path, testing.allocator, 0)).status;
    const current = try status(io, path);
    const both = trimming or (cut == .after_commit and (ring == .timings or action == .disable));
    const off = action == .disable and ring == .memory;
    try testing.expectEqual(Changes{
        .timings = if (trimming and ring == .timings) .cleanup_uncertain else if (both or off) .committed else .unchanged,
        .memory = if (trimming and ring == .memory) .cleanup_uncertain else if (both) .committed else .unchanged,
    }, changes);
    try testing.expectEqual(@as(u64, @intFromBool(seeded and !(action == .clear and both))), before.records);
    try testing.expectEqual(before.records, current.records);
    if (before.records != 0) {
        const timings = try read(io, path, testing.allocator, 1);
        defer testing.allocator.free(timings.records);
        const samples = try memory(io, path, testing.allocator, 1);
        defer testing.allocator.free(samples.records);
        try testing.expectEqual(1, timings.records[0].unix_ms);
        try testing.expectEqual(2, samples.records[0].unix_ms);
    }
    if (off) try testing.expect(!current.enabled and !before.enabled);
    if (action == .clear) try testing.expect(current.enabled and before.enabled);
    const timing = try testConfigure(io, path, action);
    const retained = try memory(io, path, testing.allocator, 1);
    defer testing.allocator.free(retained.records);
    try testing.expectEqual(action != .disable, timing.enabled);
    try testing.expectEqual(action == .memory or action == .clear, retained.status.enabled);
    try testing.expectEqual(@as(u64, @intFromBool(seeded and action != .clear)), timing.records);
    try testing.expectEqual(timing.records, retained.records.len);
    if (timing.records != 0) try testing.expectEqual(2, retained.records[0].unix_ms);
    if (action == .clear) try testing.expectEqual(@sizeOf(Timing.Header), (try tmp.dir.statFile(io, target, .{})).size);
}

test "profile configuration retries preserve both histories and disabled consent across mode changes" {
    if (!@import("os").supported) return error.SkipZigTest;
    for ([_]Action{ .memory, .{ .enable = null }, .timings }) |action| {
        for (std.meta.tags(ConfigFault.Cut)) |cut| {
            try retryConfiguration(action, .timings, cut);
            try retryConfiguration(action, .memory, cut);
        }
    }
}

test "profile configuration preserves both histories when disable fails on either ring" {
    if (!@import("os").supported) return error.SkipZigTest;
    for (std.meta.tags(ConfigFault.Cut)) |cut| {
        try retryConfiguration(.disable, .memory, cut);
        try retryConfiguration(.disable, .timings, cut);
    }
}

test "profile configuration retries preserve enabled modes across a failed clear" {
    if (!@import("os").supported) return error.SkipZigTest;
    for (std.meta.tags(ConfigFault.Cut)) |cut| {
        try retryConfiguration(.clear, .timings, cut);
        try retryConfiguration(.clear, .memory, cut);
    }
}

test "profile configuration reports a committed peer when a failed timing write cannot be verified" {
    if (!@import("os").supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try testPath(tmp.dir, &buf);
    try seedHistory(path);
    var vtable = io.vtable.*;
    vtable.fileWritePositional = ConfigFault.write;
    vtable.fileReadPositional = ConfigFault.failReadback;
    ConfigFault.target = (try tmp.dir.statFile(io, ".rui-profile/profile.bin", .{})).inode;
    ConfigFault.cut = .after_commit;
    var broken = io;
    broken.vtable = &vtable;
    var changes: Changes = .{};
    try testing.expectError(error.InputOutput, configure(broken, path, .disable, &changes));
    try testing.expectEqual(Changes{ .timings = .uncertain, .memory = .committed }, changes);
    try testing.expect(!(try status(io, path)).enabled);
    try testing.expectEqual(1, (try memory(io, path, testing.allocator, 0)).status.records);
}
