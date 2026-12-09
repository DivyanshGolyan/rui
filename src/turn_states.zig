const std = @import("std");
const builtin = @import("builtin");
const connection = @import("connection.zig");
const connection_names = @import("connection_names.zig");
const provider = @import("provider.zig");
const ConnectionUsage = @import("ConnectionUsage.zig");

pub const PerConnection = struct {
    tables: connection_names.NameArray(TurnStates) = .{},
    usage: ?*ConnectionUsage = null,

    /// The tables start with no entry storage; `extend` gives each one its entries as the run's call regions grow.
    pub fn init(self: *PerConnection, names: []const connection.Name, usage: ?*ConnectionUsage) void {
        std.debug.assert(names.len <= connection.max_served);
        self.tables = .{};
        self.usage = usage;
        for (names) |name| self.tables.set(name, .{}) catch unreachable;
    }

    /// Gives the table at `index` (its place in the names given to `init`) its entry storage.
    pub fn extend(self: *PerConnection, index: usize, entries: []TurnStates.Entry) void {
        std.debug.assert(index < self.tables.len);
        self.tables.values[index].extend(entries);
    }

    /// The entries every table can hold: the smallest across tables, or `maxInt` when no names are served.
    pub fn capacity(self: *const PerConnection) usize {
        var smallest: usize = std.math.maxInt(usize);
        for (self.tables.values[0..self.tables.len]) |table| smallest = @min(smallest, table.entries().len);
        return smallest;
    }

    pub fn get(self: *PerConnection, name: connection.Name) *TurnStates {
        return self.tables.findMut(name).?;
    }

    pub fn sink(self: *PerConnection) provider.TurnStateSink {
        return .{ .context = self, .capture = observe, .replay = replayFor, .bind = bindFor };
    }

    fn observe(context: *anyopaque, key: provider.TurnStateKey, value: []const u8) void {
        const self: *PerConnection = @ptrCast(@alignCast(context));
        self.get(key.provider).capture(key.turn_id, key.epoch, value);
    }

    fn replayFor(context: *anyopaque, served: connection.Name, turn_id: u64, owner: TurnStates.Owner) provider.TurnStateSink.Replay {
        const self: *PerConnection = @ptrCast(@alignCast(context));
        const replayed = self.get(served).replay(turn_id, owner);
        if (self.usage) |usage| usage.begin(served, replayed.epoch);
        return .{ .epoch = replayed.epoch, .value = replayed.value };
    }

    /// The epoch a request outside a Turn (a usage read) runs under: the same owner rule a Turn's replay applies. Called
    /// through the sink, under the reactor's lock.
    fn bindFor(context: *anyopaque, served: connection.Name, owner: TurnStates.Owner) u64 {
        const self: *PerConnection = @ptrCast(@alignCast(context));
        const epoch = self.get(served).bind(owner);
        if (self.usage) |usage| usage.begin(served, epoch);
        return epoch;
    }

    pub fn deinit(self: *PerConnection) void {
        for (self.tables.values[0..self.tables.len]) |*table| table.deinit();
        self.* = undefined;
    }
};

