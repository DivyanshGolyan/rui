const std = @import("std");
const change_ring = @import("change_ring.zig");
const connection = @import("connection.zig");

pub const Id = change_ring.Id;
pub const max_providers = connection.max_served;
pub const Providers = std.bit_set.StaticBitSet(max_providers);
pub const Bucket = std.math.IntFittingRange(0, max_providers - 1);
pub const Lane = enum(u2) { core, local, mcp, bash };
pub const Lanes = std.EnumSet(Lane);
pub const Action = struct { key: u64, gone: bool };
pub const ModelKind = enum { message, open_turn_message, continuation };

const model_count = std.enums.values(ModelKind).len;
const lane_count = std.enums.values(Lane).len;

pub const Readiness = struct {
    provider: ?Bucket,
    message: ?u64 = null,
    open_turn_message: ?u64 = null,
    continuation: ?u64 = null,
    declined: ?u64 = null,
    actions: std.enums.EnumArray(Lane, ?Action) = .initFill(null),
    retrying: bool = false,
    retry_waiting: bool = false,

    fn keyed(row: Readiness) Readiness {
        var out = row;
        out.retrying = false;
        out.retry_waiting = false;
        return out;
    }

    pub fn empty(row: *const Readiness) bool {
        if (row.message != null or row.open_turn_message != null or row.continuation != null) return false;
        if (row.declined != null or row.retrying or row.retry_waiting) return false;
        for (std.enums.values(Lane)) |lane| if (row.actions.get(lane) != null) return false;
        return true;
    }
};

pub const Pick = struct { session: Id, key: u64 };
pub const ActionPick = struct { session: Id, key: u64, lane: Lane, gone: bool };

