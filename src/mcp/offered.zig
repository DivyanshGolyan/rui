const std = @import("std");
const tools = @import("../tools.zig");
const hs = @import("../host_settings.zig");
const post = @import("post.zig");
const Listing = @import("Listing.zig");
const Transport = @import("Transport.zig");
const pages = @import("../os/pages.zig");

const list_idle_ms = 10_000;

const prefix_separator = @import("../tool_record.zig").prefix_separator;
const tool_name = @import("../tool_name.zig");
const answer_bytes = @import("http").read_buffer_bytes;
const request_bytes = 8 * 1024;

pub const Source = struct {
    server: []const u8,
    listed: ?[]const Listing.Entry,
    listed_left_out: u64 = 0,
};

pub const built_in_source = "Rui";

pub const Drop = struct {
    source: usize,
    name: []const u8,
    reason: Reason,

    pub const Reason = enum {
        listed_twice,
        too_long,
        clashes,

        pub fn text(self: Reason) []const u8 {
            return switch (self) {
                .listed_twice => "listed twice by its server",
                .too_long => "name too long after prefix",
                .clashes => "name still clashes",
            };
        }
    };
};

pub const Report = struct {
    pub const Counts = struct { tools: u64 = 0, left_out: u64 = 0 };

    drops: []const Drop = &.{},
    servers: []const Counts = &.{},
};

const Item = struct {
    source: ?usize,
    remote: []const u8,
    name: []const u8 = "",
    origin: union(enum) { saved: *const tools.Record, fresh: *const Listing.Entry },
    reason: ?Drop.Reason = null,

    fn definition(self: Item) tools.Record {
        return switch (self.origin) {
            .saved => |record| record.*,
            .fresh => |entry| .{ .name = entry.name, .owner = .mcp, .description = entry.description orelse "", .input_schema = entry.input_schema },
        };
    }
};

fn byRemote(_: void, a: Item, b: Item) bool {
    return switch (std.mem.order(u8, a.remote, b.remote)) {
        .eq => (a.source orelse std.math.maxInt(usize)) < (b.source orelse std.math.maxInt(usize)),
        .lt => true,
        .gt => false,
    };
}

fn resolveNames(memory: std.mem.Allocator, items: []Item, sources: []const Source) !void {
    std.mem.sortUnstable(Item, items, {}, byRemote);
    var start: usize = 0;
    while (start < items.len) {
        var end = start + 1;
        while (end < items.len and std.mem.eql(u8, items[start].remote, items[end].remote)) end += 1;
        const group = items[start..end];
        var distinct: usize = 0;
        for (group, 0..) |*item, i| {
            if ((i > 0 and group[i - 1].source == item.source) or (i + 1 < group.len and group[i + 1].source == item.source)) {
                item.reason = .listed_twice;
            } else distinct += 1;
        }
        for (group) |*item| {
            if (item.reason != null) continue;
            if (item.source == null or distinct == 1) {
                item.name = item.remote;
                continue;
            }
            item.name = try std.fmt.allocPrint(memory, "{s}{s}{s}", .{ sources[item.source.?].server, prefix_separator, item.remote });
            if (item.name.len > tool_name.max_bytes) item.reason = .too_long;
        }
        start = end;
    }
    std.mem.sortUnstable(Item, items, {}, byName);
    for (items, 0..) |*item, i| {
        if (item.reason != null or item.name.len == item.remote.len) continue;
        if ((i > 0 and std.mem.eql(u8, items[i - 1].name, item.name)) or
            (i + 1 < items.len and std.mem.eql(u8, items[i + 1].name, item.name))) item.reason = .clashes;
    }
}

fn byName(_: void, a: Item, b: Item) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

const Capture = @import("AnswerCapture.zig");
const Published = struct { set: tools.HostToolSet, payload: Capture.Mapping };

