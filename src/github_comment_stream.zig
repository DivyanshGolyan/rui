const std = @import("std");
const Allocator = std.mem.Allocator;
const social = @import("github_social.zig");
const sample = @import("github_sample.zig");
const Subscription = @import("github_selector.zig").Subscription;
const Storage = @import("github_checkpoint.zig").Storage;
const File = @import("github_watch_file.zig").File;
const watch = @import("github_pr_watch.zig");
const delivery = @import("github_delivery.zig");
const max_rows = watch.observation_page_limit * @import("github_rest_link.zig").page_size;

pub const Batch = struct {
    events: *File,
    active: bool = false,
    offset: u64 = 0,
    terminal: bool = false,
    target_terminal: bool = false,

    pub fn next(self: *Batch, buffer: []u8) !?struct { bytes: []const u8, terminal: bool } {
        if (self.offset == self.events.length) return null;
        var prefix: [2]u8 = undefined;
        try self.events.readAt(self.offset, &prefix);
        const size = std.mem.readInt(u16, &prefix, .little);
        if (size == 0 or size > watch.max_resolution_bytes or size > buffer.len) return error.InvalidRecord;
        try self.events.readAt(self.offset + prefix.len, buffer[0..size]);
        self.offset += prefix.len + @as(u64, size);
        return .{ .bytes = buffer[0..size], .terminal = self.terminal and self.offset == self.events.length };
    }

    fn write(self: *Batch, bytes: []const u8) !void {
        self.events.writeAt(self.events.length, bytes) catch |err| switch (err) {
            error.ScratchCapacityExceeded, error.OutOfMemory => return err,
            else => return error.WriteFailed,
        };
    }

    pub fn stage(self: *Batch, changes: sample.Changes) !void {
        self.active = self.active or changes.active;
        for (changes.deliveries.items) |item| {
            var window = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer window.deinit();
            const bytes = try delivery.encode(window.allocator(), item, watch.max_resolution_bytes);
            var prefix: [2]u8 = undefined;
            std.mem.writeInt(u16, &prefix, @intCast(bytes.len), .little);
            try self.write(&prefix);
            try self.write(bytes);
            if (item.end != null) {
                self.target_terminal = item.end == .target_terminal;
                self.terminal = true;
                break;
            }
        }
    }
};

const Record = struct { offset: u64, size: u32 };
const Entry = union(enum) { previous: Record, seen };

pub const Sink = struct {
    arena: Allocator,
    subscription: Subscription,
    storage: *Storage,
    index: usize,
    has_previous: bool,
    entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    batch: Batch,

    pub fn init(arena: Allocator, subscription: Subscription, storage: *Storage, index: usize, has_previous: bool, events: *File) !Sink {
        var sink: Sink = .{ .arena = arena, .subscription = subscription, .storage = storage, .index = index, .has_previous = has_previous, .batch = .{ .events = events } };
        if (has_previous) try sink.loadIndex();
        return sink;
    }

    fn loadIndex(self: *Sink) !void {
        var offset: u64 = 0;
        while (true) {
            const reader = try self.storage.readerAt(self.index, offset);
            const len = try reader.takeByte();
            if (len == 0) return;
            if (self.entries.count() >= max_rows) return error.InvalidBaseline;
            const identity = try self.arena.dupe(u8, try reader.take(len));
            var prefix: [4]u8 = undefined;
            try reader.readSliceAll(&prefix);
            const size = std.mem.readInt(u32, &prefix, .little);
            offset += 1 + identity.len + prefix.len;
            const entry = try self.entries.getOrPut(self.arena, identity);
            if (entry.found_existing) return error.DuplicateIdentity;
            entry.value_ptr.* = .{ .previous = .{ .offset = offset, .size = size } };
            offset += size;
        }
    }

    fn read(self: *Sink, arena: Allocator, record: Record) !sample.Observation {
        const reader = try self.storage.readerAt(self.index, record.offset);
        const bytes = try arena.alloc(u8, record.size);
        try reader.readSliceAll(bytes);
        var item = std.json.parseFromSliceLeaky(sample.Observation, arena, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidBaseline,
        };
        if (item.payload != .object) return error.InvalidBaseline;
        const entity = item.payload.object.get("comment") orelse return error.InvalidBaseline;
        if (entity != .object) return error.InvalidBaseline;
        item.comparison = entity.object.get("body") orelse return error.InvalidBaseline;
        return item;
    }

    pub fn append(self: *Sink, item: sample.Observation) !void {
        const entry = try self.entries.getOrPut(self.arena, item.identity);
        const prior: ?Record = if (entry.found_existing) switch (entry.value_ptr.*) {
            .seen => return error.DuplicateIdentity,
            .previous => |record| record,
        } else blk: {
            entry.key_ptr.* = try self.arena.dupe(u8, item.identity);
            break :blk null;
        };
        entry.value_ptr.* = .seen;

        var row = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer row.deinit();
        const arena = row.allocator();
        var saved = item;
        saved.comparison = null;
        const bytes = try std.json.Stringify.valueAlloc(arena, saved, .{});
        var prefix: [4]u8 = undefined;
        std.mem.writeInt(u32, &prefix, std.math.cast(u32, bytes.len) orelse return error.InvalidRecord, .little);
        const writer = self.storage.writer();
        try writer.writeByte(@intCast(item.identity.len));
        try writer.writeAll(item.identity);
        try writer.writeAll(&prefix);
        try writer.writeAll(bytes);
        if (self.batch.terminal) return;
        const previous: ?[]const sample.Observation = if (prior) |record| &.{try self.read(arena, record)} else if (self.has_previous) &.{} else null;
        try self.batch.stage(try sample.compare(arena, self.subscription, previous, &.{item}));
    }

    pub fn finish(self: *Sink) !Batch {
        try self.storage.writer().writeByte(0);
        for (self.entries.values()) |entry| {
            if (self.batch.terminal) break;
            if (entry == .seen) continue;
            var row = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer row.deinit();
            const arena = row.allocator();
            const old = try self.read(arena, entry.previous);
            try self.batch.stage(try sample.compare(arena, self.subscription, &.{old}, &.{}));
        }
        return self.batch;
    }
};