pub const ReadySet = struct {
    slots: Vec(Slot) = .{},
    free: Vec(u32) = .{},
    sessions: Vec(SessionSlot) = .{},
    models: [model_count][max_providers]Vec(Entry) = @splat(@as([max_providers]Vec(Entry), @splat(Vec(Entry){}))),
    declined: Vec(Entry) = .{},
    lanes: [lane_count]Vec(Entry) = @splat(Vec(Entry){}),
    retrying_ids: Vec(Id) = .{},
    retry_waiting_ids: Vec(Id) = .{},

    pub const empty: ReadySet = .{};

    pub fn deinit(set: *ReadySet, gpa: std.mem.Allocator) void {
        set.deinitSlots(gpa);
        set.retrying_ids.deinit(gpa);
        set.retry_waiting_ids.deinit(gpa);
    }

    fn deinitSlots(set: *ReadySet, gpa: std.mem.Allocator) void {
        set.slots.deinit(gpa);
        set.free.deinit(gpa);
        set.sessions.deinit(gpa);
        set.declined.deinit(gpa);
        for (&set.models) |*row| for (row) |*vec| vec.deinit(gpa);
        for (&set.lanes) |*vec| vec.deinit(gpa);
    }

    pub fn apply(set: *ReadySet, gpa: std.mem.Allocator, session: Id, row: ?Readiness) error{OutOfMemory}!void {
        const at = lowerSession(set.sessions.slice(), session);
        const existing: ?u32 = if (at < set.sessions.len and std.mem.eql(u8, &set.sessions.items[at].session, &session))
            set.sessions.items[at].slot
        else
            null;
        const keyed: ?Readiness = if (row) |r| r.keyed() else null;
        const next: ?Readiness = if (keyed) |r| if (r.empty()) null else r else null;
        const retries: Membership = .of(&set.retrying_ids, session, if (row) |r| r.retrying else false);
        const waits: Membership = .of(&set.retry_waiting_ids, session, if (row) |r| r.retry_waiting else false);

        if (next) |r| {
            if (existing == null) {
                try set.sessions.reserve(gpa, 1);
                try set.slots.reserve(gpa, 1);
            }
            try set.reserveRow(gpa, &r);
        } else if (existing != null) {
            try set.free.reserve(gpa, 1);
        }
        try retries.reserve(gpa);
        try waits.reserve(gpa);
        retries.apply(session);
        waits.apply(session);

        if (existing) |slot| set.unindexRow(&set.slots.items[slot].row, slot);
        if (next) |r| {
            const slot = existing orelse set.claimSlot(session, at);
            set.slots.items[slot].row = r;
            set.indexRow(&set.slots.items[slot].row, slot);
        } else if (existing) |slot| {
            set.sessions.removeAt(at);
            set.slots.items[slot].row = .{ .provider = null };
            set.free.insertAt(set.free.len, slot);
        }
        set.trim(gpa);
    }

    fn trim(set: *ReadySet, gpa: std.mem.Allocator) void {
        set.retrying_ids.trim(gpa);
        set.retry_waiting_ids.trim(gpa);
        if (set.sessions.len == 0) return set.deinitSlots(gpa);
        set.sessions.trim(gpa);
        set.declined.trim(gpa);
        for (&set.models) |*row| for (row) |*vec| vec.trim(gpa);
        for (&set.lanes) |*vec| vec.trim(gpa);
    }

    pub fn clear(set: *ReadySet) void {
        set.slots.len = 0;
        set.free.len = 0;
        set.sessions.len = 0;
        set.declined.len = 0;
        for (&set.models) |*row| for (row) |*vec| {
            vec.len = 0;
        };
        for (&set.lanes) |*vec| vec.len = 0;
        set.retrying_ids.len = 0;
        set.retry_waiting_ids.len = 0;
    }

    pub fn pickModel(set: *const ReadySet, kind: ModelKind, admitted: Providers) ?Pick {
        var picks: [1]Pick = undefined;
        return if (set.oldestModels(kind, admitted, &picks).len != 0) picks[0] else null;
    }

    pub fn oldestModels(set: *const ReadySet, kind: ModelKind, admitted: Providers, into: []Pick) []Pick {
        var used: [max_providers]usize = @splat(0);
        for (into, 0..) |*pick, n| {
            var best: ?Entry = null;
            var source: usize = undefined;
            for (0..max_providers) |bucket| {
                if (!admitted.isSet(bucket)) continue;
                const items = set.models[@backingInt(kind)][bucket].slice();
                if (used[bucket] == items.len) continue;
                const item = items[used[bucket]];
                if (best == null or entryOrder(item, best.?) == .lt) {
                    best = item;
                    source = bucket;
                }
            }
            const found = best orelse return into[0..n];
            pick.* = .{ .session = set.slots.items[found.slot].session, .key = found.key };
            used[source] += 1;
        }
        return into;
    }

    pub fn pickDeclined(set: *const ReadySet) ?Pick {
        const items = set.declined.slice();
        if (items.len == 0) return null;
        return .{ .session = set.slots.items[items[0].slot].session, .key = items[0].key };
    }

    pub fn pickAction(set: *const ReadySet, open: Lanes) ?ActionPick {
        var best: ?Entry = null;
        var best_lane: Lane = .core;
        for (std.enums.values(Lane)) |lane| {
            if (!open.contains(lane)) continue;
            const items = set.lanes[@backingInt(lane)].slice();
            if (items.len == 0) continue;
            if (best == null or entryOrder(items[0], best.?) == .lt) {
                best = items[0];
                best_lane = lane;
            }
        }
        const found = best orelse return null;
        const slot = &set.slots.items[found.slot];
        const action = slot.row.actions.get(best_lane).?;
        return .{ .session = slot.session, .key = found.key, .lane = best_lane, .gone = action.gone };
    }

    pub fn pickOldest(set: *const ReadySet, lane: Lane, into: []ActionPick) []ActionPick {
        var taken: usize = 0;
        for (set.lanes[@backingInt(lane)].slice()) |entry| {
            if (taken == into.len) break;
            const slot = &set.slots.items[entry.slot];
            if (slot.row.actions.get(lane).?.gone) continue;
            into[taken] = .{ .session = slot.session, .key = entry.key, .lane = lane, .gone = false };
            taken += 1;
        }
        return into[0..taken];
    }

    pub fn retrying(set: *const ReadySet) bool {
        return set.retrying_ids.len > 0;
    }

    pub fn retryWaiting(set: *const ReadySet) bool {
        return set.retry_waiting_ids.len > 0;
    }

    pub fn modelsReady(set: *const ReadySet) usize {
        var count: usize = 0;
        for (set.sessions.slice()) |held| {
            const row = &set.slots.items[held.slot].row;
            if (row.provider == null) continue;
            for (std.enums.values(ModelKind)) |kind| if (modelKey(row, kind) != null) {
                count += 1;
                break;
            };
        }
        return count;
    }

    pub fn actionsReady(set: *const ReadySet, lane: Lane) usize {
        return set.lanes[@backingInt(lane)].len;
    }

    pub fn len(set: *const ReadySet) usize {
        var count = set.sessions.len;
        for (set.retrying_ids.slice()) |id| count += @intFromBool(set.rowOf(id) == null);
        for (set.retry_waiting_ids.slice()) |id| count += @intFromBool(set.rowOf(id) == null and !sorted(set.retrying_ids.slice(), id));
        return count;
    }

    pub fn matches(kept: *const ReadySet, fresh: *const ReadySet, stale: []const Id) bool {
        for (kept.sessions.slice()) |entry| {
            if (fresh.rowOf(entry.session) == null and !contains(stale, entry.session)) return false;
        }
        for (fresh.sessions.slice()) |entry| {
            const want = &fresh.slots.items[entry.slot].row;
            const have = kept.rowOf(entry.session) orelse return false;
            if (!contains(stale, entry.session)) {
                if (!std.meta.eql(have.*, want.*)) return false;
                continue;
            }
            if (have.provider != want.provider) return false;
            if (!keyCovered(have.message, want.message) or !keyCovered(have.open_turn_message, want.open_turn_message)) return false;
            if (!keyCovered(have.continuation, want.continuation) or !keyCovered(have.declined, want.declined)) return false;
            for (std.enums.values(Lane)) |lane| if (want.actions.get(lane)) |call| {
                const held = have.actions.get(lane) orelse return false;
                if (held.key != call.key or held.gone != call.gone) return false;
            };
        }
        return idsMatch(kept.retrying_ids.slice(), fresh.retrying_ids.slice(), stale) and
            idsMatch(kept.retry_waiting_ids.slice(), fresh.retry_waiting_ids.slice(), stale);
    }

    fn rowOf(set: *const ReadySet, session: Id) ?*const Readiness {
        const at = lowerSession(set.sessions.slice(), session);
        if (at == set.sessions.len or !std.mem.eql(u8, &set.sessions.items[at].session, &session)) return null;
        return &set.slots.items[set.sessions.items[at].slot].row;
    }

    fn claimSlot(set: *ReadySet, session: Id, at: usize) u32 {
        const slot: u32 = if (set.free.len > 0) blk: {
            set.free.len -= 1;
            break :blk set.free.items[set.free.len];
        } else blk: {
            set.slots.insertAt(set.slots.len, .{ .session = session, .row = .{ .provider = null } });
            break :blk @intCast(set.slots.len - 1);
        };
        set.slots.items[slot].session = session;
        set.sessions.insertAt(at, .{ .session = session, .slot = slot });
        return slot;
    }

    fn reserveRow(set: *ReadySet, gpa: std.mem.Allocator, row: *const Readiness) std.mem.Allocator.Error!void {
        const targets = targetsOf(set, row, 0);
        for (targets.items[0..targets.len]) |target| try target.vec.reserve(gpa, 1);
    }

    fn indexRow(set: *ReadySet, row: *const Readiness, slot: u32) void {
        const targets = targetsOf(set, row, slot);
        for (targets.items[0..targets.len]) |target| {
            target.vec.insertAt(lowerEntry(target.vec.slice(), target.entry), target.entry);
        }
    }

    fn unindexRow(set: *ReadySet, row: *const Readiness, slot: u32) void {
        const targets = targetsOf(set, row, slot);
        for (targets.items[0..targets.len]) |target| {
            const at = lowerEntry(target.vec.slice(), target.entry);
            std.debug.assert(at < target.vec.len and entryOrder(target.vec.items[at], target.entry) == .eq);
            target.vec.removeAt(at);
        }
    }
};

