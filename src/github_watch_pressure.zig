const std = @import("std");
const Pool = @import("github_watch_file.zig").Pool;
const transport = @import("github_transport.zig");
const watch = @import("github_pr_watch.zig");

const File = @import("github_watch_file.zig").File;
const codec = @import("github_watch_codec.zig");

pub const Budget = struct {
    io: std.Io,
    next_ns: std.atomic.Value(i64) = .init(0),
    interval: i64,
    const burst: i64 = 40;

    pub fn init(io: std.Io) Budget {
        return initEvery(io, std.time.ns_per_s);
    }

    pub fn initEvery(io: std.Io, interval: i64) Budget {
        const now: i64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds);
        return .{ .io = io, .next_ns = .init(now -| (burst - 1) * interval), .interval = interval };
    }
    pub fn acquireOpaque(context: *anyopaque) bool {
        const self: *Budget = @ptrCast(@alignCast(context));
        return self.acquire();
    }
    pub fn acquireOptionalOpaque(context: *anyopaque) bool {
        const self: *Budget = @ptrCast(@alignCast(context));
        return self.acquireWithReserve(8);
    }

    pub fn acquire(self: *Budget) bool {
        return self.acquireWithReserve(0);
    }

    fn acquireWithReserve(self: *Budget, reserve: i64) bool {
        const now: i64 = @intCast(std.Io.Clock.awake.now(self.io).nanoseconds);
        var next = self.next_ns.load(.monotonic);
        while (true) {
            const base = @max(next, now -| (burst - 1) * self.interval);
            if (base > now -| reserve * self.interval) return false;
            const updated = base +| self.interval;
            if (self.next_ns.cmpxchgWeak(next, updated, .monotonic, .monotonic)) |observed| {
                next = observed;
            } else return true;
        }
    }
};

const max_entries = 32;
const max_bytes = 4 * 1024 * 1024;
const max_entry = 512 * 1024;
const max_tag = 1024;
const max_workflow_ref = 1024;
const WirePull = @import("github_workflow_poll.zig").WirePull;
const Selectors = struct {
    pull: WirePull,
    ref: [max_workflow_ref]u8,
    login: [transport.max_login_bytes]u8,
};

pub const Entry = struct {
    key: [32]u8,
    etag: []u8,
    selectors: ?*Selectors = null,
    offset: u64,
    length: usize,
    file: *File,

    pub fn workflowPull(self: *const Entry) ?WirePull {
        return if (self.selectors) |selectors| selectors.pull else null;
    }
};

