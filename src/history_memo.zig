const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol.zig");
const named_scratch = @import("named_scratch.zig");
const codecs = @import("codecs.zig");
const replay_binding = @import("replay_binding.zig");
const Reserved = @import("os").reserved.Reserved;

pub const default_byte_limit: u64 = 1024 * 1024 * 1024;

pub const Hasher = std.hash.Wyhash;

pub const chunk_bytes = 16 * 1024;

pub fn newHasher() Hasher {
    return .init(0);
}

pub const Key = struct {
    session: protocol.Bounded(protocol.max_session_bytes),
    wire: replay_binding.Wire,
    codec: protocol.Codec,
    model: protocol.Bounded(protocol.max_model_bytes),
    anchor: ?u64,

    pub fn binding(self: *const Key) replay_binding.Binding {
        return .{ .wire = self.wire, .model = self.model.slice() };
    }

    pub fn eql(self: *const Key, other: *const Key) bool {
        return self.session.eql(other.session.slice()) and
            self.binding().eql(other.binding()) and
            self.codec == other.codec and
            self.anchor == other.anchor;
    }
};

pub const View = struct {
    floor: u64,
    first_message: u64,
    base: u64,
    tool_set: u64,
    frontier: u64,
};

pub const Memo = struct {
    key: Key,
    admission_position: u64,
    history_position: u64,
    view: View,
    carry: codecs.Carry,
    length: u64,
    digest: u64,

    pub fn serves(self: *const Memo, key: *const Key, admission: u64) bool {
        return self.key.eql(key) and self.admission_position <= admission;
    }

    pub fn identical(self: *const Memo, other: *const Memo) bool {
        return self.key.eql(&other.key) and
            self.admission_position == other.admission_position and
            self.history_position == other.history_position and
            std.meta.eql(self.view, other.view) and
            std.meta.eql(self.carry, other.carry) and
            self.length == other.length and
            self.digest == other.digest;
    }
};

pub const Prefix = struct {
    memo: Memo,
    hasher: Hasher,
};

pub const Write = struct {
    slot: u32,
    file: std.Io.File,
    memo: Memo,
    span_start: u64,
    written: u64,
    peak: u64,
    hasher: Hasher,

    pub fn done(self: *const Write) bool {
        return self.written == self.memo.length;
    }
};

pub const Resume = struct {
    written: u64,
    hasher: Hasher,

    const fresh: Resume = .{ .written = 0, .hasher = newHasher() };

    pub fn from(held: ?*const Memo, prefix: ?*const Prefix) Resume {
        const copied = prefix orelse return .fresh;
        const current = held orelse return .fresh;
        if (!current.identical(&copied.memo) or copied.memo.length == 0) return .fresh;
        return .{ .written = copied.memo.length, .hasher = copied.hasher };
    }

    pub fn onDisk(self: Resume, length: u64) Resume {
        return if (length == self.written) self else .fresh;
    }
};