/// One served name's Turn values. The first `held` entries of `entries` hold values and the rest are free, so a
/// capture takes the next free entry, and once full it reuses the least recently used one in place. Storage only
/// grows, and an entry keeps its index, so `index` and the list links never need fixing up after a growth.
pub const TurnStates = struct {
    /// Storage never moves; only its length grows. The run thread publishes a longer length after the new pages are
    /// mapped, and the transport thread reads it under the reactor's lock, so the two never race on the slice.
    storage: [*]Entry = undefined,
    length: std.atomic.Value(usize) = .init(0),
    /// Set and read on the run thread only.
    based: bool = false,
    /// Turn id to the index of its entry.
    index: std.AutoHashMapUnmanaged(u64, u32) = .{},
    held: usize = 0,
    /// Least recently used first. A replay or a capture makes its entry the newest.
    oldest: ?u32 = null,
    newest: ?u32 = null,
    owner: ?Owner = null,
    epoch: u64 = 0,
    /// Counts the entries read through `entryAt`, so a test can check what one lookup touched.
    touches: if (builtin.is_test) u64 else void = if (builtin.is_test) 0 else {},

    pub const Owner = provider.RoutingOwner;
    pub const Replay = struct {
        epoch: u64,
        value: []const u8,
    };
    pub const Entry = struct {
        held: ?Held = null,
        older: ?u32 = null,
        newer: ?u32 = null,
    };
    pub const Held = struct {
        turn_id: u64,
        value: []const u8,
    };

    /// Gives the table its storage. Storage only grows: the new slice starts with the old one, so entries keep their indices.
    /// The first call fixes the storage's base; the Host makes it before the transport thread starts
    /// (`executionMain`), so later calls only publish a longer length and the base is never written again.
    pub fn extend(self: *TurnStates, grown: []Entry) void {
        if (self.based) {
            std.debug.assert(grown.ptr == self.storage);
        } else {
            self.storage = grown.ptr;
            self.based = true;
        }
        std.debug.assert(grown.len >= self.length.load(.monotonic));
        self.length.store(grown.len, .release);
    }

    pub fn of(given: []Entry) TurnStates {
        return .{ .storage = given.ptr, .length = .init(given.len), .based = true };
    }

    pub fn entries(self: *const TurnStates) []Entry {
        return self.storage[0..self.length.load(.acquire)];
    }

    pub fn replay(self: *TurnStates, turn_id: u64, owner: Owner) Replay {
        _ = self.bind(owner);
        const index = self.find(turn_id) orelse return .{ .epoch = self.epoch, .value = "" };
        self.moveNewest(index);
        return .{ .epoch = self.epoch, .value = self.entryAt(index).held.?.value };
    }

    /// A new owner drops the previous owner's values and starts the next epoch; the same owner keeps its epoch.
    pub fn bind(self: *TurnStates, owner: Owner) u64 {
        if (self.owner == null or !std.mem.eql(u8, &self.owner.?, &owner)) {
            self.dropAll();
            self.owner = owner;
            self.epoch += 1;
        }
        return self.epoch;
    }

    pub fn capture(self: *TurnStates, turn_id: u64, epoch: u64, value: []const u8) void {
        if (epoch != self.epoch or self.owner == null or value.len == 0 or self.entries().len == 0) return;
        if (self.find(turn_id) != null) return;
        std.debug.assert(value.len <= provider.max_turn_state_bytes);
        const allocator = std.heap.c_allocator;
        const owned = allocator.dupe(u8, value) catch return;
        self.index.ensureUnusedCapacity(allocator, 1) catch {
            allocator.free(owned);
            return;
        };
        const slot = self.claim();
        self.entries()[slot] = .{ .held = .{ .turn_id = turn_id, .value = owned } };
        self.index.putAssumeCapacity(turn_id, slot);
        self.linkNewest(slot);
    }

    pub fn deinit(self: *TurnStates) void {
        self.dropAll();
        self.index.deinit(std.heap.c_allocator);
        self.* = undefined;
    }

    /// The next free entry while the prefix has room; otherwise the least recently used entry, whose value is dropped.
    fn claim(self: *TurnStates) u32 {
        if (self.held < self.entries().len) {
            const slot: u32 = @intCast(self.held);
            self.held += 1;
            return slot;
        }
        const victim = self.oldest.?;
        const evicted = self.entryAt(victim);
        _ = self.index.remove(evicted.held.?.turn_id);
        std.heap.c_allocator.free(evicted.held.?.value);
        self.unlink(victim);
        return victim;
    }

    /// Frees every held value by walking the list, so the cost follows the held entries, not the storage.
    fn dropAll(self: *TurnStates) void {
        var cursor = self.oldest;
        while (cursor) |index| {
            const entry = self.entryAt(index);
            cursor = entry.newer;
            std.heap.c_allocator.free(entry.held.?.value);
            entry.* = .{};
        }
        self.index.clearRetainingCapacity();
        self.held = 0;
        self.oldest = null;
        self.newest = null;
    }

    /// The index of the entry holding `turn_id`. A hit reads that one entry; a miss reads none.
    fn find(self: *TurnStates, turn_id: u64) ?u32 {
        const index = self.index.get(turn_id) orelse return null;
        std.debug.assert(self.entryAt(index).held.?.turn_id == turn_id);
        return index;
    }

    fn entryAt(self: *TurnStates, index: u32) *Entry {
        if (builtin.is_test) self.touches += 1;
        return &self.entries()[index];
    }

    fn moveNewest(self: *TurnStates, index: u32) void {
        if (self.newest == index) return;
        self.unlink(index);
        self.linkNewest(index);
    }

    fn unlink(self: *TurnStates, index: u32) void {
        const entry = self.entryAt(index);
        if (entry.older) |older| {
            self.entryAt(older).newer = entry.newer;
        } else {
            self.oldest = entry.newer;
        }
        if (entry.newer) |newer| {
            self.entryAt(newer).older = entry.older;
        } else {
            self.newest = entry.older;
        }
        entry.older = null;
        entry.newer = null;
    }

    fn linkNewest(self: *TurnStates, index: u32) void {
        const entry = self.entryAt(index);
        entry.older = self.newest;
        entry.newer = null;
        if (self.newest) |newest| {
            self.entryAt(newest).newer = index;
        } else {
            self.oldest = index;
        }
        self.newest = index;
    }
};