pub noinline fn publish(arena: std.mem.Allocator, output: std.mem.Allocator, saved: ?*const tools.HostToolSet, sources: []const Source, report: *Report, backing: Listing.Backing) !Published {
    var drops: std.ArrayList(Drop) = .empty;
    var candidates: std.ArrayList(Item) = .empty;
    var count = tools.built_in_tool_set.records.len;
    for (sources) |source| if (source.listed) |entries| {
        count += entries.len;
    };
    try candidates.ensureTotalCapacityPrecise(arena, count);
    for (tools.built_in_tool_set.records) |*record| candidates.appendAssumeCapacity(.{ .source = null, .remote = record.name, .origin = .{ .saved = record } });
    for (sources, 0..) |source, index| {
        if (source.listed) |entries| {
            for (entries) |*entry| try candidates.append(arena, .{ .source = index, .remote = entry.name, .origin = .{ .fresh = entry } });
        } else if (saved) |tool_set| {
            for (tool_set.records) |*record| {
                if (record.owner == .mcp and std.mem.eql(u8, record.server, source.server))
                    try candidates.append(arena, .{ .source = index, .remote = record.remoteName(), .origin = .{ .saved = record } });
            }
        }
    }
    try resolveNames(arena, candidates.items, sources);
    var kept: usize = 0;
    for (candidates.items) |item| {
        if (item.reason) |reason| {
            try drops.append(arena, .{ .source = item.source.?, .name = item.remote, .reason = reason });
        } else {
            candidates.items[kept] = item;
            kept += 1;
        }
    }
    const selected = candidates.items[0..kept];
    const totals = try arena.alloc(Report.Counts, sources.len);
    for (totals, sources) |*total, source| total.* = .{ .left_out = source.listed_left_out };
    for (drops.items) |drop| totals[drop.source].left_out += 1;
    for (selected) |item| if (item.source) |index| {
        totals[index].tools += 1;
    };
    report.* = .{ .drops = drops.items, .servers = totals };

    const configured_servers = try output.alloc([]const u8, sources.len);
    for (sources, configured_servers) |source, *name| name.* = try output.dupe(u8, source.server);
    const records = try output.alloc(tools.Record, selected.len);
    const digests = try output.alloc([32]u8, selected.len);
    var window: [8192]u8 = undefined;
    var spool = Capture.init(backing, &window, 0);
    defer spool.reset();
    for (selected, records, digests) |item, *record, *digest| {
        const definition = item.definition();
        record.* = if (item.source == null) definition else .{
            .name = try output.dupe(u8, item.name),
            .remote_name = try output.dupe(u8, item.remote),
            .description = definition.description,
            .input_schema = definition.input_schema,
            .owner = .mcp,
            .server = configured_servers[item.source.?],
        };
        if (item.source != null and item.origin == .saved) {
            try spool.sink().writeAll(record.description);
            try spool.sink().writeAll(record.input_schema);
        }
        digest.* = tools.recordDigest(record);
    }
    const payload = try spool.seal();
    var remaining: []const u8 = payload.bytes;
    for (records, selected) |*record, item| {
        if (item.source == null or item.origin != .saved) continue;
        record.description = remaining[0..record.description.len];
        remaining = remaining[record.description.len..];
        record.input_schema = remaining[0..record.input_schema.len];
        remaining = remaining[record.input_schema.len..];
    }
    std.debug.assert(remaining.len == 0);
    return .{ .set = .{ .records = records, .digests = digests, .configured_servers = configured_servers }, .payload = payload };
}