fn idsMatch(kept: []const Id, fresh: []const Id, stale: []const Id) bool {
    for (fresh) |id| if (!sorted(kept, id)) return false;
    for (kept) |id| if (!sorted(fresh, id) and !contains(stale, id)) return false;
    return true;
}

fn lowerId(ids: []const Id, id: Id) usize {
    var low: usize = 0;
    var high = ids.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (std.mem.order(u8, &ids[middle], &id) == .lt) low = middle + 1 else high = middle;
    }
    return low;
}

fn sorted(ids: []const Id, id: Id) bool {
    const at = lowerId(ids, id);
    return at < ids.len and std.mem.eql(u8, &ids[at], &id);
}

const Membership = struct {
    ids: *Vec(Id),
    at: usize,
    member: bool,
    wanted: bool,

    fn of(ids: *Vec(Id), session: Id, wanted: bool) Membership {
        const at = lowerId(ids.slice(), session);
        return .{ .ids = ids, .at = at, .member = at < ids.len and std.mem.eql(u8, &ids.items[at], &session), .wanted = wanted };
    }

    fn reserve(change: *const Membership, gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
        if (change.wanted and !change.member) try change.ids.reserve(gpa, 1);
    }

    fn apply(change: *const Membership, session: Id) void {
        if (change.wanted and !change.member) change.ids.insertAt(change.at, session);
        if (!change.wanted and change.member) change.ids.removeAt(change.at);
    }
};