test "CM-72 a routing value replays one Turn's first value and never another Turn's" {
    var storage: [2]TurnStates.Entry = @splat(.{});
    var states: TurnStates = .of(&storage);
    defer states.deinit();
    const account: TurnStates.Owner = @splat(1);
    const refreshed = account;
    const launch = states.replay(7, account);
    try std.testing.expectEqualStrings("", launch.value);
    states.capture(7, launch.epoch, "");
    try std.testing.expectEqualStrings("", states.replay(7, account).value);
    states.capture(7, launch.epoch, "first");
    const refresh = states.replay(7, refreshed);
    try std.testing.expectEqual(launch.epoch, refresh.epoch);
    states.capture(7, refresh.epoch, "second");
    try std.testing.expectEqualStrings("first", states.replay(7, refreshed).value);
    try std.testing.expectEqualStrings("first", states.replay(7, account).value);
    try std.testing.expectEqualStrings("", states.replay(8, account).value);
    states.capture(8, launch.epoch, "eight");
    try std.testing.expectEqualStrings("eight", states.replay(8, account).value);
    try std.testing.expectEqualStrings("first", states.replay(7, account).value);

    states.capture(9, launch.epoch, "nine");
    try std.testing.expectEqualStrings("", states.replay(8, account).value);
    try std.testing.expectEqualStrings("first", states.replay(7, account).value);
    try std.testing.expectEqualStrings("nine", states.replay(9, account).value);

    const other: TurnStates.Owner = @splat(2);
    const rebound = states.replay(10, other);
    states.capture(10, rebound.epoch, "ten");
    states.capture(11, rebound.epoch, "eleven");
    try std.testing.expectEqualStrings("ten", states.replay(10, other).value);
    try std.testing.expectEqualStrings("eleven", states.replay(11, other).value);

    for ([_]TurnStates.Owner{ @splat(2), @splat(3) }) |changed| {
        var owned: [1]TurnStates.Entry = @splat(.{});
        var isolated: TurnStates = .of(&owned);
        defer isolated.deinit();
        const original = isolated.replay(5, account);
        isolated.capture(5, original.epoch, "acct-value");
        try std.testing.expect(!std.mem.eql(u8, &account, &changed));
        try std.testing.expectEqualStrings("", isolated.replay(5, changed).value);
        try std.testing.expectEqualStrings("", isolated.replay(5, account).value);
        const replacement = isolated.replay(5, changed);
        isolated.capture(5, replacement.epoch, "changed-value");
        try std.testing.expectEqualStrings("changed-value", isolated.replay(5, changed).value);
        try std.testing.expectEqualStrings("", isolated.replay(5, account).value);
    }

    var unused: TurnStates = .{};
    defer unused.deinit();
    const ignored = unused.replay(1, account);
    unused.capture(1, ignored.epoch, "value");
    try std.testing.expectEqualStrings("", unused.replay(1, account).value);
}