pub const Table = struct {
    pub const Entry = struct {
        memo: ?Memo = null,
        file_bytes: u64 = 0,
        last_use_s: u32 = 0,
        place: Place = .free,
        links: Links = .{},
    };

    pub const Place = enum(u8) { free = 0, held, stranded, writing };

    pub const Links = struct {
        prev: ?u32 = null,
        next: ?u32 = null,
    };

    pub const List = struct {
        head: ?u32 = null,
        tail: ?u32 = null,
    };

    const SessionContext = struct {
        entries: []const Entry,

        pub fn hash(self: SessionContext, slot: u32) u64 {
            return Hasher.hash(0, self.entries[slot].memo.?.key.session.slice());
        }

        pub fn eql(_: SessionContext, a: u32, b: u32) bool {
            return a == b;
        }
    };

    const SessionAdapter = struct {
        table: *Table,

        pub fn hash(_: SessionAdapter, session: []const u8) u64 {
            return Hasher.hash(0, session);
        }

        pub fn eql(self: SessionAdapter, session: []const u8, slot: u32) bool {
            const same = self.table.entries()[slot].memo.?.key.session.eql(session);
            if (builtin.is_test) {
                if (same) self.table.touches += 1;
            }
            return same;
        }
    };

    region: Reserved(Entry) = .empty,
    byte_limit: u64 = default_byte_limit,
    now_s: u32 = 0,
    refresh_s: u32 = 0,
    scratch_path: []const u8 = "",
    bytes: u64 = 0,
    lru: List = .{},
    stranded: List = .{},
    writing: List = .{},
    free: List = .{},
    index: std.HashMapUnmanaged(u32, void, SessionContext, std.hash_map.default_max_load_percentage) = .{},
    touches: if (builtin.is_test) u64 else void = if (builtin.is_test) 0 else {},

    pub fn reserve(calls: usize, scratch_path: []const u8) !Table {
        return .{ .region = try .reserve(calls), .scratch_path = scratch_path };
    }

    pub fn of(given: []Entry, scratch_path: []const u8) Table {
        var table: Table = .{ .region = .fixed(given), .scratch_path = scratch_path };
        table.admit(0);
        return table;
    }

    pub fn grow(self: *Table, count: usize) !void {
        const old = self.entries().len;
        try self.region.grow(count);
        self.admit(old);
    }

    pub fn entries(self: *const Table) []Entry {
        return self.region.usable();
    }

    fn admit(self: *Table, from: usize) void {
        for (self.entries()[from..], from..) |*entry, slot| {
            entry.* = .{};
            self.attach(.free, @intCast(slot));
        }
    }

    pub fn sessionSlot(self: *Table, session: []const u8) ?u32 {
        return self.index.getKeyAdapted(session, SessionAdapter{ .table = self });
    }

    pub fn held(self: *Table, session: []const u8) ?Memo {
        const slot = self.sessionSlot(session) orelse return null;
        return self.entries()[slot].memo.?;
    }

    pub fn open(self: *Table, io: std.Io, memo: *const Memo) ?std.Io.File {
        const slot = self.slotOf(memo) orelse return null;
        var path_buffer: [path_capacity]u8 = undefined;
        const path = self.filePath(&path_buffer, slot) catch return self.drop(io, slot);
        const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return self.drop(io, slot);
        const length = file.length(io) catch {
            file.close(io);
            return self.drop(io, slot);
        };
        if (length != memo.length) {
            file.close(io);
            return self.drop(io, slot);
        }
        self.entries()[slot].last_use_s = self.now_s;
        self.park(.held, slot);
        return file;
    }

    pub fn forget(self: *Table, io: std.Io, memo: *const Memo) void {
        if (self.slotOf(memo)) |slot| _ = self.drop(io, slot);
    }

    const Space = struct { available: u64, memory: bool };
    const protection_s = 120;
    const store_reserve = 1024 * 1024 * 1024;
    const max_disk_bytes = 16 * store_reserve;

    extern "c" fn rui_scratch_space(path: [*:0]const u8, available: *u64, memory: *c_int) c_int;

    fn space(self: *const Table) ?Space {
        var buffer: [path_capacity]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buffer, "{s}", .{self.scratch_path}, 0) catch return null;
        var available: u64 = undefined;
        var memory: c_int = undefined;
        if (rui_scratch_space(path, &available, &memory) != 0) return null;
        return .{ .available = available, .memory = memory != 0 };
    }

    fn refresh(self: *Table, observed: ?Space) void {
        const disk = observed orelse {
            self.byte_limit = @min(self.byte_limit, self.bytes);
            return;
        };
        // Available space already excludes our files. Charging them again would shrink the budget as it fills.
        const capacity = disk.available +| self.bytes;
        const ceiling = if (disk.memory) default_byte_limit else max_disk_bytes;
        self.byte_limit = @min(capacity -| store_reserve, ceiling, @max(default_byte_limit, capacity / 4));
    }

    fn trim(self: *Table, io: std.Io) void {
        // A sudden loss of space must not turn one dispatch pass into thousands of unlinks.
        for (0..16) |_| {
            if (self.bytes <= self.byte_limit) break;
            _ = self.drop(io, self.lru.head orelse break);
        }
    }

    pub fn maintain(self: *Table, io: std.Io, now_ns: u64) void {
        self.now_s = @intCast(now_ns / std.time.ns_per_s);
        if (self.now_s >= self.refresh_s) {
            self.refresh_s = self.now_s +| 10;
            self.refresh(self.space());
        }
        if (self.bytes > self.byte_limit) self.trim(io);
    }

    fn victim(self: *Table, incumbent: bool) ?u32 {
        const oldest = self.lru.head orelse return null;
        if (!incumbent and self.now_s -| self.entries()[oldest].last_use_s < protection_s) return null;
        return oldest;
    }

    pub fn begin(self: *Table, io: std.Io, next: Memo, span_start: u64, prefix: ?*const Prefix) ?Write {
        self.sweepStranded(io);
        const current = self.sessionSlot(next.key.session.slice());
        const held_memo: ?*const Memo = if (current) |slot| &self.entries()[slot].memo.? else null;
        // Disk pressure can reclaim a copied prefix before this Preparation reaches begin.
        const resumed: Resume = .from(held_memo, prefix);
        if (self.entries().len == 0 or self.bytes > self.byte_limit) return null;
        if (next.length > self.byte_limit) {
            if (current) |stale| _ = self.drop(io, stale);
            return null;
        }
        if (current == null and self.bytes > self.byte_limit - next.length and self.victim(false) == null) return null;
        const slot = current orelse self.free.head orelse self.stranded.head orelse self.added() orelse self.victim(false) orelse return null;
        self.unhold(slot);
        self.park(.writing, slot);
        const old = self.entries()[slot].file_bytes;
        const peak = @max(old, next.length);
        while (self.bytes - old + peak > self.byte_limit) {
            const evicted = self.victim(current != null) orelse {
                _ = self.drop(io, slot);
                return null;
            };
            _ = self.drop(io, evicted);
            if (self.entries()[evicted].file_bytes != 0) {
                _ = self.drop(io, slot);
                return null;
            }
        }
        self.bytes = self.bytes - old + peak;
        self.entries()[slot].file_bytes = peak;
        var write: Write = .{
            .slot = slot,
            .file = undefined,
            .memo = next,
            .span_start = span_start,
            .written = resumed.written,
            .peak = peak,
            .hasher = resumed.hasher,
        };
        write.file = self.openWrite(io, &write) catch {
            _ = self.drop(io, slot);
            return null;
        };
        return write;
    }

    pub fn writeChunk(_: *const Table, io: std.Io, write: *Write, request: std.Io.File, limit: usize, window: []u8) !usize {
        const count: usize = @intCast(@min(write.memo.length - write.written, limit, window.len));
        if (try request.readPositionalAll(io, window[0..count], write.span_start + write.written) != count) return error.EndOfStream;
        try appendChunk(io, write, window[0..count]);
        return count;
    }

    pub fn appendChunk(io: std.Io, write: *Write, bytes: []const u8) !void {
        std.debug.assert(bytes.len <= write.memo.length - write.written);
        write.hasher.update(bytes);
        try write.file.writePositionalAll(io, bytes, write.written);
        write.written += bytes.len;
    }

    pub fn commit(self: *Table, io: std.Io, write: *Write) void {
        std.debug.assert(write.done());
        write.file.close(io);
        const slot = write.slot;
        std.debug.assert(self.entries()[slot].place == .writing and self.entries()[slot].memo == null);
        const ctx: SessionContext = .{ .entries = self.entries() };
        self.index.ensureUnusedCapacityContext(std.heap.c_allocator, 1, ctx) catch {
            _ = self.drop(io, slot);
            return;
        };
        self.bytes -= write.peak - write.memo.length;
        const entry = &self.entries()[slot];
        entry.file_bytes = write.memo.length;
        entry.last_use_s = self.now_s;
        entry.memo = write.memo;
        entry.memo.?.digest = write.hasher.final();
        self.park(.held, slot);
        self.index.putAssumeCapacityContext(slot, {}, ctx);
    }

    pub fn abandon(self: *Table, io: std.Io, write: *Write) void {
        write.file.close(io);
        _ = self.drop(io, write.slot);
    }

    pub fn deinit(self: *Table, io: std.Io) void {
        while (self.writing.head) |slot| _ = self.drop(io, slot);
        while (self.lru.head) |slot| _ = self.drop(io, slot);
        self.sweepStranded(io);
        self.index.deinit(std.heap.c_allocator);
        self.region.release();
        self.* = .{};
    }

    const path_capacity = protocol.max_store_bytes + 64;
    const growth_step = 64;

    fn added(self: *Table) ?u32 {
        const len = self.entries().len;
        if (len == self.region.capacity()) return null;
        self.grow(@min(len + growth_step, self.region.capacity())) catch return null;
        return self.free.head;
    }

    fn slotOf(self: *Table, memo: *const Memo) ?u32 {
        const slot = self.sessionSlot(memo.key.session.slice()) orelse return null;
        return if (self.entries()[slot].memo.?.identical(memo)) slot else null;
    }

    fn sweepStranded(self: *Table, io: std.Io) void {
        const last = self.stranded.tail orelse return;
        var cursor = self.stranded.head;
        while (cursor) |slot| {
            const next = self.entries()[slot].links.next;
            _ = self.drop(io, slot);
            if (slot == last) break;
            cursor = next;
        }
    }

    fn unhold(self: *Table, slot: u32) void {
        if (self.entries()[slot].place == .held) {
            const ctx: SessionContext = .{ .entries = self.entries() };
            std.debug.assert(self.index.removeContext(slot, ctx));
        }
        self.entries()[slot].memo = null;
    }

    fn park(self: *Table, place: Place, slot: u32) void {
        self.detach(slot);
        self.attach(place, slot);
    }

    fn attach(self: *Table, place: Place, slot: u32) void {
        const list = self.listOf(place);
        const entry = &self.entries()[slot];
        entry.place = place;
        entry.links = .{ .prev = list.tail, .next = null };
        if (list.tail) |tail| self.entries()[tail].links.next = slot else list.head = slot;
        list.tail = slot;
    }

    fn detach(self: *Table, slot: u32) void {
        const entry = &self.entries()[slot];
        const list = self.listOf(entry.place);
        if (entry.links.prev) |prev| self.entries()[prev].links.next = entry.links.next else list.head = entry.links.next;
        if (entry.links.next) |next| self.entries()[next].links.prev = entry.links.prev else list.tail = entry.links.prev;
        entry.links = .{};
    }

    fn listOf(self: *Table, place: Place) *List {
        return switch (place) {
            .free => &self.free,
            .held => &self.lru,
            .stranded => &self.stranded,
            .writing => &self.writing,
        };
    }

    fn filePath(self: *const Table, buffer: []u8, slot: u32) ![]const u8 {
        var name_buffer: [64]u8 = undefined;
        const name = try named_scratch.NumericName.@"history-memo".format(&name_buffer, @as(u64, slot) + 1, 1);
        return std.fmt.bufPrint(buffer, "{s}/{s}", .{ self.scratch_path, name });
    }

    fn openWrite(self: *Table, io: std.Io, write: *Write) !std.Io.File {
        var path_buffer: [path_capacity]u8 = undefined;
        const file = try std.Io.Dir.cwd().createFile(io, try self.filePath(&path_buffer, write.slot), .{
            .truncate = false,
            .exclusive = false,
            .permissions = .fromMode(0o600),
        });
        errdefer file.close(io);
        if (write.written != 0) {
            const kept = Resume.onDisk(.{ .written = write.written, .hasher = write.hasher }, try file.length(io));
            write.written = kept.written;
            write.hasher = kept.hasher;
        }
        try file.setLength(io, write.written);
        return file;
    }

    fn drop(self: *Table, io: std.Io, slot: u32) ?std.Io.File {
        self.unhold(slot);
        const entry = &self.entries()[slot];
        if (entry.file_bytes != 0) {
            var path_buffer: [path_capacity]u8 = undefined;
            const file_path = self.filePath(&path_buffer, slot) catch {
                self.park(.stranded, slot);
                return null;
            };
            std.Io.Dir.cwd().deleteFile(io, file_path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => {
                    self.park(.stranded, slot);
                    return null;
                },
            };
            self.bytes -= entry.file_bytes;
            entry.file_bytes = 0;
        }
        self.park(.free, slot);
        return null;
    }
};