pub const Pending = struct {
    scratch: std.mem.Allocator,
    catalog: Listing.Catalog,
    room: []u8,
    listing: Listing,
    progress: Listing.Progress,
    last_progress_ms: u64,
    observed_ms: u64,

    pub const Step = union(enum) { waiting, listed, failed };

    pub fn start(scratch: std.mem.Allocator, backing: Listing.Backing, target: Listing.Target, label: []const u8, client: post.Client, now_ms: u64) ?*Pending {
        const extra_room: usize = if (target == .http) answer_bytes + request_bytes + target.http.bearer_token.len else 0;
        const room = pages.mapZeroed(u8, extra_room) catch return null;
        const self = scratch.create(Pending) catch {
            pages.unmapZeroed(room);
            return null;
        };
        self.* = .{
            .scratch = scratch,
            .catalog = .init(scratch, backing),
            .room = room,
            .listing = undefined,
            .progress = undefined,
            .last_progress_ms = now_ms,
            .observed_ms = now_ms,
        };
        self.listing.init(
            target,
            label,
            client,
            .{
                .catalog = &self.catalog,
                .answer = if (target == .http) room[0..answer_bytes] else &.{},
                .request = if (target == .http) room[answer_bytes..][0..request_bytes] else &.{},
                .token = if (target == .http) room[answer_bytes + request_bytes ..] else &.{},
            },
        ) catch {
            pages.unmapZeroed(room);
            scratch.destroy(self);
            return null;
        };
        self.progress = self.listing.progress();
        return self;
    }

    pub fn advance(self: *Pending, now_ms: u64) Step {
        self.observed_ms = now_ms;
        const outcome = self.listing.advance(now_ms) catch return .failed;
        return switch (outcome) {
            .waiting => waiting: {
                const current = self.listing.progress();
                if (!std.meta.eql(current, self.progress)) {
                    self.progress = current;
                    self.last_progress_ms = now_ms;
                }
                break :waiting .waiting;
            },
            .unavailable => .failed,
            .listed => .listed,
        };
    }

    pub fn takeCatalog(self: *Pending) Listing.Catalog {
        return self.catalog.take();
    }

    pub fn leftOut(self: *const Pending) u64 {
        return self.listing.leftOut();
    }

    pub fn listed(self: *const Pending) []const Listing.Entry {
        return self.listing.entries();
    }

    pub fn ttlMs(self: *const Pending) ?u64 {
        return self.listing.ttlMs();
    }

    pub fn httpClient(self: *const Pending) ?*Transport {
        return self.listing.httpClient();
    }

    pub fn expired(self: *const Pending, now_ms: u64) bool {
        if (now_ms -| self.last_progress_ms < list_idle_ms) return false;
        const frame = self.listing.partialReply() orelse return true;
        return frame.started_ms < self.last_progress_ms or
            frame.started_ms -| self.last_progress_ms >= list_idle_ms or
            now_ms -| frame.updated_ms >= list_idle_ms;
    }

    pub fn finish(self: *Pending) void {
        self.listing.deinit(self.observed_ms);
        pages.unmapZeroed(self.room);
        self.catalog.deinit();
        self.scratch.destroy(self);
    }
};

fn listed(name: []const u8) Listing.Entry {
    return .{ .name = name, .description = "d", .input_schema = "{\"type\":\"object\"}" };
}

fn offeredOwner(merged: *const tools.HostToolSet, name: []const u8) ?tools.Record {
    const at = merged.find(name) orelse return null;
    return merged.records[at];
}

test "listed tools join the built-ins in name order" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var report: Report = .{};
    const found = [_]Listing.Entry{ listed("search"), listed("alpha") };
    const merged_owned = try publish(memory.allocator(), memory.allocator(), null, &.{.{ .server = "docs", .listed = &found }}, &report, Listing.testingBacking());
    defer merged_owned.payload.deinit();
    const merged = merged_owned.set;
    try std.testing.expect(merged.valid());
    try std.testing.expectEqual(tools.built_in_tool_set.records.len + 2, merged.records.len);
    const at = merged.find("search").?;
    try std.testing.expectEqual(tools.Owner.mcp, merged.records[at].owner);
    try std.testing.expectEqualStrings("docs", merged.records[at].server);
    try std.testing.expectEqualStrings("search", merged.records[at].remote_name);
    try std.testing.expect(merged.find("bash") != null);
    try std.testing.expectEqual(@as(usize, 0), report.drops.len);
}