test "CM-73 owner changes invalidate paused Turns and stale completions" {
    const account: TurnStates.Owner = @splat(1);
    for ([_]TurnStates.Owner{ @splat(2), @splat(3) }) |changed| {
        for ([_]bool{ false, true }) |late_completion| {
            var storage: [2]TurnStates.Entry = @splat(.{});
            var states: TurnStates = .of(&storage);
            defer states.deinit();
            const original = states.replay(1, account);
            try std.testing.expectEqualStrings("", original.value);
            if (!late_completion) states.capture(1, original.epoch, "paused-a");
            try std.testing.expectEqualStrings("", states.replay(2, account).value);
            states.capture(2, original.epoch, "active-a");
            const replacement = states.replay(2, changed);
            try std.testing.expectEqualStrings("", replacement.value);
            states.capture(2, replacement.epoch, "active-b");
            if (late_completion) states.capture(1, original.epoch, "late-a");
            const returned = states.replay(1, account);
            try std.testing.expectEqualStrings("", returned.value);
            states.capture(1, original.epoch, "late-original-a");
            states.capture(2, replacement.epoch, "late-b");
            try std.testing.expectEqualStrings("", states.replay(1, account).value);
            try std.testing.expectEqualStrings("", states.replay(2, account).value);
            states.capture(1, returned.epoch, "fresh-a");
            try std.testing.expectEqualStrings("fresh-a", states.replay(1, account).value);
        }
    }
}

test "EXR-103 two connections' Turns keep their values while their different owners launch in turn" {
    const names = [_]connection.Name{ connection.Name.parse("codex").?, connection.Name.parse("openai").?, connection.Name.parse("alpha").? };
    var storage: [2 * names.len]TurnStates.Entry = @splat(.{});
    var states: PerConnection = undefined;
    states.init(&names, null);
    defer states.deinit();
    for (0..names.len) |index| states.extend(index, storage[2 * index ..][0..2]);
    const chatgpt: TurnStates.Owner = @splat(1);
    const key: TurnStates.Owner = @splat(0);
    const sink = states.sink();
    const codex = names[0];
    const openai = names[1];
    const first = states.get(codex).replay(1, chatgpt);
    sink.capture(sink.context, .{ .provider = codex, .turn_id = 1, .epoch = first.epoch }, "sticky");
    const keyed = states.get(openai).replay(2, key);
    try std.testing.expectEqualStrings("", keyed.value);
    sink.capture(sink.context, .{ .provider = openai, .turn_id = 2, .epoch = keyed.epoch }, "proxy-sticky");
    try std.testing.expectEqualStrings("sticky", states.get(codex).replay(1, chatgpt).value);
    try std.testing.expectEqualStrings("proxy-sticky", states.get(openai).replay(2, key).value);
    try std.testing.expectEqualStrings("", states.get(openai).replay(1, key).value);
    try std.testing.expectEqualStrings("", states.get(names[2]).replay(1, chatgpt).value);
}