const TestClient = struct {
    body: []const u8,
    incomplete: bool = false,
    const transport = @import("github_transport.zig");

    pub const repository = @import("github_pages.zig").Repository.lookup;

    pub fn get(self: TestClient, arena: Allocator, endpoint: transport.Endpoint) !transport.Response {
        if (std.mem.endsWith(u8, endpoint.resource, "&page=2")) return error.IncompleteObservation;
        return .{
            .status = 200,
            .body = try arena.dupe(u8, self.body),
            .link = if (self.incomplete) try arena.dupe(u8, "<https://api.github.com/repos/a/b/issues/7/comments?per_page=100&page=2>; rel=\"next\"") else null,
        };
    }

    fn poll(self: TestClient, storage: *Storage, previous: bool, selectors: []const u8) !Batch {
        var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer memory.deinit();
        const arena = memory.allocator();
        const target = try @import("github_target.zig").parse("https://github.com/a/b/issues/7");
        const args = try std.json.parseFromSliceLeaky(std.json.Value, arena, selectors, .{});
        const subscription = (try @import("github_selector.zig").parse(arena, args, .issue)).ok;
        const events = storage.committed.pool.file(.events);
        try storage.begin(0);
        try events.truncate(0);
        var sink = try Sink.init(arena, subscription, storage, 0, previous, events);
        try social.streamComments(arena, self, target, "issue_comment", null, &sink);
        const batch = try sink.finish();
        try storage.commit(0);
        return batch;
    }
};

fn comment(comptime id: []const u8, comptime body: []const u8) []const u8 {
    return "{\"id\":" ++ id ++ ",\"html_url\":\"https://github.com/a/b/issues/7#issuecomment-" ++ id ++ "\",\"user\":{\"login\":\"alice\",\"type\":\"User\"},\"body\":\"" ++ body ++ "\"}";
}

test "GitHub comment streams isolate delayed replay across watches and compare beyond delivery truncation" {
    var files: @import("github_checkpoint.zig").TestPool = undefined;
    var first = Storage.init(try files.open());
    defer files.deinit();
    var other_files: @import("github_checkpoint.zig").TestPool = undefined;
    var second = Storage.init(try other_files.open());
    defer other_files.deinit();
    const prefix: [12000]u8 = @splat('a');
    const baseline: TestClient = .{ .body = comptime "[" ++ comment("8", prefix ++ "b") ++ "]" };
    const edited: TestClient = .{ .body = comptime "[" ++ comment("8", prefix ++ "c") ++ "]" };
    const empty: TestClient = .{ .body = "[]" };
    try std.testing.expect(!(try baseline.poll(&first, false, "{}")).active);
    try std.testing.expect(!(try empty.poll(&second, false, "{}")).active);
    var a = try edited.poll(&first, true, "{\"only\":[\"issue_comment\"]}");
    var b = try baseline.poll(&second, true, "{}");
    var buffer: [watch.max_resolution_bytes]u8 = undefined;
    try std.testing.expect(a.active and b.active);
    const created = (try b.next(&buffer)).?;
    try std.testing.expect(std.mem.indexOf(u8, created.bytes, "\"created\"") != null);
    const change = (try a.next(&buffer)).?;
    try std.testing.expect(!change.terminal and std.mem.indexOf(u8, change.bytes, "\"edited\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, change.bytes, "\"truncated\":true") != null);
    try std.testing.expect(try a.next(&buffer) == null);
    try std.testing.expect(!(try edited.poll(&first, true, "{\"only\":[\"issue_comment\"]}")).active);
}

test "GitHub comment streams reject partial pages and duplicates after until and preserve deletion order" {
    var files: @import("github_checkpoint.zig").TestPool = undefined;
    var storage = Storage.init(try files.open());
    defer files.deinit();
    const original: TestClient = .{ .body = comptime "[" ++ comment("9", "nine") ++ "," ++ comment("8", "eight") ++ "]" };
    const added = comptime comment("7", "seven");
    const partial: TestClient = .{ .body = "[" ++ added ++ "]", .incomplete = true };
    const duplicate: TestClient = .{ .body = "[" ++ added ++ "," ++ added ++ "]" };
    const until = "{\"until\":[\"issue_comment\"]}";
    _ = try original.poll(&storage, false, "{}");
    try std.testing.expectError(error.IncompleteObservation, partial.poll(&storage, true, until));
    try std.testing.expectError(error.DuplicateIdentity, duplicate.poll(&storage, true, until));
    try std.testing.expect(!(try original.poll(&storage, true, "{}")).active);
    const empty: TestClient = .{ .body = "[]" };
    var removed = try empty.poll(&storage, true, "{\"only\":[\"issue_comment\"]}");
    var buffer: [watch.max_resolution_bytes]u8 = undefined;
    for ([_][]const u8{ "nine", "eight" }) |body| {
        const row = (try removed.next(&buffer)).?;
        try std.testing.expect(std.mem.indexOf(u8, row.bytes, body) != null);
        try std.testing.expect(std.mem.indexOf(u8, row.bytes, "\"deleted\"") != null);
    }
    var terminal = try original.poll(&storage, true, until);
    try std.testing.expect((try terminal.next(&buffer)).?.terminal);
    try std.testing.expect(try terminal.next(&buffer) == null);
}