fn testMemo(session: []const u8, model: []const u8, anchor: ?u64, admission_position: u64, length: u64) !Memo {
    var key: Key = .{ .session = .{}, .wire = .{ .connection = @import("connection.zig").Name.parse("openai").?, .dialect = .openai_responses }, .codec = .@"openai-responses/2", .model = .{}, .anchor = anchor };
    try key.session.set(session);
    try key.model.set(model);
    return .{
        .key = key,
        .admission_position = admission_position,
        .history_position = admission_position - 1,
        .view = .{ .floor = 0, .first_message = 0, .base = 0, .tool_set = 1, .frontier = 0 },
        .carry = codecs.initialCarry(.@"openai-responses/2", null),
        .length = length,
        .digest = 0,
    };
}

test "a memo serves only the same Session, codec, model and anchor with a containing view" {
    const memo = try testMemo("abc123", "model-a", 7, 20, 1);
    var key = memo.key;
    try std.testing.expect(memo.serves(&key, 20));
    try std.testing.expect(memo.serves(&key, 21));
    try std.testing.expect(!memo.serves(&key, 19));
    key.anchor = 9;
    try std.testing.expect(!memo.serves(&key, 30));
    key.anchor = null;
    try std.testing.expect(!memo.serves(&key, 30));
    key = memo.key;
    try key.model.set("model-b");
    try std.testing.expect(!memo.serves(&key, 30));
    key = memo.key;
    key.wire.dialect = .anthropic_messages;
    try std.testing.expect(!memo.serves(&key, 30));
    key = memo.key;
    key.codec = .@"openai-responses/1";
    try std.testing.expect(!memo.serves(&key, 30));
    key = memo.key;
    key.wire.connection = @import("connection.zig").Name.parse("codex").?;
    try std.testing.expect(!memo.serves(&key, 30));
    key = memo.key;
    try key.session.set("abc124");
    try std.testing.expect(!memo.serves(&key, 30));
}