test "EXR-69 a clash with a built-in is offered under the server prefix, and the built-in keeps its name" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var report: Report = .{};
    const found = [_]Listing.Entry{listed("bash")};
    const merged_owned = try publish(memory.allocator(), memory.allocator(), null, &.{.{ .server = "docs", .listed = &found }}, &report, Listing.testingBacking());
    defer merged_owned.payload.deinit();
    const merged = merged_owned.set;
    try std.testing.expect(merged.valid());
    try std.testing.expectEqual(tools.Owner.rui, merged.records[merged.find("bash").?].owner);
    const prefixed = offeredOwner(&merged, "docs__bash").?;
    try std.testing.expectEqual(tools.Owner.mcp, prefixed.owner);
    try std.testing.expectEqualStrings("bash", prefixed.remote_name);
    try std.testing.expectEqual(@as(?usize, null), merged.find("bash__docs"));
    try std.testing.expectEqual(@as(usize, 0), report.drops.len);
}

test "EXR-69 two servers that list one name are both offered under their prefixes" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var report: Report = .{};
    const found = [_]Listing.Entry{listed("search")};
    const merged_owned = try publish(memory.allocator(), memory.allocator(), null, &.{
        .{ .server = "a", .listed = &found },
        .{ .server = "b", .listed = &found },
    }, &report, Listing.testingBacking());
    defer merged_owned.payload.deinit();
    const merged = merged_owned.set;
    try std.testing.expect(merged.valid());
    try std.testing.expectEqual(@as(?usize, null), merged.find("search"));
    try std.testing.expectEqualStrings("a", offeredOwner(&merged, "a__search").?.server);
    try std.testing.expectEqualStrings("search", offeredOwner(&merged, "a__search").?.remote_name);
    try std.testing.expectEqualStrings("b", offeredOwner(&merged, "b__search").?.server);
    try std.testing.expectEqual(@as(usize, 0), report.drops.len);
}

test "EXR-69 a prefixed name over the byte limit leaves its tool out with its reason" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var report: Report = .{};
    const long_a_bytes: [40]u8 = @splat('a');
    const long_b_bytes: [40]u8 = @splat('b');
    const raw_bytes: [30]u8 = @splat('t');
    const long_a: []const u8 = &long_a_bytes;
    const long_b: []const u8 = &long_b_bytes;
    const raw: []const u8 = &raw_bytes;
    const plain = [_]Listing.Entry{listed("keep")};
    const clash = [_]Listing.Entry{ listed(raw), listed("keep2") };
    const merged_owned = try publish(memory.allocator(), memory.allocator(), null, &.{
        .{ .server = long_a, .listed = &clash },
        .{ .server = long_b, .listed = &.{listed(raw)} },
        .{ .server = "c", .listed = &plain },
    }, &report, Listing.testingBacking());
    defer merged_owned.payload.deinit();
    const merged = merged_owned.set;
    try std.testing.expect(merged.valid());
    try std.testing.expectEqual(@as(?usize, null), merged.find(raw));
    try std.testing.expect(merged.find("keep2") != null);
    try std.testing.expectEqual(@as(usize, 2), report.drops.len);
    for (report.drops) |drop| {
        try std.testing.expectEqualStrings(raw, drop.name);
        try std.testing.expectEqual(Drop.Reason.too_long, drop.reason);
    }
    try std.testing.expectEqual(@as(u64, 1), report.servers[0].left_out);
    try std.testing.expectEqual(@as(u64, 1), report.servers[1].left_out);
    try std.testing.expectEqual(@as(u64, 0), report.servers[2].left_out);
}