pub const Cache = struct {
    file: ?*File = null,
    tags: ?*[max_entries][max_tag]u8 = null,
    entries: [max_entries]?Entry = @splat(null),
    bytes: usize = 0,
    cursor: usize = 0,

    pub fn deinit(self: *Cache, allocator: std.mem.Allocator) void {
        for (0..max_entries) |i| self.evict(allocator, i);
        if (self.tags) |tags| allocator.destroy(tags);
        self.* = .{};
    }

    fn slot(self: *const Cache, key: [32]u8) ?usize {
        for (self.entries, 0..) |entry, index| if (entry) |v| {
            if (std.mem.eql(u8, &key, &v.key)) return index;
        };
        return null;
    }

    pub fn get(self: *Cache, key: [32]u8) ?*Entry {
        return &(self.entries[self.slot(key) orelse return null].?);
    }

    pub fn decode(comptime T: type, arena: std.mem.Allocator, entry: *Entry) !T {
        const bytes = try arena.alloc(u8, entry.length);
        try entry.file.readAt(entry.offset, bytes);
        var reader = std.Io.Reader.fixed(bytes);
        const facts = try codec.decode(T, arena, &reader);
        if (reader.seek != bytes.len) return error.InvalidPage;
        return facts;
    }

    pub fn forget(self: *Cache, allocator: std.mem.Allocator, key: [32]u8) void {
        self.evict(allocator, self.slot(key) orelse return);
    }

    fn evict(self: *Cache, allocator: std.mem.Allocator, index: usize) void {
        if (self.entries[index]) |old| {
            self.bytes -= old.length + old.etag.len;
            std.crypto.secureZero(u8, old.etag);
            if (old.selectors) |selectors| {
                std.crypto.secureZero(u8, selectors.ref[0..selectors.pull.head.ref.len]);
                std.crypto.secureZero(u8, selectors.login[0..selectors.pull.head.repo.owner.login.len]);
                allocator.destroy(selectors);
            }
            self.entries[index] = null;
        }
    }

    fn advance(self: *Cache) void {
        self.cursor = (self.cursor + 1) % max_entries;
    }

    fn compact(self: *Cache, allocator: std.mem.Allocator, file: *File) !void {
        errdefer for (0..max_entries) |i| self.evict(allocator, i);
        var buffer: [4096]u8 = undefined;
        var end: u64 = 0;
        for (0..max_entries) |i| {
            const slot_index = (self.cursor + i) % max_entries;
            const entry = if (self.entries[slot_index]) |*live| live else continue;
            if (entry.offset != end) {
                std.debug.assert(end < entry.offset);
                var copied: usize = 0;
                while (copied < entry.length) {
                    const chunk = buffer[0..@min(buffer.len, entry.length - copied)];
                    try file.readAt(entry.offset + copied, chunk);
                    try file.writeAt(end + copied, chunk);
                    copied += chunk.len;
                }
                entry.offset = end;
            }
            end += entry.length;
        }
        try file.truncate(end);
    }

    pub fn put(self: *Cache, allocator: std.mem.Allocator, key: [32]u8, validator: ?[]const u8, facts: anytype) error{Cancelled}!void {
        self.store(allocator, key, validator, facts) catch |err| switch (err) {
            error.Canceled => return error.Cancelled,
            else => {},
        };
    }

    pub fn putPull(self: *Cache, allocator: std.mem.Allocator, key: [32]u8, validator: ?[]const u8, facts: anytype, workflow: ?WirePull) error{Cancelled}!void {
        if (workflow) |wire| {
            if (wire.head.ref.len > max_workflow_ref or wire.head.repo.owner.login.len > transport.max_login_bytes) {
                self.forget(allocator, key);
                return;
            }
        }
        try self.put(allocator, key, validator, facts);
        const wire = workflow orelse return;
        const entry = self.get(key) orelse return;
        const selectors = allocator.create(Selectors) catch {
            self.forget(allocator, key);
            return;
        };
        selectors.pull = wire;
        const ref = selectors.ref[0..wire.head.ref.len];
        const login = selectors.login[0..wire.head.repo.owner.login.len];
        @memcpy(ref, wire.head.ref);
        @memcpy(login, wire.head.repo.owner.login);
        selectors.pull.head.ref = ref;
        selectors.pull.head.repo.owner.login = login;
        entry.selectors = selectors;
    }

    fn store(self: *Cache, allocator: std.mem.Allocator, key: [32]u8, validator: ?[]const u8, facts: anytype) !void {
        self.forget(allocator, key);
        const file = self.file orelse return;
        const tag = validator orelse return;
        if (!validTag(tag)) return;
        var encoded = std.Io.Writer.Allocating.init(allocator);
        defer encoded.deinit();
        try codec.encode(&encoded.writer, facts);
        const payload = encoded.written();
        const size = payload.len + tag.len;
        if (size > max_entry) return;
        if (self.tags == null) self.tags = try allocator.create([max_entries][max_tag]u8);
        while (self.bytes + size > max_bytes) {
            self.evict(allocator, self.cursor);
            self.advance();
        }
        self.evict(allocator, self.cursor);
        if (file.length + payload.len > max_bytes) try self.compact(allocator, file);
        var offset = file.length;
        file.writeAt(offset, payload) catch |err| switch (err) {
            error.ScratchCapacityExceeded => {
                try self.compact(allocator, file);
                offset = file.length;
                try file.writeAt(offset, payload);
            },
            else => return err,
        };
        const etag = self.tags.?[self.cursor][0..tag.len];
        @memcpy(etag, tag);
        self.entries[self.cursor] = .{ .file = file, .key = key, .etag = etag, .length = payload.len, .offset = offset };
        self.bytes += size;
        self.advance();
    }
};

fn validTag(tag: []const u8) bool {
    if (tag.len > max_tag) return false;
    const quoted = if (std.mem.startsWith(u8, tag, "W/")) tag[2..] else tag;
    if (quoted.len < 2 or quoted[0] != '"' or quoted[quoted.len - 1] != '"') return false;
    for (quoted[1 .. quoted.len - 1]) |byte| if (byte < 0x21 or byte == '"' or byte == 0x7f) return false;
    return true;
}

pub fn makeKey(origin: []const u8, login: []const u8, endpoint: transport.Endpoint, head: ?watch.Digest, repository_id: ?u64) [32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    hashPart(&h, origin);
    hashPart(&h, login);
    if (repository_id) |id| {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, id, .little);
        h.update(&.{1});
        h.update(&bytes);
    } else h.update(&.{0});
    const tag: u8 = @backingInt(std.meta.activeTag(endpoint));
    h.update(&.{tag});
    if (head) |value| {
        h.update(&.{1});
        h.update(&value);
    } else h.update(&.{0});
    switch (endpoint) {
        .identity => {},
        .pr => |pr| hashPr(&h, pr),
        .reviews => |v| {
            hashPr(&h, v.pr);
            h.update(&.{v.page});
        },
        .check_runs => |v| {
            hashPr(&h, v.pr);
            h.update(&v.head);
            h.update(&.{v.page});
        },
        .status => |v| {
            hashPr(&h, v.pr);
            h.update(&v.head);
            h.update(&.{v.page});
        },
    }
    return h.finalResult();
}
fn hashPart(h: *std.crypto.hash.sha2.Sha256, value: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, value.len, .little);
    h.update(&length);
    h.update(value);
}
fn hashPr(h: *std.crypto.hash.sha2.Sha256, pr: watch.PrKey) void {
    hashPart(h, pr.owner);
    hashPart(h, pr.repo);
    var number: [8]u8 = undefined;
    std.mem.writeInt(u64, &number, pr.number, .little);
    h.update(&number);
}