test "a span resumes only the exact memo it copied, with that memo's hasher" {
    const copied = try testMemo("abc123", "model-a", null, 20, 9);
    var hashed = newHasher();
    hashed.update("copied");
    const prefix: Prefix = .{ .memo = copied, .hasher = hashed };
    var empty_prefix = prefix;
    empty_prefix.memo.length = 0;
    var changed: [4]Memo = @splat(copied);
    changed[0].admission_position = 21;
    changed[1].digest = 1;
    try changed[2].key.model.set("model-b");
    changed[3].key.anchor = 3;
    const Row = struct { held: ?*const Memo, prefix: ?*const Prefix, written: u64 };
    const rows = [_]Row{
        .{ .held = &copied, .prefix = &prefix, .written = 9 },
        .{ .held = &copied, .prefix = null, .written = 0 },
        .{ .held = null, .prefix = &prefix, .written = 0 },
        .{ .held = null, .prefix = null, .written = 0 },
        .{ .held = &empty_prefix.memo, .prefix = &empty_prefix, .written = 0 },
        .{ .held = &changed[0], .prefix = &prefix, .written = 0 },
        .{ .held = &changed[1], .prefix = &prefix, .written = 0 },
        .{ .held = &changed[2], .prefix = &prefix, .written = 0 },
        .{ .held = &changed[3], .prefix = &prefix, .written = 0 },
    };
    for (rows) |row| {
        var got = Resume.from(row.held, row.prefix);
        try std.testing.expectEqual(row.written, got.written);
        var want = if (row.written != 0) hashed else newHasher();
        try std.testing.expectEqual(want.final(), got.hasher.final());
    }
    const resumed = Resume.from(&copied, &prefix);
    for ([_]struct { u64, u64 }{ .{ 9, 9 }, .{ 0, 0 }, .{ 5, 0 }, .{ 12, 0 }, .{ 10, 0 } }) |row| {
        var kept = resumed.onDisk(row[0]);
        try std.testing.expectEqual(row[1], kept.written);
        var want = if (row[1] != 0) hashed else newHasher();
        try std.testing.expectEqual(want.final(), kept.hasher.final());
    }
}

fn testFileBytes(table: *Table, session: []const u8, buffer: []u8) ![]const u8 {
    const memo = table.held(session) orelse return error.TestUnexpectedResult;
    const file = table.open(std.testing.io, &memo) orelse return error.TestUnexpectedResult;
    defer file.close(std.testing.io);
    const bytes = buffer[0..try file.readPositionalAll(std.testing.io, buffer, 0)];
    try std.testing.expectEqual(Hasher.hash(0, bytes), memo.digest);
    return bytes;
}

fn testKeep(table: *Table, memo: Memo, request: std.Io.File, span_start: u64, prefix: ?*const Prefix) !void {
    var write = table.begin(std.testing.io, memo, span_start, prefix) orelse return;
    var window: [8]u8 = undefined;
    while (!write.done()) _ = table.writeChunk(std.testing.io, &write, request, 3, &window) catch |err| {
        table.abandon(std.testing.io, &write);
        return err;
    };
    table.commit(std.testing.io, &write);
}