test "EXR-69 a prefixed name that clashes leaves its tool out while the other tool keeps its name" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var report: Report = .{};
    const x = [_]Listing.Entry{listed("x")};
    const plain = [_]Listing.Entry{listed("a__x")};
    const merged_owned = try publish(memory.allocator(), memory.allocator(), null, &.{
        .{ .server = "a", .listed = &x },
        .{ .server = "b", .listed = &x },
        .{ .server = "c", .listed = &plain },
    }, &report, Listing.testingBacking());
    defer merged_owned.payload.deinit();
    const merged = merged_owned.set;
    try std.testing.expect(merged.valid());
    try std.testing.expectEqualStrings("c", offeredOwner(&merged, "a__x").?.server);
    try std.testing.expectEqualStrings("b", offeredOwner(&merged, "b__x").?.server);
    try std.testing.expectEqual(@as(usize, 1), report.drops.len);
    try std.testing.expectEqual(@as(usize, 0), report.drops[0].source);
    try std.testing.expectEqual(Drop.Reason.clashes, report.drops[0].reason);
}

test "a name a server lists twice is left out by both entries" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var report: Report = .{};
    const found = [_]Listing.Entry{ listed("twice"), listed("twice"), listed("once") };
    const merged_owned = try publish(memory.allocator(), memory.allocator(), null, &.{.{ .server = "docs", .listed = &found }}, &report, Listing.testingBacking());
    defer merged_owned.payload.deinit();
    const merged = merged_owned.set;
    try std.testing.expect(merged.valid());
    try std.testing.expectEqual(@as(?usize, null), merged.find("twice"));
    try std.testing.expect(merged.find("once") != null);
    try std.testing.expectEqual(@as(u64, 2), report.servers[0].left_out);
    for (report.drops) |drop| try std.testing.expectEqual(Drop.Reason.listed_twice, drop.reason);
}

test "EXR-69 the same tools in a different source order give the same offered names and servers" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const x = [_]Listing.Entry{ listed("x"), listed("bash") };
    const y = [_]Listing.Entry{ listed("x"), listed("y") };
    const z = [_]Listing.Entry{listed("a__x")};
    var report_one: Report = .{};
    var report_two: Report = .{};
    const one_owned = try publish(memory.allocator(), memory.allocator(), null, &.{
        .{ .server = "a", .listed = &x },
        .{ .server = "b", .listed = &y },
        .{ .server = "c", .listed = &z },
    }, &report_one, Listing.testingBacking());
    defer one_owned.payload.deinit();
    const one = one_owned.set;
    const two_owned = try publish(memory.allocator(), memory.allocator(), null, &.{
        .{ .server = "c", .listed = &z },
        .{ .server = "b", .listed = &y },
        .{ .server = "a", .listed = &x },
    }, &report_two, Listing.testingBacking());
    defer two_owned.payload.deinit();
    const two = two_owned.set;
    try std.testing.expectEqual(one.records.len, two.records.len);
    for (one.records, one.digests) |record, digest| {
        const at = two.find(record.name) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(record.server, two.records[at].server);
        try std.testing.expectEqualStrings(record.remote_name, two.records[at].remote_name);
        try std.testing.expectEqualSlices(u8, &digest, &two.digests[at]);
    }
    try std.testing.expectEqual(report_one.drops.len, report_two.drops.len);
}

test "an unlisted server keeps its saved tools and a listed one replaces them" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var report: Report = .{};
    const before_up = [_]Listing.Entry{listed("old_up")};
    const before_down = [_]Listing.Entry{listed("kept")};
    const saved_owned = try publish(memory.allocator(), memory.allocator(), null, &.{
        .{ .server = "up", .listed = &before_up },
        .{ .server = "down", .listed = &before_down },
    }, &report, Listing.testingBacking());
    defer saved_owned.payload.deinit();
    const saved = saved_owned.set;
    const fresh = [_]Listing.Entry{listed("new_up")};
    const again_owned = try publish(memory.allocator(), memory.allocator(), &saved, &.{
        .{ .server = "up", .listed = &fresh },
        .{ .server = "down", .listed = null },
    }, &report, Listing.testingBacking());
    defer again_owned.payload.deinit();
    const again = again_owned.set;
    try std.testing.expect(again.find("new_up") != null);
    try std.testing.expect(again.find("old_up") == null);
    try std.testing.expectEqualStrings("down", again.records[again.find("kept").?].server);
}