fn contains(ids: []const Id, id: Id) bool {
    for (ids) |each| if (std.mem.eql(u8, &each, &id)) return true;
    return false;
}

fn keyCovered(have: ?u64, want: ?u64) bool {
    return want == null or have == want;
}

const Slot = struct { session: Id, row: Readiness };
const SessionSlot = struct { session: Id, slot: u32 };
const Entry = struct { key: u64, slot: u32 };

const max_targets = model_count + 1 + lane_count;

const Target = struct { vec: *Vec(Entry), entry: Entry };

const Targets = struct {
    items: [max_targets]Target = undefined,
    len: usize = 0,

    fn add(targets: *Targets, vec: *Vec(Entry), entry: Entry) void {
        targets.items[targets.len] = .{ .vec = vec, .entry = entry };
        targets.len += 1;
    }
};

fn targetsOf(set: *ReadySet, row: *const Readiness, slot: u32) Targets {
    var targets: Targets = .{};
    if (row.provider) |provider| {
        for (std.enums.values(ModelKind)) |kind| {
            if (modelKey(row, kind)) |key| targets.add(&set.models[@backingInt(kind)][provider], .{ .key = key, .slot = slot });
        }
    }
    if (row.declined) |key| targets.add(&set.declined, .{ .key = key, .slot = slot });
    for (std.enums.values(Lane)) |lane| {
        if (row.actions.get(lane)) |action| targets.add(&set.lanes[@backingInt(lane)], .{ .key = action.key, .slot = slot });
    }
    return targets;
}

fn modelKey(row: *const Readiness, kind: ModelKind) ?u64 {
    return switch (kind) {
        .message => row.message,
        .open_turn_message => row.open_turn_message,
        .continuation => row.continuation,
    };
}

fn entryOrder(a: Entry, b: Entry) std.math.Order {
    return switch (std.math.order(a.key, b.key)) {
        .eq => std.math.order(a.slot, b.slot),
        else => |order| order,
    };
}

fn lowerEntry(items: []const Entry, needle: Entry) usize {
    var low: usize = 0;
    var high = items.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (entryOrder(items[middle], needle) == .lt) low = middle + 1 else high = middle;
    }
    return low;
}

fn lowerSession(items: []const SessionSlot, session: Id) usize {
    var low: usize = 0;
    var high = items.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (std.mem.order(u8, &items[middle].session, &session) == .lt) low = middle + 1 else high = middle;
    }
    return low;
}