test "a Session's slot, a free slot, a stranded slot, then the least recently committed memo are claimed in that order" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const request = try tmp.dir.createFile(std.testing.io, "request", .{ .read = true });
    defer request.close(std.testing.io);
    try request.writePositionalAll(std.testing.io, "aaaabbbbbbbbbb", 0);
    var entries: [3]Table.Entry = @splat(.{});
    var table = Table.of(&entries, root);
    table.byte_limit = 10;
    defer table.deinit(std.testing.io);

    try testKeep(&table, try testMemo("a", "m", null, 2, 4), request, 0, null);
    try testKeep(&table, try testMemo("b", "m", null, 2, 4), request, 4, null);
    try std.testing.expect(table.held("a") != null);
    try std.testing.expectEqual(@as(u64, 8), table.bytes);

    table.now_s += Table.protection_s;
    try testKeep(&table, try testMemo("c", "m", null, 2, 4), request, 8, null);
    try std.testing.expect(table.held("a") == null);
    try std.testing.expect(table.held("b") != null);
    try std.testing.expect(table.held("c") != null);
    try std.testing.expectEqual(@as(u64, 8), table.bytes);

    var pending = table.begin(std.testing.io, try testMemo("d", "m", null, 2, 4), 0, null).?;
    try std.testing.expect(table.held("b") == null);
    try std.testing.expectEqual(@as(u64, 8), table.bytes);
    table.abandon(std.testing.io, &pending);
    try std.testing.expect(table.held("d") == null);
    try std.testing.expectEqual(@as(u64, 4), table.bytes);

    const c = table.held("c").?;
    table.forget(std.testing.io, &c);
    try std.testing.expect(table.held("c") == null);
    try std.testing.expectEqual(@as(u64, 0), table.bytes);

    try testKeep(&table, try testMemo("e", "m", null, 2, 4), request, 0, null);
    try std.testing.expectEqual(@as(?u32, 1), table.sessionSlot("e"));
    try testKeep(&table, try testMemo("e", "m", null, 3, 4), request, 0, null);
    try std.testing.expectEqual(@as(?u32, 1), table.sessionSlot("e"));
    try std.testing.expectEqual(@as(u64, 4), table.bytes);

    try testKeep(&table, try testMemo("e", "m", null, 4, 11), request, 0, null);
    try std.testing.expect(table.held("e") == null);
    try std.testing.expectEqual(@as(u64, 0), table.bytes);
}

test "a new memo claims a stranded slot before the least recent memo, and skips when every slot is writing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const request = try tmp.dir.createFile(std.testing.io, "request", .{ .read = true });
    defer request.close(std.testing.io);
    try request.writePositionalAll(std.testing.io, "aaaabbbbcc", 0);
    var entries: [2]Table.Entry = @splat(.{});
    var table = Table.of(&entries, root);
    table.byte_limit = 10;
    defer table.deinit(std.testing.io);
    try testKeep(&table, try testMemo("a", "m", null, 2, 4), request, 0, null);
    try testKeep(&table, try testMemo("b", "m", null, 2, 4), request, 4, null);
    const memo = table.held("a").?;
    var name_buffer: [64]u8 = undefined;
    const name = try named_scratch.NumericName.@"history-memo".format(&name_buffer, 1, 1);
    try tmp.dir.deleteFile(std.testing.io, name);
    try tmp.dir.createDir(std.testing.io, name, .fromMode(0o700));
    var inner_buffer: [96]u8 = undefined;
    const inner = try std.fmt.bufPrint(&inner_buffer, "{s}/x", .{name});
    (try tmp.dir.createFile(std.testing.io, inner, .{})).close(std.testing.io);
    try std.testing.expect(table.open(std.testing.io, &memo) == null);
    try std.testing.expectEqual(Table.Place.stranded, entries[0].place);
    try std.testing.expect(table.begin(std.testing.io, try testMemo("c", "m", null, 2, 2), 8, null) == null);
    try std.testing.expectEqual(Table.Place.stranded, entries[0].place);
    try std.testing.expect(table.held("b") != null);
    try tmp.dir.deleteFile(std.testing.io, inner);
    try tmp.dir.deleteDir(std.testing.io, name);

    var one: [1]Table.Entry = @splat(.{});
    var busy = Table.of(&one, root);
    defer busy.deinit(std.testing.io);
    var first = busy.begin(std.testing.io, try testMemo("d", "m", null, 2, 1), 0, null).?;
    try std.testing.expect(busy.begin(std.testing.io, try testMemo("e", "m", null, 2, 1), 0, null) == null);
    try std.testing.expectEqual(Table.Place.writing, one[first.slot].place);
    busy.abandon(std.testing.io, &first);
}