test "a server removed from settings loses its saved tools" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var report: Report = .{};
    const found = [_]Listing.Entry{listed("gone")};
    const saved_owned = try publish(memory.allocator(), memory.allocator(), null, &.{.{ .server = "old", .listed = &found }}, &report, Listing.testingBacking());
    defer saved_owned.payload.deinit();
    const saved = saved_owned.set;
    const again_owned = try publish(memory.allocator(), memory.allocator(), &saved, &.{}, &report, Listing.testingBacking());
    defer again_owned.payload.deinit();
    const again = again_owned.set;
    try std.testing.expectEqual(tools.built_in_tool_set.records.len, again.records.len);
}

test "a saved tool of an unreachable server and a fresh one with its name are both prefixed" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var report: Report = .{};
    const found = [_]Listing.Entry{listed("search")};
    const saved_owned = try publish(memory.allocator(), memory.allocator(), null, &.{.{ .server = "down", .listed = &found }}, &report, Listing.testingBacking());
    defer saved_owned.payload.deinit();
    const saved = saved_owned.set;
    const again_owned = try publish(memory.allocator(), memory.allocator(), &saved, &.{
        .{ .server = "down", .listed = null },
        .{ .server = "up", .listed = &found },
    }, &report, Listing.testingBacking());
    defer again_owned.payload.deinit();
    const again = again_owned.set;
    try std.testing.expectEqual(@as(?usize, null), again.find("search"));
    try std.testing.expectEqualStrings("search", offeredOwner(&again, "down__search").?.remote_name);
    try std.testing.expectEqualStrings("search", offeredOwner(&again, "up__search").?.remote_name);
    try std.testing.expectEqual(1, report.servers[0].tools);
    try std.testing.expectEqual(1, report.servers[1].tools);
    try std.testing.expectEqual(@as(usize, 0), report.drops.len);
}

test "EXR-69 a large MCP catalog prefixes both clashing tools across servers" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const per_server = 600;
    const first = try memory.allocator().alloc(Listing.Entry, per_server + 1);
    const second = try memory.allocator().alloc(Listing.Entry, per_server + 1);
    for (first[0..per_server], second[0..per_server], 0..) |*one, *two, index| {
        one.* = listed(try std.fmt.allocPrint(memory.allocator(), "f{d:0>3}", .{index}));
        two.* = listed(try std.fmt.allocPrint(memory.allocator(), "s{d:0>3}", .{index}));
    }
    first[per_server] = listed("zzz");
    second[per_server] = listed("zzz");
    var report: Report = .{};
    const records = tools.built_in_tool_set.records.len + first.len + second.len;
    const longest = listed("second__zzz");
    const text_bytes = longest.name.len + "s000".len + longest.description.?.len + longest.input_schema.len + "second".len;
    const output_bytes = records * (@sizeOf(tools.Record) + @sizeOf([32]u8) + text_bytes) + @sizeOf([2][]const u8) + "firstsecond".len + 2 * @alignOf(tools.Record);
    const buffer = try std.testing.allocator.alloc(u8, output_bytes);
    defer std.testing.allocator.free(buffer);
    var output = std.heap.FixedBufferAllocator.init(buffer);
    const merged_owned = try publish(memory.allocator(), output.allocator(), null, &.{
        .{ .server = "first", .listed = first },
        .{ .server = "second", .listed = second },
    }, &report, Listing.testingBacking());
    defer merged_owned.payload.deinit();
    const merged = merged_owned.set;
    try std.testing.expect(merged.valid());
    try std.testing.expectEqual(tools.built_in_tool_set.records.len + first.len + second.len, merged.records.len);
    try std.testing.expectEqual(@as(usize, 0), report.drops.len);
    try std.testing.expectEqual(@as(?usize, null), merged.find("zzz"));
    try std.testing.expectEqualStrings("first", merged.records[merged.find("first__zzz").?].server);
    try std.testing.expectEqualStrings("second", merged.records[merged.find("second__zzz").?].server);
}