test "CM-74 the routing table's owner epochs drop and refuse a connection's usage reading through the sink, leaving another connection's alone" {
    const names = [_]connection.Name{ connection.Name.parse("work").?, connection.Name.parse("home").? };
    var storage: [2 * names.len]TurnStates.Entry = @splat(.{});
    var usage: ConnectionUsage = .init(std.testing.io);
    var states: PerConnection = undefined;
    states.init(&names, &usage);
    defer states.deinit();
    for (0..names.len) |index| states.extend(index, storage[2 * index ..][0..2]);
    const sink = states.sink();
    const week: provider.AllowanceWindow = .{ .used = .{ .value = 40 }, .minutes = .{ .value = 10080 }, .reset_at = .{ .value = 1700000000 } };
    const a: TurnStates.Owner = @splat(1);
    const b: TurnStates.Owner = @splat(2);
    const reading = struct {
        fn of(name: connection.Name, epoch: u64, at: i64) provider.AllowanceObservation {
            return .{ .binding = std.mem.zeroes(@FieldType(provider.AllowanceObservation, "binding")), .provider = name, .status = 200, .observed_at = at, .seen = at, .epoch = epoch, .primary = week };
        }
    }.of;
    const work = names[0];
    const home = names[1];
    const work_a = sink.replay(sink.context, work, 1, a);
    const home_a = sink.replay(sink.context, home, 1, a);
    usage.record(reading(work, work_a.epoch, 10));
    usage.record(reading(home, home_a.epoch, 11));
    _ = sink.replay(sink.context, work, 2, a);
    try std.testing.expectEqual(@as(u64, 10), usage.fact(work).reading.?.observed_at);
    const work_b = sink.replay(sink.context, work, 3, b);
    try std.testing.expect(work_b.epoch != work_a.epoch);
    try std.testing.expectEqual(@as(?ConnectionUsage.Reading, null), usage.fact(work).reading);
    usage.record(reading(work, work_a.epoch, 20));
    try std.testing.expectEqual(@as(?ConnectionUsage.Reading, null), usage.fact(work).reading);
    const work_back = sink.replay(sink.context, work, 4, a);
    try std.testing.expect(work_back.epoch != work_a.epoch and work_back.epoch != work_b.epoch);
    usage.record(reading(work, work_a.epoch, 30));
    try std.testing.expectEqual(@as(?ConnectionUsage.Reading, null), usage.fact(work).reading);
    usage.record(reading(work, work_back.epoch, 40));
    try std.testing.expectEqual(@as(u64, 40), usage.fact(work).reading.?.observed_at);
    try std.testing.expectEqual(@as(u64, 11), usage.fact(home).reading.?.observed_at);
}

test "USG-5 a usage read binds the owner the way a Turn does: the same owner keeps the epoch and its Turn values, a new owner starts the next epoch and drops the old reading" {
    const names = [_]connection.Name{connection.Name.parse("work").?};
    var storage: [2]TurnStates.Entry = @splat(.{});
    var usage: ConnectionUsage = .init(std.testing.io);
    var states: PerConnection = undefined;
    states.init(&names, &usage);
    defer states.deinit();
    states.extend(0, &storage);
    const work = names[0];
    const a: TurnStates.Owner = @splat(1);
    const b: TurnStates.Owner = @splat(2);
    const turn = states.get(work).replay(1, a);
    states.get(work).capture(1, turn.epoch, "sticky");
    const sink = states.sink();
    try std.testing.expectEqual(turn.epoch, sink.bind(sink.context, work, a));
    try std.testing.expectEqualStrings("sticky", states.get(work).replay(1, a).value);
    usage.record(.{ .binding = std.mem.zeroes(@FieldType(provider.AllowanceObservation, "binding")), .provider = work, .epoch = turn.epoch, .status = 200, .observed_at = 5, .seen = 1, .primary = .{ .used = .{ .value = 1 }, .minutes = .{ .value = 300 } } });
    try std.testing.expect(usage.fact(work).reading != null);
    const next = sink.bind(sink.context, work, b);
    try std.testing.expect(next != turn.epoch);
    try std.testing.expectEqual(@as(?ConnectionUsage.Reading, null), usage.fact(work).reading);
    try std.testing.expectEqualStrings("", states.get(work).replay(1, b).value);
    try std.testing.expectEqual(next, states.get(work).replay(1, b).epoch);
}