fn Vec(comptime T: type) type {
    return struct {
        items: []T = &.{},
        len: usize = 0,

        const Self = @This();

        fn slice(self: *const Self) []const T {
            return self.items[0..self.len];
        }

        fn reserve(self: *Self, gpa: std.mem.Allocator, extra: usize) std.mem.Allocator.Error!void {
            const needed = self.len + extra;
            if (needed <= self.items.len) return;
            self.items = try gpa.realloc(self.items, @max(needed, self.items.len * 2, 8));
        }

        fn insertAt(self: *Self, index: usize, value: T) void {
            std.debug.assert(self.len < self.items.len);
            std.mem.copyBackwards(T, self.items[index + 1 .. self.len + 1], self.items[index..self.len]);
            self.items[index] = value;
            self.len += 1;
        }

        fn trim(self: *Self, gpa: std.mem.Allocator) void {
            if (self.items.len <= 8 or self.len * 4 > self.items.len) return;
            const half = self.items.len / 2;
            if (gpa.resize(self.items, half)) {
                self.items = self.items[0..half];
                return;
            }
            const smaller = gpa.alloc(T, half) catch return;
            @memcpy(smaller[0..self.len], self.items[0..self.len]);
            gpa.free(self.items);
            self.items = smaller;
        }

        fn removeAt(self: *Self, index: usize) void {
            std.mem.copyForwards(T, self.items[index .. self.len - 1], self.items[index + 1 .. self.len]);
            self.len -= 1;
        }

        fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            gpa.free(self.items);
            self.* = .{};
        }
    };
}

const session_count = 40;
const operations = 5000;

fn sessionId(index: usize) Id {
    return .{ 's', 'e', 's', 's', 'i', @intCast(index) };
}