test "MCP missing tools distinguish empty servers from saved copies without guessing ownership" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    var report: Report = .{};
    const entries = [_]Listing.Entry{listed("kept")};
    const saved_owned = try publish(memory.allocator(), memory.allocator(), null, &.{.{ .server = "notes", .listed = &entries }}, &report, Listing.testingBacking());
    defer saved_owned.payload.deinit();
    const saved = saved_owned.set;
    for ([_]struct { sources: []const Source, previous: ?*const tools.HostToolSet = null, unavailable: bool }{
        .{ .sources = &.{}, .unavailable = false },
        .{ .sources = &.{.{ .server = "notes", .listed = &entries }}, .unavailable = false },
        .{ .sources = &.{.{ .server = "notes", .listed = null }}, .unavailable = true },
        .{ .sources = &.{.{ .server = "notes", .listed = &.{} }}, .unavailable = true },
        .{ .sources = &.{.{ .server = "notes", .listed = null }}, .previous = &saved, .unavailable = false },
        .{ .sources = &.{ .{ .server = "notes", .listed = null }, .{ .server = "other", .listed = null } }, .previous = &saved, .unavailable = true },
    }) |case| {
        const host_tool_set_owned = try publish(memory.allocator(), memory.allocator(), case.previous, case.sources, &report, Listing.testingBacking());
        defer host_tool_set_owned.payload.deinit();
        const host_tool_set = host_tool_set_owned.set;
        try std.testing.expectEqualStrings(if (case.unavailable) "mcp_server_unavailable" else "unknown_tool", @tagName(host_tool_set.resolve("lookup")));
        try std.testing.expect(host_tool_set.resolve("bash") == .found);
        if (case.previous != null) try std.testing.expect(host_tool_set.resolve("kept") == .found);
    }

    const host_tool_set_owned = try publish(memory.allocator(), memory.allocator(), null, &.{ .{ .server = "notes", .listed = null }, .{ .server = "other", .listed = null } }, &report, Listing.testingBacking());
    defer host_tool_set_owned.payload.deinit();
    const host_tool_set = host_tool_set_owned.set;
    var buffer: [tools.HostToolSet.max_refusal_message_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try host_tool_set.writeMissingTool("lookup", &writer);
    try std.testing.expectEqualStrings("spec.tools: lookup is not a known tool; MCP servers notes, other are unavailable and may provide it", writer.buffered());
}

test "MCP missing tools eight maximum length names fit the request and start_agent diagnostic" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    var report: Report = .{};
    var names: [8][hs.max_mcp_name_bytes]u8 = undefined;
    var sources: [names.len]Source = undefined;
    for (&names, &sources, 0..) |*name, *source, index| {
        @memset(name, @as(u8, 'a') + @as(u8, @intCast(index)));
        source.* = .{ .server = name, .listed = null };
    }
    const host_tool_set_owned = try publish(memory.allocator(), memory.allocator(), null, &sources, &report, Listing.testingBacking());
    defer host_tool_set_owned.payload.deinit();
    const host_tool_set = host_tool_set_owned.set;
    const tool = @as([@import("../tool_name.zig").max_bytes]u8, @splat('z'));
    var buffer: [tools.HostToolSet.max_refusal_message_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try host_tool_set.writeMissingTool(&tool, &writer);
    try writer.writeAll(" (mcp_server_unavailable). Nothing was started.");
    for (names) |name| try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), &name) != null);
}