test "a Session lookup touches only the entry it finds" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const request = try tmp.dir.createFile(std.testing.io, "request", .{ .read = true });
    defer request.close(std.testing.io);
    try request.writePositionalAll(std.testing.io, "abc", 0);
    var entries: [3]Table.Entry = @splat(.{});
    var table = Table.of(&entries, root);
    defer table.deinit(std.testing.io);
    try testKeep(&table, try testMemo("a", "m", null, 2, 1), request, 0, null);
    try testKeep(&table, try testMemo("b", "m", null, 2, 1), request, 1, null);
    try testKeep(&table, try testMemo("c", "m", null, 2, 1), request, 2, null);

    table.touches = 0;
    try std.testing.expectEqual(@as(?u32, 1), table.sessionSlot("b"));
    try std.testing.expectEqual(@as(u64, 1), table.touches);
    table.touches = 0;
    try std.testing.expectEqual(@as(?u32, null), table.sessionSlot("zz"));
    try std.testing.expectEqual(@as(u64, 0), table.touches);
}

test "a write in progress keeps its slot while other Preparations begin, sweep and commit" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const request = try tmp.dir.createFile(std.testing.io, "request", .{ .read = true });
    defer request.close(std.testing.io);
    try request.writePositionalAll(std.testing.io, "abc", 0);
    var entries: [2]Table.Entry = @splat(.{});
    var table = Table.of(&entries, root);
    defer table.deinit(std.testing.io);
    var first = table.begin(std.testing.io, try testMemo("a", "m", null, 2, 1), 0, null).?;
    try testKeep(&table, try testMemo("b", "m", null, 2, 1), request, 1, null);
    table.now_s += Table.protection_s;
    var third = table.begin(std.testing.io, try testMemo("c", "m", null, 2, 1), 1, null).?;
    try std.testing.expect(third.slot != first.slot);
    try std.testing.expectEqual(@as(?u32, null), table.sessionSlot("b"));
    table.abandon(std.testing.io, &third);
    try std.testing.expectEqual(Table.Place.writing, table.entries()[first.slot].place);
    var window: [8]u8 = undefined;
    while (!first.done()) _ = try table.writeChunk(std.testing.io, &first, request, 3, &window);
    table.commit(std.testing.io, &first);
    try std.testing.expect(table.sessionSlot("a") != null);
}

test "memo slots grow past the first size and keep held Sessions findable" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const request = try tmp.dir.createFile(std.testing.io, "request", .{ .read = true });
    defer request.close(std.testing.io);
    try request.writePositionalAll(std.testing.io, "abcd", 0);
    var table = try Table.reserve(70, root);
    defer table.deinit(std.testing.io);
    try table.grow(2);
    try testKeep(&table, try testMemo("a", "m", null, 2, 1), request, 0, null);
    try testKeep(&table, try testMemo("b", "m", null, 2, 1), request, 1, null);
    try table.grow(70);
    for (0..68) |index| {
        var name_buffer: [16]u8 = undefined;
        const session = try std.fmt.bufPrint(&name_buffer, "s{d}", .{index});
        try testKeep(&table, try testMemo(session, "m", null, 2, 1), request, 2, null);
    }
    try std.testing.expect(table.held("a") != null);
    try std.testing.expect(table.held("b") != null);
    try std.testing.expect((table.sessionSlot("s67") orelse 0) >= 64);
    try std.testing.expectEqual(@as(u64, 70), table.bytes);
}

test "a Session's memo grows the table toward its capacity before it evicts another Session's memo" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const request = try tmp.dir.createFile(std.testing.io, "request", .{ .read = true });
    defer request.close(std.testing.io);
    try request.writePositionalAll(std.testing.io, "abcd", 0);
    var table = try Table.reserve(3, root);
    defer table.deinit(std.testing.io);
    try table.grow(1);
    for ([_][]const u8{ "a", "b", "c" }) |session| try testKeep(&table, try testMemo(session, "m", null, 2, 1), request, 0, null);
    try std.testing.expectEqual(@as(usize, 3), table.entries().len);
    for ([_][]const u8{ "a", "b", "c" }) |session| try std.testing.expect(table.held(session) != null);
    table.now_s += Table.protection_s;
    try testKeep(&table, try testMemo("d", "m", null, 2, 1), request, 0, null);
    try std.testing.expect(table.held("a") == null);
    for ([_][]const u8{ "b", "c", "d" }) |session| try std.testing.expect(table.held(session) != null);
}

test "an unconfirmed removal stays counted until a retry confirms it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const request = try tmp.dir.createFile(std.testing.io, "request", .{ .read = true });
    defer request.close(std.testing.io);
    try request.writePositionalAll(std.testing.io, "aaaabbbbbb", 0);
    var entries: [2]Table.Entry = @splat(.{});
    var table = Table.of(&entries, root);
    table.byte_limit = 10;
    defer table.deinit(std.testing.io);
    try testKeep(&table, try testMemo("a", "m", null, 2, 4), request, 0, null);
    const memo = table.held("a").?;
    var name_buffer: [64]u8 = undefined;
    const name = try named_scratch.NumericName.@"history-memo".format(&name_buffer, 1, 1);
    try tmp.dir.deleteFile(std.testing.io, name);
    try tmp.dir.createDir(std.testing.io, name, .fromMode(0o700));
    var inner_buffer: [96]u8 = undefined;
    const inner = try std.fmt.bufPrint(&inner_buffer, "{s}/x", .{name});
    (try tmp.dir.createFile(std.testing.io, inner, .{})).close(std.testing.io);
    try std.testing.expect(table.open(std.testing.io, &memo) == null);
    try std.testing.expect(table.held("a") == null);
    try std.testing.expectEqual(@as(u64, 4), table.bytes);
    try std.testing.expectEqual(@as(u64, 4), entries[0].file_bytes);
    try testKeep(&table, try testMemo("b", "m", null, 2, 7), request, 0, null);
    try std.testing.expect(table.held("b") == null);
    try std.testing.expectEqual(@as(u64, 4), table.bytes);
    try tmp.dir.deleteFile(std.testing.io, inner);
    try tmp.dir.deleteDir(std.testing.io, name);
    try testKeep(&table, try testMemo("b", "m", null, 2, 7), request, 0, null);
    try std.testing.expectEqual(@as(u64, 7), table.held("b").?.length);
    try std.testing.expectEqual(@as(u64, 7), table.bytes);
}