test "PRW-46 budget exhausts without waiting" {
    var budget = Budget.init(std.testing.io);
    for (0..40) |_| try std.testing.expect(budget.acquire());
    try std.testing.expect(!budget.acquire());
}

test "PRW-48 optional requests leave eight tokens for mandatory reads" {
    var budget = Budget.init(std.testing.io);
    for (0..32) |_| try std.testing.expect(Budget.acquireOptionalOpaque(&budget));
    try std.testing.expect(!Budget.acquireOptionalOpaque(&budget));
    for (0..8) |_| try std.testing.expect(budget.acquire());
    try std.testing.expect(!budget.acquire());
}

test "normalized cache keys bind origin account pull endpoint page head and pagination repository" {
    const pr: watch.PrKey = .{ .owner = "org", .repo = "repo", .number = 7 };
    const endpoint: transport.Endpoint = .{ .reviews = .{ .pr = pr, .page = 1 } };
    const head: watch.Digest = @splat(1);
    const key = makeKey("origin", "alice", endpoint, head, 42);
    for ([_][32]u8{
        makeKey("another", "alice", endpoint, head, 42),
        makeKey("origin", "bob", endpoint, head, 42),
        makeKey("origin", "alice", .{ .pr = pr }, head, 42),
        makeKey("origin", "alice", .{ .reviews = .{ .pr = pr, .page = 2 } }, head, 42),
        makeKey("origin", "alice", endpoint, @as(watch.Digest, @splat(2)), 42),
        makeKey("origin", "alice", endpoint, head, null),
    }) |other| try std.testing.expect(!std.mem.eql(u8, &key, &other));
}

test "normalized cache evicts and compacts disk pages keeping opaque validators in memory" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var used = std.atomic.Value(u64).init(0);
    var pool = try Pool.open(std.testing.io, tmp.dir, 1, .{ .used = &used, .limit = max_bytes });
    defer pool.deinit();
    const file = pool.file(.pages);
    var cache: Cache = .{ .file = file };
    defer cache.deinit(a);
    const Facts = struct { id: u64, next: bool };
    const validator = "W/\"private-validator\"";
    for (0..max_entries + 2) |i| {
        if (i == max_entries + 1) try file.writeAt(max_bytes - 1, "x");
        try cache.put(a, @splat(@intCast(i)), validator, Facts{ .id = i, .next = i % 2 == 0 });
    }
    try std.testing.expect(cache.get(@splat(0)) == null);
    try std.testing.expect(cache.get(@splat(1)) == null);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for (2..max_entries + 2) |i| {
        const entry = cache.get(@splat(@intCast(i))).?;
        try std.testing.expectEqualStrings(validator, entry.etag);
        try std.testing.expectEqualDeep(Facts{ .id = i, .next = i % 2 == 0 }, try Cache.decode(Facts, arena.allocator(), entry));
    }
    const contents = try a.alloc(u8, @intCast(file.length));
    defer a.free(contents);
    try file.readAt(0, contents);
    try std.testing.expect(std.mem.indexOf(u8, contents, validator) == null);
    for ([_]?[]const u8{ null, "unquoted", "*", "\"a\r\n\"", "\"x\", \"y\"" }) |tag| {
        const key: [32]u8 = @splat(2);
        try cache.put(a, key, validator, Facts{ .id = 2, .next = false });
        try cache.put(a, key, tag, Facts{ .id = 3, .next = true });
        try std.testing.expect(cache.get(key) == null);
    }
}

test "scratch refusal invalidates an earlier page and keeps the REST read usable" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var used = std.atomic.Value(u64).init(0);
    var pool = try Pool.open(std.testing.io, tmp.dir, 1, .{ .used = &used, .limit = 10 });
    defer pool.deinit();
    const file = pool.file(.pages);
    var cache: Cache = .{ .file = file };
    defer cache.deinit(a);
    const key: [32]u8 = @splat(1);
    const Facts = struct { ids: []const u64 };
    try cache.put(a, key, "\"before\"", Facts{ .ids = &.{} });
    try std.testing.expect(cache.get(key) != null);
    try cache.put(a, key, "\"after\"", Facts{ .ids = &.{ 42, 43 } });
    try std.testing.expect(cache.get(key) == null);
    try std.testing.expectEqual(0, used.load(.acquire));
}