fn valueOf(buf: []u8, id: u64) []const u8 {
    return std.fmt.bufPrint(buf, "t{d}", .{id}) catch unreachable;
}

/// Checks ids 0..hi+1: those in lo..hi other than `skip` must replay their `valueOf` value, every other id must replay "".
/// A hit makes its entry the newest, so callers check ids in the order the LRU list should keep.
fn expectHeldRange(states: *TurnStates, owner: TurnStates.Owner, lo: u64, hi: u64, skip: ?u64, buf: []u8) !void {
    for (0..hi + 2) |n| {
        const id: u64 = n;
        const expected = id >= lo and id <= hi and (skip == null or id != skip.?);
        const value = states.replay(id, owner).value;
        if (expected) {
            try std.testing.expectEqualStrings(valueOf(buf, id), value);
        } else {
            try std.testing.expectEqualStrings("", value);
        }
    }
}

test "turn state LRU domain: capture, replay, bind and eviction hold for every capacity, growing from one entry" {
    const capacities = [_]usize{ 1, 2, 63, 64, 65, 130 };
    const account: TurnStates.Owner = @splat(1);
    const other: TurnStates.Owner = @splat(2);
    for (capacities) |capacity| {
        var storage: [130]TurnStates.Entry = @splat(.{});
        var states: TurnStates = .{};
        defer states.deinit();
        var buf: [16]u8 = undefined;

        // Start with one entry, then grow to the capacity under test; the first entry keeps its index.
        states.extend(storage[0..1]);
        const first = states.replay(0, account).epoch;
        states.capture(0, first, "t0");
        states.extend(storage[0..capacity]);

        // Captures past the capacity evict the least recently used value, so ids 0..2 go and ids 3..capacity+2 stay.
        for (1..capacity + 3) |n| states.capture(@intCast(n), first, valueOf(&buf, n));
        try expectHeldRange(&states, account, 3, capacity + 2, null, &buf);

        // A replay makes its entry the newest, so the next capture evicts the next oldest value instead.
        try std.testing.expectEqualStrings("t3", states.replay(3, account).value);
        const next_id: u64 = capacity + 3;
        states.capture(next_id, first, valueOf(&buf, next_id));
        const victim: u64 = if (capacity == 1) 3 else 4;
        try expectHeldRange(&states, account, 3, next_id, victim, &buf);

        // A new owner drops every held value and starts the next epoch; the same owner keeps that epoch.
        const next = states.bind(other);
        try std.testing.expect(next != first);
        try std.testing.expectEqual(@as(usize, 0), states.held);
        try expectHeldRange(&states, other, next_id + 1, next_id, null, &buf);
        try std.testing.expectEqual(next, states.bind(other));
        states.capture(1, first, "stale");
        try std.testing.expectEqualStrings("", states.replay(1, other).value);
        states.capture(1, next, "fresh");
        try std.testing.expectEqualStrings("fresh", states.replay(1, other).value);
    }
}

test "turn state find reads only the entry it finds" {
    var storage: [4]TurnStates.Entry = @splat(.{});
    var states: TurnStates = .of(&storage);
    defer states.deinit();
    const account: TurnStates.Owner = @splat(1);
    const epoch = states.replay(1, account).epoch;
    states.capture(1, epoch, "one");
    states.capture(2, epoch, "two");
    states.capture(3, epoch, "three");

    const before = states.touches;
    const hit = states.find(2).?;
    try std.testing.expectEqual(before + 1, states.touches);
    try std.testing.expectEqualStrings("two", storage[hit].held.?.value);

    const missed = states.touches;
    try std.testing.expectEqual(@as(?u32, null), states.find(9));
    try std.testing.expectEqual(missed, states.touches);
}