test "the table keeps span files bounded by capacity and bytes and removes them" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const request = try tmp.dir.createFile(std.testing.io, "request", .{ .read = true });
    defer request.close(std.testing.io);
    try request.writePositionalAll(std.testing.io, "[aaaabbbbccdddddd", 0);
    var entries: [2]Table.Entry = @splat(.{});
    var table = Table.of(&entries, root);
    table.byte_limit = 10;
    defer table.deinit(std.testing.io);
    try std.testing.expect(table.held("a") == null);
    try testKeep(&table, try testMemo("a", "m", null, 2, 4), request, 1, null);
    try testKeep(&table, try testMemo("b", "m", null, 2, 4), request, 5, null);
    table.now_s += Table.protection_s;
    try testKeep(&table, try testMemo("c", "m", null, 2, 2), request, 9, null);
    try std.testing.expect(table.held("a") == null);
    try std.testing.expectEqual(@as(u64, 6), table.bytes);
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("cc", try testFileBytes(&table, "c", &buffer));
    try testKeep(&table, try testMemo("d", "m", null, 2, 6), request, 11, null);
    try std.testing.expect(table.held("b") == null);
    try std.testing.expectEqualStrings("dddddd", try testFileBytes(&table, "d", &buffer));
    try testKeep(&table, try testMemo("e", "m", null, 2, 11), request, 1, null);
    try std.testing.expect(table.held("e") == null);
    try request.writePositionalAll(std.testing.io, "ccXY", 20);
    var prefix: Prefix = .{ .memo = table.held("c").?, .hasher = newHasher() };
    prefix.hasher.update("cc");
    try testKeep(&table, try testMemo("c", "m", null, 3, 4), request, 20, &prefix);
    try std.testing.expectEqualStrings("ccXY", try testFileBytes(&table, "c", &buffer));
    try std.testing.expectEqual(@as(u64, 10), table.bytes);
    const memo = table.held("c").?;
    var path_buffer: [Table.path_capacity]u8 = undefined;
    const file = try std.Io.Dir.cwd().openFile(std.testing.io, try table.filePath(&path_buffer, table.sessionSlot("c").?), .{ .mode = .read_write });
    try file.setLength(std.testing.io, 3);
    file.close(std.testing.io);
    try std.testing.expect(table.open(std.testing.io, &memo) == null);
    try std.testing.expect(table.held("c") == null);
    try std.testing.expectEqual(@as(u64, 6), table.bytes);
    table.deinit(std.testing.io);
    var iterator = tmp.dir.iterate();
    while (try iterator.next(std.testing.io)) |entry| try std.testing.expectEqualStrings("request", entry.name);
    var empty: Table = .{ .scratch_path = root };
    try testKeep(&empty, try testMemo("a", "m", null, 2, 1), request, 1, null);
    try std.testing.expect(empty.held("a") == null);
}

test "an abandoned span keeps no memo and releases its bytes" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const request = try tmp.dir.createFile(std.testing.io, "request", .{ .read = true });
    defer request.close(std.testing.io);
    try request.writePositionalAll(std.testing.io, "aaaabbbbbbbbbb", 0);
    var entries: [2]Table.Entry = @splat(.{});
    var table = Table.of(&entries, root);
    table.byte_limit = 16;
    defer table.deinit(std.testing.io);
    try testKeep(&table, try testMemo("a", "m", null, 2, 4), request, 0, null);
    try testKeep(&table, try testMemo("b", "m", null, 2, 4), request, 4, null);
    var window: [8]u8 = undefined;
    var cold = table.begin(std.testing.io, try testMemo("c", "m", null, 2, 8), 4, null).?;
    try std.testing.expectEqual(@as(usize, 3), try table.writeChunk(std.testing.io, &cold, request, 3, &window));
    try std.testing.expectEqual(@as(u64, 4 + 8), table.bytes);
    table.abandon(std.testing.io, &cold);
    try std.testing.expect(table.held("a") == null);
    try std.testing.expect(table.held("c") == null);
    try std.testing.expectEqual(@as(u64, 4), table.held("b").?.length);
    try std.testing.expectEqual(@as(u64, 4), table.bytes);
    var rewrite = table.begin(std.testing.io, try testMemo("b", "m", null, 3, 10), 4, null).?;
    _ = try table.writeChunk(std.testing.io, &rewrite, request, 5, &window);
    table.abandon(std.testing.io, &rewrite);
    try std.testing.expect(table.held("b") == null);
    try std.testing.expectEqual(@as(u64, 0), table.bytes);
    var iterator = tmp.dir.iterate();
    while (try iterator.next(std.testing.io)) |entry| try std.testing.expectEqualStrings("request", entry.name);
    try testKeep(&table, try testMemo("b", "m", null, 3, 10), request, 4, null);
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("bbbbbbbbbb", try testFileBytes(&table, "b", &buffer));
    try std.testing.expectEqual(@as(u64, 10), table.bytes);
}