test "MCP publication borrows fresh payloads and owns fallback bytes and names" {
    var saved_memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    var listed_memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    var merged_memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer merged_memory.deinit();
    var report: Report = .{};
    const old_up = [_]Listing.Entry{.{ .name = try listed_memory.allocator().dupe(u8, "old_up"), .description = "old", .input_schema = "{\"type\":\"object\"}" }};
    const kept = [_]Listing.Entry{.{ .name = try listed_memory.allocator().dupe(u8, "kept"), .description = "stays", .input_schema = "{\"type\":\"object\"}" }};
    const saved_owned = try publish(saved_memory.allocator(), saved_memory.allocator(), null, &.{
        .{ .server = "up", .listed = &old_up },
        .{ .server = "down", .listed = &kept },
    }, &report, Listing.testingBacking());
    const saved = saved_owned.set;
    const fresh = [_]Listing.Entry{.{ .name = try listed_memory.allocator().dupe(u8, "new_up"), .description = "fresh", .input_schema = "{\"type\":\"object\"}" }};
    const merged_owned = try publish(listed_memory.allocator(), merged_memory.allocator(), &saved, &.{
        .{ .server = "up", .listed = &fresh },
        .{ .server = "down", .listed = null },
    }, &report, Listing.testingBacking());
    defer merged_owned.payload.deinit();
    const merged = merged_owned.set;
    try std.testing.expectEqual(fresh[0].description.?.ptr, merged.records[merged.find("new_up").?].description.ptr);
    try std.testing.expectEqual(kept[0].description.?.len + kept[0].input_schema.len, merged_owned.payload.bytes.len);
    saved_owned.payload.deinit();
    saved_memory.deinit();
    listed_memory.deinit();
    try std.testing.expectEqual(tools.built_in_tool_set.records.len + 2, merged.records.len);
    const up_at = merged.find("new_up").?;
    try std.testing.expectEqualStrings("up", merged.records[up_at].server);
    try std.testing.expectEqualStrings("fresh", merged.records[up_at].description);
    const kept_at = merged.find("kept").?;
    try std.testing.expectEqualStrings("down", merged.records[kept_at].server);
    try std.testing.expectEqualStrings("stays", merged.records[kept_at].description);
    try std.testing.expectEqualStrings("{\"type\":\"object\"}", merged.records[kept_at].input_schema);
    try std.testing.expectEqualStrings("down", merged.configured_servers[1]);
    try std.testing.expect(merged.valid());
}

test "a pending listing expires on silence and renews on partial reply bytes" {
    const Script = @import("test_server.zig");
    var script: Script = .{ .reply = "", .gate_request = 1 };
    try script.start();
    defer script.stop();
    var transport: Transport = undefined;
    try transport.init(std.testing.allocator, std.testing.io, .{});
    defer transport.deinit();
    const pending = Pending.start(std.testing.allocator, Listing.testingBacking(), .{ .http = try transport.testingServer(script.port, "") }, "test", .{ .name = "rui", .version = "test" }, 0) orelse return error.OutOfMemory;
    defer pending.finish();
    for (0..1000) |_| {
        try std.testing.expect(pending.advance(0) == .waiting);
        if (script.requests.load(.acquire) == 1) break;
        transport.wait(10);
    } else return error.ConnectionLost;
    const reply = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[]}}");
    var now: u64 = 0;
    for ([_][]const u8{ reply[0 .. reply.len - 6], reply[reply.len - 6 .. reply.len - 3] }) |chunk| {
        now += list_idle_ms - 1;
        try std.testing.expect(!pending.expired(now));
        try std.testing.expect(script.sendGated(chunk));
        for (0..1000) |_| {
            try std.testing.expect(pending.advance(now) == .waiting);
            if (!pending.expired(now + 1)) break;
            transport.wait(10);
        } else return error.ConnectionLost;
        try std.testing.expect(pending.expired(now + list_idle_ms));
    }
    try std.testing.expect(script.releaseGated(reply[reply.len - 3 ..]));
    for (0..1000) |_| {
        switch (pending.advance(now + 1)) {
            .listed => return,
            .failed => return error.ConnectionLost,
            .waiting => transport.wait(10),
        }
    }
    return error.ConnectionLost;
}