const SplitMix = struct {
    state: u64,

    fn next(rng: *SplitMix) u64 {
        rng.state +%= 0x9e3779b97f4a7c15;
        var z = rng.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    fn below(rng: *SplitMix, bound: u64) u64 {
        return rng.next() % bound;
    }

    fn chance(rng: *SplitMix, percent: u64) bool {
        return rng.below(100) < percent;
    }
};

fn randomKey(rng: *SplitMix, percent: u64) ?u64 {
    return if (rng.chance(percent)) rng.next() else null;
}

fn randomRow(rng: *SplitMix) ?Readiness {
    if (rng.chance(10)) return null;
    if (rng.chance(8)) return .{ .provider = 3 };
    const provider: ?Bucket = if (rng.chance(15)) null else @intCast(rng.below(max_providers));
    var row: Readiness = .{ .provider = provider };
    row.message = randomKey(rng, 35);
    row.open_turn_message = randomKey(rng, 20);
    row.continuation = randomKey(rng, 25);
    row.declined = randomKey(rng, 20);
    for (std.enums.values(Lane)) |lane| {
        const action: ?Action = if (rng.chance(25)) .{ .key = rng.next(), .gone = rng.chance(30) } else null;
        row.actions.set(lane, action);
    }
    row.retrying = rng.chance(15);
    row.retry_waiting = rng.chance(15);
    return row;
}

fn normalized(row: ?Readiness) ?Readiness {
    const value = row orelse return null;
    return if (value.empty()) null else value;
}

fn randomProviders(rng: *SplitMix) Providers {
    var admitted = Providers.empty;
    for (0..max_providers) |bucket| {
        if (rng.chance(50)) admitted.set(bucket);
    }
    return admitted;
}

fn lanesOf(bits: usize) Lanes {
    var open = Lanes.empty;
    if ((bits & 1) != 0) open.insert(.core);
    if ((bits & 2) != 0) open.insert(.local);
    if ((bits & 4) != 0) open.insert(.mcp);
    if ((bits & 8) != 0) open.insert(.bash);
    return open;
}

const Model = struct {
    rows: [session_count]?Readiness = @splat(null),

    fn pickModel(model: *const Model, kind: ModelKind, admitted: Providers) ?Pick {
        var best: ?Pick = null;
        for (model.rows, 0..) |maybe, index| {
            const row = maybe orelse continue;
            const provider = row.provider orelse continue;
            if (!admitted.isSet(provider)) continue;
            const key = modelKey(&row, kind) orelse continue;
            if (best == null or key < best.?.key) best = .{ .session = sessionId(index), .key = key };
        }
        return best;
    }

    fn pickDeclined(model: *const Model) ?Pick {
        var best: ?Pick = null;
        for (model.rows, 0..) |maybe, index| {
            const row = maybe orelse continue;
            const key = row.declined orelse continue;
            if (best == null or key < best.?.key) best = .{ .session = sessionId(index), .key = key };
        }
        return best;
    }

    fn pickAction(model: *const Model, open: Lanes) ?ActionPick {
        var best: ?ActionPick = null;
        for (model.rows, 0..) |maybe, index| {
            const row = maybe orelse continue;
            for (std.enums.values(Lane)) |lane| {
                if (!open.contains(lane)) continue;
                const action = row.actions.get(lane) orelse continue;
                if (best == null or action.key < best.?.key) {
                    best = .{ .session = sessionId(index), .key = action.key, .lane = lane, .gone = action.gone };
                }
            }
        }
        return best;
    }

    fn pickOldest(model: *const Model, lane: Lane, into: []ActionPick) []ActionPick {
        var left = model.*;
        var taken: usize = 0;
        while (taken < into.len) {
            const pick = left.pickAction(Lanes.initOne(lane)) orelse break;
            for (0..session_count) |index| if (std.mem.eql(u8, &sessionId(index), &pick.session)) left.rows[index].?.actions.set(lane, null);
            if (pick.gone) continue;
            into[taken] = pick;
            taken += 1;
        }
        return into[0..taken];
    }

    fn retrying(model: *const Model) bool {
        for (model.rows) |maybe| if (maybe) |row| if (row.retrying) return true;
        return false;
    }

    fn retryWaiting(model: *const Model) bool {
        for (model.rows) |maybe| if (maybe) |row| if (row.retry_waiting) return true;
        return false;
    }

    fn len(model: *const Model) usize {
        var count: usize = 0;
        for (model.rows) |maybe| if (maybe != null) {
            count += 1;
        };
        return count;
    }
};

fn expectSameState(set: *const ReadySet, model: *const Model, rng: *SplitMix) !void {
    const masks = [_]Providers{ Providers.full, Providers.empty, randomProviders(rng), randomProviders(rng) };
    for (masks) |admitted| {
        for (std.enums.values(ModelKind)) |kind| {
            try std.testing.expect(std.meta.eql(set.pickModel(kind, admitted), model.pickModel(kind, admitted)));
            var left = model.*;
            var picks: [16]Pick = undefined;
            const oldest = set.oldestModels(kind, admitted, &picks);
            for (oldest) |pick| {
                try std.testing.expect(std.meta.eql(left.pickModel(kind, admitted).?, pick));
                for (&left.rows, 0..) |*row, i| if (row.* != null and std.mem.eql(u8, &pick.session, &sessionId(i))) {
                    row.* = null;
                    break;
                };
            }
            if (oldest.len < picks.len) try std.testing.expect(left.pickModel(kind, admitted) == null);
        }
    }
    try std.testing.expect(std.meta.eql(set.pickDeclined(), model.pickDeclined()));
    for (0..16) |bits| {
        const open = lanesOf(bits);
        try std.testing.expect(std.meta.eql(set.pickAction(open), model.pickAction(open)));
    }
    for (std.enums.values(Lane)) |lane| {
        var found: [4]ActionPick = undefined;
        var expected: [4]ActionPick = undefined;
        const width: usize = @intCast(rng.below(found.len + 1));
        const oldest = set.pickOldest(lane, found[0..width]);
        const modelled = model.pickOldest(lane, expected[0..width]);
        try std.testing.expectEqual(modelled.len, oldest.len);
        for (oldest, modelled) |*a, *b| try std.testing.expect(std.meta.eql(a.*, b.*));
    }
    try std.testing.expectEqual(model.retrying(), set.retrying());
    try std.testing.expectEqual(model.retryWaiting(), set.retryWaiting());
    try std.testing.expectEqual(model.len(), set.len());
}

const FailingAllocator = struct {
    child: std.mem.Allocator,
    fail_index: usize,
    calls: usize = 0,

    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn allocator(self: *FailingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *FailingAllocator = @ptrCast(@alignCast(ptr));
        const call = self.calls;
        self.calls += 1;
        if (call == self.fail_index) return null;
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = ptr;
        _ = memory;
        _ = alignment;
        _ = new_len;
        _ = ret_addr;
        return false;
    }

    fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        _ = ptr;
        _ = memory;
        _ = alignment;
        _ = new_len;
        _ = ret_addr;
        return null;
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *FailingAllocator = @ptrCast(@alignCast(ptr));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "ready_set picks match a brute-force model over random applies" {
    var rng: SplitMix = .{ .state = 0x5eed };
    var set: ReadySet = .empty;
    defer set.deinit(std.testing.allocator);
    var model: Model = .{};
    for (0..operations) |_| {
        if (rng.chance(2)) {
            set.clear();
            model = .{};
        } else {
            const index: usize = @intCast(rng.below(session_count));
            const row = randomRow(&rng);
            try set.apply(std.testing.allocator, sessionId(index), row);
            model.rows[index] = normalized(row);
        }
        try expectSameState(&set, &model, &rng);
    }
}

test "ready_set apply leaves the picks unchanged when an allocation fails" {
    var rng: SplitMix = .{ .state = 0xfa11 };
    var set: ReadySet = .empty;
    defer set.deinit(std.testing.allocator);
    var model: Model = .{};
    for (0..400) |_| {
        const index: usize = @intCast(rng.below(session_count));
        const row = randomRow(&rng);
        var fail_at: usize = 0;
        while (true) : (fail_at += 1) {
            std.debug.assert(fail_at < 256);
            var failing: FailingAllocator = .{ .child = std.testing.allocator, .fail_index = fail_at };
            set.apply(failing.allocator(), sessionId(index), row) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try expectSameState(&set, &model, &rng);
                continue;
            };
            break;
        }
        model.rows[index] = normalized(row);
        try expectSameState(&set, &model, &rng);
    }
}

test "ready_set keeps no Slot for retry bits and gives back what a busy spell grew" {
    var set: ReadySet = .empty;
    defer set.deinit(std.testing.allocator);
    const busy = 200;
    for (0..busy) |index| try set.apply(std.testing.allocator, .{ 'b', 'u', 's', 'y', @intCast(index / 256), @intCast(index % 256) }, .{ .provider = 0, .message = index + 1 });
    for (0..busy - 2) |index| try set.apply(std.testing.allocator, .{ 'b', 'u', 's', 'y', @intCast(index / 256), @intCast(index % 256) }, null);
    try std.testing.expect(set.sessions.items.len <= 4 * 8);
    try std.testing.expect(set.models[@backingInt(ModelKind.message)][0].items.len <= 4 * 8);
    for (busy - 2..busy) |index| try set.apply(std.testing.allocator, .{ 'b', 'u', 's', 'y', @intCast(index / 256), @intCast(index % 256) }, null);
    try std.testing.expectEqual(@as(usize, 0), set.slots.items.len + set.free.items.len + set.sessions.items.len);
    try std.testing.expect(set.pickModel(.message, Providers.full) == null);
    for (0..busy) |index| try set.apply(std.testing.allocator, .{ 'b', 'u', 's', 'y', @intCast(index / 256), @intCast(index % 256) }, .{ .provider = 0, .retrying = true });
    try std.testing.expectEqual(@as(usize, 0), set.slots.items.len);
    try std.testing.expect(set.retrying() and !set.retryWaiting());
    try std.testing.expectEqual(@as(usize, busy), set.len());
}

test "ready_set counts each chat ready for a model call once, whichever kinds name it" {
    const Case = struct { row: Readiness, ready: usize };
    const cases = [_]Case{
        .{ .row = .{ .provider = 0, .message = 1 }, .ready = 1 },
        .{ .row = .{ .provider = 0, .message = 2, .open_turn_message = 2 }, .ready = 1 },
        .{ .row = .{ .provider = 0, .continuation = 3 }, .ready = 1 },
        .{ .row = .{ .provider = 1, .message = 4, .open_turn_message = 4, .continuation = 5 }, .ready = 1 },
        .{ .row = .{ .provider = null, .message = 6 }, .ready = 0 },
        .{ .row = .{ .provider = 0, .declined = 7 }, .ready = 0 },
    };
    var set: ReadySet = .empty;
    defer set.deinit(std.testing.allocator);
    var total: usize = 0;
    for (cases, 0..) |case, index| {
        var alone: ReadySet = .empty;
        defer alone.deinit(std.testing.allocator);
        const session: Id = .{ 'w', 'i', 'd', 't', 'h', @intCast(index) };
        try alone.apply(std.testing.allocator, session, case.row);
        try std.testing.expectEqual(case.ready, alone.modelsReady());
        try set.apply(std.testing.allocator, session, case.row);
        total += case.ready;
    }
    try std.testing.expectEqual(total, set.modelsReady());
}