test "history memo policy protects two active Sessions through a three-Session cycle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const request = try tmp.dir.createFile(std.testing.io, "request", .{ .read = true });
    defer request.close(std.testing.io);
    try request.writePositionalAll(std.testing.io, "abcd", 0);
    for ([_]usize{ 2, 3 }) |slots| {
        var entries: [3]Table.Entry = @splat(.{});
        var table = Table.of(entries[0..slots], root);
        defer table.deinit(std.testing.io);
        table.byte_limit = 8;
        for ([_]usize{ 0, 2, 2, 2 }) |expected| {
            var hits: usize = 0;
            for ([_][]const u8{ "a", "b", "c" }) |session| {
                if (table.held(session) != null) hits += 1;
                try testKeep(&table, try testMemo(session, "m", null, 2, 4), request, 0, null);
            }
            try std.testing.expectEqual(expected, hits);
        }
    }
}

test "history memo policy lets an incumbent grow and an idle entry yield" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const request = try tmp.dir.createFile(std.testing.io, "request", .{ .read = true });
    defer request.close(std.testing.io);
    try request.writePositionalAll(std.testing.io, "abcdef", 0);
    var entries: [3]Table.Entry = @splat(.{});
    var table = Table.of(&entries, root);
    defer table.deinit(std.testing.io);
    table.byte_limit = 8;
    for ([_][]const u8{ "a", "b" }) |session| try testKeep(&table, try testMemo(session, "m", null, 2, 4), request, 0, null);
    try testKeep(&table, try testMemo("a", "m", null, 3, 6), request, 0, null);
    try std.testing.expectEqual(@as(u64, 6), table.held("a").?.length);
    try std.testing.expect(table.held("b") == null);
    try testKeep(&table, try testMemo("b", "m", null, 3, 4), request, 0, null);
    try std.testing.expect(table.held("b") == null);
    table.now_s = 119;
    var buffer: [8]u8 = undefined;
    try std.testing.expectEqualStrings("abcdef", try testFileBytes(&table, "a", &buffer));
    table.now_s = 121;
    try testKeep(&table, try testMemo("b", "m", null, 4, 4), request, 0, null);
    try std.testing.expect(table.held("b") == null);
    table.now_s = 240;
    try testKeep(&table, try testMemo("b", "m", null, 5, 4), request, 0, null);
    try std.testing.expect(table.held("a") == null);
    try std.testing.expect(table.held("b") != null);
}

test "history memo policy reserves disk, counts its files once and freezes on query error" {
    const gib = 1024 * 1024 * 1024;
    const cases = [_]struct { held: u64, available: ?u64, memory: bool = false, expected: u64 }{
        .{ .held = 0, .available = 80 * gib, .expected = 16 * gib },
        .{ .held = 2 * gib, .available = 6 * gib, .expected = 2 * gib },
        .{ .held = 0, .available = 2 * gib, .expected = gib },
        .{ .held = 0, .available = gib + gib / 2, .expected = gib / 2 },
        .{ .held = 0, .available = 80 * gib, .memory = true, .expected = gib },
        .{ .held = 0, .available = gib / 2, .memory = true, .expected = 0 },
        .{ .held = 123, .available = null, .expected = 123 },
        .{ .held = 0, .available = null, .expected = 0 },
    };
    for (cases) |case| {
        var table: Table = .{ .bytes = case.held };
        table.refresh(if (case.available) |free| .{ .available = free, .memory = case.memory } else null);
        try std.testing.expectEqual(case.expected, table.byte_limit);
    }
}

test "history memo policy sheds files on a shrinking disk without cancelling a write" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const request = try tmp.dir.createFile(std.testing.io, "request", .{ .read = true });
    defer request.close(std.testing.io);
    try request.writePositionalAll(std.testing.io, "abcd", 0);
    var entries: [2]Table.Entry = @splat(.{});
    var table = Table.of(&entries, root);
    defer table.deinit(std.testing.io);
    try std.testing.expect(table.space() != null);
    try testKeep(&table, try testMemo("a", "m", null, 2, 4), request, 0, null);
    var prefix: Prefix = .{ .memo = table.held("a").?, .hasher = newHasher() };
    prefix.hasher.update("abcd");
    var pending = table.begin(std.testing.io, try testMemo("b", "m", null, 2, 4), 0, null).?;
    table.refresh(.{ .available = 0, .memory = false });
    table.trim(std.testing.io);
    try std.testing.expectEqual(@as(u64, 4), table.bytes);
    try std.testing.expect(table.held("a") == null);
    try Table.appendChunk(std.testing.io, &pending, "abcd");
    table.commit(std.testing.io, &pending);
    table.trim(std.testing.io);
    try std.testing.expectEqual(@as(u64, 0), table.bytes);
    try std.testing.expect(table.begin(std.testing.io, try testMemo("a", "m", null, 3, 4), 0, &prefix) == null);
    table.refresh(.{ .available = 2 * Table.store_reserve, .memory = false });
    var replacement = table.begin(std.testing.io, try testMemo("a", "m", null, 3, 4), 0, &prefix).?;
    try std.testing.expectEqual(@as(u64, 0), replacement.written);
    table.abandon(std.testing.io, &replacement);
}
