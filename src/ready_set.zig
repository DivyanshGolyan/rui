const std = @import("std");
const change_ring = @import("change_ring.zig");
const connection = @import("connection.zig");
const store_slice = @import("store_slice.zig");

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
    retry_open: ?RetryWait = null,

    fn keyed(row: Readiness) Readiness {
        var out = row;
        out.retrying = false;
        out.retry_open = null;
        return out;
    }

    pub fn empty(row: *const Readiness) bool {
        if (row.message != null or row.open_turn_message != null or row.continuation != null) return false;
        if (row.declined != null or row.retrying or row.retry_open != null) return false;
        for (std.enums.values(Lane)) |lane| if (row.actions.get(lane) != null) return false;
        return true;
    }
};

pub const LeftOut = std.AutoHashMapUnmanaged(Id, ?Readiness);

pub const Pick = struct { session: Id, key: u64 };
pub const RetryWait = struct { operation: u64, due_at_ms: u64 };
pub const Waiting = struct { session: Id, operation: u64, due_at_ms: u64, provider: ?Bucket };
pub const DueRetry = struct { session: Id, operation: u64 };
pub const RetryReach = enum { scheduled, scheduled_and_running };
pub const ActionPick = struct { session: Id, key: u64, lane: Lane, gone: bool };

pub const RecoveryOrder = struct {
    const Position = struct { through: u64, remaining: usize = 0 };
    positions: std.AutoHashMapUnmanaged(Id, Position) = .empty,

    pub fn order(ready: *RecoveryOrder, gpa: std.mem.Allocator, session: Id, sequence: u64) !void {
        const position = try ready.positions.getOrPut(gpa, session);
        if (!position.found_existing) position.value_ptr.* = .{ .through = sequence };
        position.value_ptr.remaining += 1;
    }

    pub fn through(ready: *const RecoveryOrder, session: Id) ?u64 {
        return (ready.positions.get(session) orelse return null).through;
    }

    pub fn recovered(ready: *RecoveryOrder, gpa: std.mem.Allocator, session: Id) void {
        const pending = &ready.positions;
        const position = pending.getPtr(session).?;
        position.remaining -= 1;
        if (position.remaining == 0) {
            const removed = pending.remove(session);
            std.debug.assert(removed);
            if (pending.count() == 0) ready.deinit(gpa);
        }
    }

    pub fn deinit(ready: *RecoveryOrder, gpa: std.mem.Allocator) void {
        ready.positions.clearAndFree(gpa);
    }
};

pub const Parked = struct {
    session: Id,
    next: ?*Parked,

    fn contains(first: ?*const Parked, session: Id) bool {
        var it = first;
        while (it) |call| : (it = call.next) if (std.mem.eql(u8, &call.session, &session)) return true;
        return false;
    }
};

pub const ReadySet = struct {
    recovery: ?*const RecoveryOrder = null,
    slots: Vec(Slot) = .{},
    free: Vec(u32) = .{},
    sessions: Vec(SessionSlot) = .{},
    models: [model_count][max_providers]Vec(Entry) = @splat(@as([max_providers]Vec(Entry), @splat(Vec(Entry){}))),
    declined: Vec(Entry) = .{},
    lanes: [lane_count]Vec(Entry) = @splat(Vec(Entry){}),
    retrying_ids: Vec(Id) = .{},
    retries: Vec(Waiting) = .{},
    deadlines: [max_providers + 1]Vec(Waiting) = @splat(.{}),
    arrival: u64 = 0,

    pub const empty: ReadySet = .{};

    pub fn orderAdmissions(set: *ReadySet, order: ?*const RecoveryOrder) void {
        std.debug.assert((set.recovery == null) != (order == null));
        set.recovery = order;
    }

    fn withheld(set: *const ReadySet, session: Id) bool {
        const order = set.recovery orelse return false;
        return order.through(session) != null;
    }

    pub fn arrive(set: *ReadySet) void {
        set.arrival += 1;
    }

    pub fn deinit(set: *ReadySet, gpa: std.mem.Allocator) void {
        set.deinitSlots(gpa);
        set.retrying_ids.deinit(gpa);
        set.retries.deinit(gpa);
        for (&set.deadlines) |*vec| vec.deinit(gpa);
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
        const waits: WaitingChange = .of(&set.retries, session, if (row) |r| if (r.retry_open) |wait| .{ .session = session, .operation = wait.operation, .due_at_ms = wait.due_at_ms, .provider = r.provider } else null else null);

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
        const was: ?Waiting = if (waits.member) set.retries.items[waits.at] else null;
        const moved = !std.meta.eql(was, waits.wanted);
        if (moved) if (waits.wanted) |waiting| try set.deadlines[deadlineBucket(waiting.provider)].reserve(gpa, 1);
        retries.apply(session);
        waits.apply();
        if (moved) set.reschedule(was, waits.wanted);

        const kept: ?*const Slot = if (existing) |slot| &set.slots.items[slot] else null;
        const since = if (next) |*r| set.arrivals(r, kept) else undefined;
        if (existing) |slot| set.unindexRow(&set.slots.items[slot], slot);
        if (next) |r| {
            const slot = existing orelse set.claimSlot(session, at);
            set.slots.items[slot].row = r;
            set.slots.items[slot].since = since;
            set.indexRow(&set.slots.items[slot], slot);
        } else if (existing) |slot| {
            set.sessions.removeAt(at);
            set.slots.items[slot].row = .{ .provider = null };
            set.free.insertAt(set.free.len, slot);
        }
        set.trim(gpa);
    }

    fn reschedule(set: *ReadySet, was: ?Waiting, wanted: ?Waiting) void {
        if (was) |waiting| {
            const vec = &set.deadlines[deadlineBucket(waiting.provider)];
            vec.removeAt(deadlinePosition(vec.slice(), waiting.due_at_ms, waiting.session));
        }
        if (wanted) |waiting| {
            const vec = &set.deadlines[deadlineBucket(waiting.provider)];
            vec.insertAt(deadlinePosition(vec.slice(), waiting.due_at_ms, waiting.session), waiting);
        }
    }

    fn trim(set: *ReadySet, gpa: std.mem.Allocator) void {
        set.retrying_ids.trim(gpa);
        set.retries.trim(gpa);
        for (&set.deadlines) |*vec| vec.trim(gpa);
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
        set.retries.len = 0;
        for (&set.deadlines) |*vec| vec.len = 0;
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
                while (used[bucket] < items.len and set.withheld(set.slots.items[items[used[bucket]].slot].session)) used[bucket] += 1;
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
        const declined = set.declined.slice();
        if (declined.len == 0) return null;
        return .{ .session = set.slots.items[declined[0].slot].session, .key = declined[0].key };
    }

    pub fn pickAction(set: *const ReadySet, open: Lanes) ?ActionPick {
        return set.pickAvailable(open, null);
    }

    pub fn pickAvailable(set: *const ReadySet, open: Lanes, parked: ?*const Parked) ?ActionPick {
        var best: ?Entry = null;
        var best_lane: Lane = .core;
        for (std.enums.values(Lane)) |lane| {
            if (!open.contains(lane)) continue;
            const lane_entries = set.lanes[@backingInt(lane)].slice();
            const head = for (lane_entries) |entry| {
                if (!Parked.contains(parked, set.slots.items[entry.slot].session)) break entry;
            } else continue;
            if (best == null or entryOrder(head, best.?) == .lt) {
                best = head;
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
            if (slot.row.actions.get(lane).?.gone or set.withheld(slot.session)) continue;
            into[taken] = .{ .session = slot.session, .key = entry.key, .lane = lane, .gone = false };
            taken += 1;
        }
        return into[0..taken];
    }

    pub fn retrying(set: *const ReadySet) bool {
        return set.retrying_ids.len > 0;
    }

    pub fn retryWaiting(set: *const ReadySet) bool {
        for (&set.deadlines) |*vec| {
            const waiting = vec.slice();
            if (waiting.len != 0 and waiting[waiting.len - 1].due_at_ms > 0) return true;
        }
        return false;
    }

    pub fn retryHeld(set: *const ReadySet, held: Providers) bool {
        for (set.deadlines[0..max_providers], 0..) |*vec, bucket| if (held.isSet(bucket) and vec.len != 0) return true;
        return false;
    }

    pub fn retryDue(set: *const ReadySet, now_ms: u64, admitted: Providers) bool {
        for (set.deadlines[0..max_providers], 0..) |*vec, bucket| {
            const waiting = vec.slice();
            const first = deadlinesFrom(waiting, 1);
            if (admitted.isSet(bucket) and first < waiting.len and waiting[first].due_at_ms <= now_ms) return true;
        }
        return false;
    }

    pub fn attemptsRunning(set: *const ReadySet, admitted: Providers) bool {
        for (set.deadlines[0..max_providers], 0..) |*vec, bucket| {
            if (admitted.isSet(bucket) and vec.len != 0 and vec.items[0].due_at_ms == 0) return true;
        }
        return false;
    }

    pub fn pickDueRetries(set: *const ReadySet, now_ms: u64, admitted: Providers, reach: RetryReach, running: anytype, into: []DueRetry) []DueRetry {
        var due: [max_due_picks]Waiting = undefined;
        const limit = @min(into.len, due.len);
        var taken: usize = 0;
        if (limit == 0) return into[0..0];
        for (set.deadlines[0..max_providers], 0..) |*vec, bucket| {
            if (!admitted.isSet(bucket)) continue;
            const open = vec.slice();
            const first = switch (reach) {
                .scheduled => deadlinesFrom(open, 1),
                .scheduled_and_running => 0,
            };
            for (open[first..]) |waiting| {
                if (waiting.due_at_ms > now_ms) break;
                if (running.excludes(&waiting.session, waiting.operation)) continue;
                if (taken == limit and !olderCall(waiting, due[taken - 1])) continue;
                var at = @min(taken, limit - 1);
                while (at > 0 and olderCall(waiting, due[at - 1])) : (at -= 1) due[at] = due[at - 1];
                due[at] = waiting;
                if (taken < limit) taken += 1;
            }
        }
        for (due[0..taken], into[0..taken]) |waiting, *pick| pick.* = .{ .session = waiting.session, .operation = waiting.operation };
        return into[0..taken];
    }

    pub fn nextRetryDue(set: *const ReadySet, now_ms: u64, admitted: ?Providers) ?u64 {
        var next: ?u64 = null;
        for (&set.deadlines, 0..) |*vec, bucket| {
            if (admitted) |providers| if (bucket == max_providers or !providers.isSet(bucket)) continue;
            const waiting = vec.slice();
            const after = deadlinesFrom(waiting, now_ms +| 1);
            if (after < waiting.len) next = @min(next orelse waiting[after].due_at_ms, waiting[after].due_at_ms);
        }
        return next;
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
        for (set.retries.slice()) |waiting| count += @intFromBool(set.rowOf(waiting.session) == null and !sorted(set.retrying_ids.slice(), waiting.session));
        return count;
    }

    pub fn matches(kept: *const ReadySet, fresh: *const ReadySet) bool {
        if (kept.sessions.len != fresh.sessions.len) return false;
        for (fresh.sessions.slice()) |entry| {
            const want = &fresh.slots.items[entry.slot].row;
            const have = kept.rowOf(entry.session) orelse return false;
            if (!std.meta.eql(have.*, want.*)) return false;
        }
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(kept.retrying_ids.slice()), std.mem.sliceAsBytes(fresh.retrying_ids.slice()))) return false;
        if (kept.retries.len != fresh.retries.len) return false;
        for (kept.retries.slice(), fresh.retries.slice()) |a, b| if (!std.meta.eql(a, b)) return false;
        return true;
    }

    fn rowOf(set: *const ReadySet, session: Id) ?*const Readiness {
        const at = lowerSession(set.sessions.slice(), session);
        if (at == set.sessions.len or !std.mem.eql(u8, &set.sessions.items[at].session, &session)) return null;
        return &set.slots.items[set.sessions.items[at].slot].row;
    }

    pub fn heldRow(set: *const ReadySet, session: Id) ?Readiness {
        const retrying_at = lowerId(set.retrying_ids.slice(), session);
        const retrying_held = retrying_at < set.retrying_ids.len and std.mem.eql(u8, &set.retrying_ids.items[retrying_at], &session);
        const wait: ?Waiting = for (set.retries.slice()) |waiting| {
            if (std.mem.eql(u8, &waiting.session, &session)) break waiting;
        } else null;
        const stored = set.rowOf(session);
        if (stored == null and !retrying_held and wait == null) return null;
        var row: Readiness = if (stored) |found| found.* else .{ .provider = if (wait) |w| w.provider else null };
        row.retrying = retrying_held;
        row.retry_open = if (wait) |w| .{ .operation = w.operation, .due_at_ms = w.due_at_ms } else null;
        return row;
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
        const targets = targetsOf(set, &.{ .session = undefined, .row = row.* }, 0);
        for (targets.items[0..targets.len]) |target| try target.vec.reserve(gpa, 1);
    }

    fn arrivals(set: *ReadySet, row: *const Readiness, kept: ?*const Slot) [max_targets]u64 {
        var since: [max_targets]u64 = @splat(set.arrival);
        const old = kept orelse return since;
        const before = targetKeys(&old.row);
        for (targetKeys(row), before, &since, old.since) |key, held, *at, kept_at| {
            if (key != null and key == held) at.* = kept_at;
        }
        return since;
    }

    fn indexRow(set: *ReadySet, held: *const Slot, slot: u32) void {
        const targets = targetsOf(set, held, slot);
        for (targets.items[0..targets.len]) |target| {
            target.vec.insertAt(lowerEntry(target.vec.slice(), target.entry), target.entry);
        }
    }

    fn unindexRow(set: *ReadySet, held: *const Slot, slot: u32) void {
        const targets = targetsOf(set, held, slot);
        for (targets.items[0..targets.len]) |target| {
            const at = lowerEntry(target.vec.slice(), target.entry);
            std.debug.assert(at < target.vec.len and entryOrder(target.vec.items[at], target.entry) == .eq);
            target.vec.removeAt(at);
        }
    }
};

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

pub const max_due_picks = 16;

fn admits(admitted: Providers, provider: ?Bucket) bool {
    return if (provider) |bucket| admitted.isSet(bucket) else false;
}

fn deadlineBucket(provider: ?Bucket) usize {
    return if (provider) |bucket| bucket else max_providers;
}

fn deadlinesFrom(items: []const Waiting, due_at_ms: u64) usize {
    return deadlinePosition(items, due_at_ms, @splat(0));
}

fn deadlinePosition(items: []const Waiting, due_at_ms: u64, session: Id) usize {
    var low: usize = 0;
    var high = items.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const before = items[middle].due_at_ms < due_at_ms or
            (items[middle].due_at_ms == due_at_ms and std.mem.order(u8, &items[middle].session, &session) == .lt);
        if (before) low = middle + 1 else high = middle;
    }
    return low;
}

fn olderCall(a: Waiting, b: Waiting) bool {
    return a.operation < b.operation;
}

const WaitingChange = struct {
    items: *Vec(Waiting),
    at: usize,
    member: bool,
    wanted: ?Waiting,

    fn of(items: *Vec(Waiting), session: Id, wanted: ?Waiting) WaitingChange {
        var low: usize = 0;
        var high = items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (std.mem.order(u8, &items.items[middle].session, &session) == .lt) low = middle + 1 else high = middle;
        }
        return .{ .items = items, .at = low, .member = low < items.len and std.mem.eql(u8, &items.items[low].session, &session), .wanted = wanted };
    }

    fn reserve(change: *const WaitingChange, gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
        if (change.wanted != null and !change.member) try change.items.reserve(gpa, 1);
    }

    fn apply(change: *const WaitingChange) void {
        if (change.wanted) |waiting| {
            if (change.member) change.items.items[change.at] = waiting else change.items.insertAt(change.at, waiting);
        } else if (change.member) change.items.removeAt(change.at);
    }
};

const Slot = struct { session: Id, row: Readiness, since: [max_targets]u64 = @splat(0) };
const SessionSlot = struct { session: Id, slot: u32 };
const Entry = struct { since: u64, key: u64, slot: u32 };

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

fn targetKeys(row: *const Readiness) [max_targets]?u64 {
    var keys: [max_targets]?u64 = @splat(null);
    if (row.provider != null) for (std.enums.values(ModelKind)) |kind| {
        keys[@backingInt(kind)] = modelKey(row, kind);
    };
    keys[model_count] = row.declined;
    for (std.enums.values(Lane)) |lane| {
        keys[model_count + 1 + @backingInt(lane)] = if (row.actions.get(lane)) |action| action.key else null;
    }
    return keys;
}

fn targetsOf(set: *ReadySet, held: *const Slot, slot: u32) Targets {
    var targets: Targets = .{};
    for (targetKeys(&held.row), held.since, 0..) |maybe, since, index| {
        const key = maybe orelse continue;
        const vec = if (index < model_count)
            &set.models[index][held.row.provider.?]
        else if (index == model_count)
            &set.declined
        else
            &set.lanes[index - model_count - 1];
        targets.add(vec, .{ .since = since, .key = key, .slot = slot });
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
    if (a.since != b.since) return std.math.order(a.since, b.since);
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
    row.retry_open = if (rng.chance(15)) .{ .operation = rng.next(), .due_at_ms = if (rng.chance(30)) 0 else rng.below(100) } else null;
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

const Running = struct {
    fn excludes(self: Running, _: *const change_ring.Id, operation: u64) bool {
        return self.contains(operation);
    }

    fn contains(_: Running, operation: u64) bool {
        return operation % 3 == 0;
    }
};

const Model = struct {
    rows: [session_count]?Readiness = @splat(null),
    since: [session_count][max_targets]u64 = @splat(@splat(0)),
    arrival: u64 = 0,

    fn apply(model: *Model, index: usize, row: ?Readiness) void {
        const next = normalized(row);
        if (next) |*r| {
            const before: ?[max_targets]?u64 = if (model.rows[index]) |*old| targetKeys(old) else null;
            for (targetKeys(r), &model.since[index], 0..) |key, *since, target| {
                if (key == null or before == null or before.?[target] != key) since.* = model.arrival;
            }
        }
        model.rows[index] = next;
    }

    fn homed(model: *const Model, count: u8, home: u8) Model {
        var view = model.*;
        for (&view.rows, 0..) |*row, index| if (store_slice.home(&sessionId(index), count) != home) {
            row.* = null;
        };
        return view;
    }

    fn earlier(model: *const Model, index: usize, target: usize, key: u64, best: anytype) bool {
        const found = best orelse return true;
        const held = model.since[found.index][found.target];
        const since = model.since[index][target];
        return since < held or (since == held and key < found.key);
    }

    fn pickModel(model: *const Model, kind: ModelKind, admitted: Providers) ?Pick {
        var best: ?struct { index: usize, target: usize, key: u64 } = null;
        for (model.rows, 0..) |maybe, index| {
            const row = maybe orelse continue;
            const provider = row.provider orelse continue;
            if (!admitted.isSet(provider)) continue;
            const key = modelKey(&row, kind) orelse continue;
            if (model.earlier(index, @backingInt(kind), key, best)) best = .{ .index = index, .target = @backingInt(kind), .key = key };
        }
        const found = best orelse return null;
        return .{ .session = sessionId(found.index), .key = found.key };
    }

    fn pickDeclined(model: *const Model) ?Pick {
        var best: ?struct { index: usize, target: usize, key: u64 } = null;
        for (model.rows, 0..) |maybe, index| {
            const row = maybe orelse continue;
            const key = row.declined orelse continue;
            if (model.earlier(index, model_count, key, best)) best = .{ .index = index, .target = model_count, .key = key };
        }
        const found = best orelse return null;
        return .{ .session = sessionId(found.index), .key = found.key };
    }

    fn pickAction(model: *const Model, open: Lanes) ?ActionPick {
        var best: ?struct { index: usize, target: usize, key: u64, lane: Lane, gone: bool } = null;
        for (model.rows, 0..) |maybe, index| {
            const row = maybe orelse continue;
            for (std.enums.values(Lane)) |lane| {
                if (!open.contains(lane)) continue;
                const action = row.actions.get(lane) orelse continue;
                const target = model_count + 1 + @as(usize, @backingInt(lane));
                if (model.earlier(index, target, action.key, best)) {
                    best = .{ .index = index, .target = target, .key = action.key, .lane = lane, .gone = action.gone };
                }
            }
        }
        const found = best orelse return null;
        return .{ .session = sessionId(found.index), .key = found.key, .lane = found.lane, .gone = found.gone };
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
        for (model.rows) |maybe| if (maybe) |row| if (if (row.retry_open) |wait| wait.due_at_ms > 0 else false) return true;
        return false;
    }

    fn waitingAt(model: *const Model, index: usize) ?Waiting {
        const row = model.rows[index] orelse return null;
        const wait = row.retry_open orelse return null;
        return .{ .session = sessionId(index), .operation = wait.operation, .due_at_ms = wait.due_at_ms, .provider = row.provider };
    }

    fn pickDueRetries(model: *const Model, now_ms: u64, admitted: Providers, reach: RetryReach, running: anytype, into: []DueRetry) []DueRetry {
        var taken_rows: [session_count]bool = @splat(false);
        var taken: usize = 0;
        while (taken < @min(into.len, max_due_picks)) : (taken += 1) {
            var best: ?usize = null;
            for (0..session_count) |index| {
                const waiting = model.waitingAt(index) orelse continue;
                if (taken_rows[index] or waiting.due_at_ms > now_ms or (reach == .scheduled and waiting.due_at_ms == 0) or !admits(admitted, waiting.provider) or running.contains(waiting.operation)) continue;
                if (best == null or olderCall(waiting, model.waitingAt(best.?).?)) best = index;
            }
            const index = best orelse break;
            taken_rows[index] = true;
            into[taken] = .{ .session = sessionId(index), .operation = model.waitingAt(index).?.operation };
        }
        return into[0..taken];
    }

    fn nextRetryDue(model: *const Model, now_ms: u64, admitted: Providers) ?u64 {
        var next: ?u64 = null;
        for (0..session_count) |index| {
            const waiting = model.waitingAt(index) orelse continue;
            if (waiting.due_at_ms <= now_ms or !admits(admitted, waiting.provider)) continue;
            next = @min(next orelse waiting.due_at_ms, waiting.due_at_ms);
        }
        return next;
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
    try expectSamePicks(set, model, rng);
    try std.testing.expectEqual(model.retrying(), set.retrying());
    try std.testing.expectEqual(model.retryWaiting(), set.retryWaiting());
    try std.testing.expectEqual(model.len(), set.len());
    const now_ms = rng.below(110);
    const admitted = randomProviders(rng);
    try std.testing.expectEqual(model.nextRetryDue(now_ms, admitted), set.nextRetryDue(now_ms, admitted));
    var held = false;
    var due = false;
    var attempts_running = false;
    for (0..session_count) |index| {
        const waiting = model.waitingAt(index) orelse continue;
        if (!admits(admitted, waiting.provider)) continue;
        held = true;
        due = due or (waiting.due_at_ms > 0 and waiting.due_at_ms <= now_ms);
        attempts_running = attempts_running or waiting.due_at_ms == 0;
    }
    try std.testing.expectEqual(held, set.retryHeld(admitted));
    try std.testing.expectEqual(due, set.retryDue(now_ms, admitted));
    try std.testing.expectEqual(attempts_running, set.attemptsRunning(admitted));
}

fn expectSamePicks(set: *const ReadySet, model: *const Model, rng: *SplitMix) !void {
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
    const now_ms = rng.below(110);
    const admitted = randomProviders(rng);
    var due_found: [max_due_picks + 2]DueRetry = undefined;
    var due_expected: [max_due_picks + 2]DueRetry = undefined;
    const due_width: usize = @intCast(rng.below(due_found.len + 1));
    for (std.enums.values(RetryReach)) |reach| {
        const due = set.pickDueRetries(now_ms, admitted, reach, Running{}, due_found[0..due_width]);
        const due_modelled = model.pickDueRetries(now_ms, admitted, reach, Running{}, due_expected[0..due_width]);
        try std.testing.expectEqual(due_modelled.len, due.len);
        for (due, due_modelled) |a, b| try std.testing.expect(std.meta.eql(a, b));
    }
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
            model = .{ .arrival = model.arrival };
        } else if (rng.chance(20)) {
            set.arrive();
            model.arrival += 1;
        } else {
            const index: usize = @intCast(rng.below(session_count));
            const row = randomRow(&rng);
            try set.apply(std.testing.allocator, sessionId(index), row);
            model.apply(index, row);
        }
        try expectSameState(&set, &model, &rng);
    }
}

test "ready_set partitions by home lane pick what the whole set picks, restricted to each home" {
    const gpa = std.testing.allocator;
    for ([_]u8{ 1, 2, 3, 6, 16 }) |count| {
        var rng: SplitMix = .{ .state = @as(u64, 0x5eed) +% count };
        var whole: ReadySet = .empty;
        defer whole.deinit(gpa);
        var parts: [store_slice.max_count]ReadySet = @splat(ReadySet.empty);
        defer for (parts[0..count]) |*part| part.deinit(gpa);
        var model: Model = .{};
        for (0..operations) |_| {
            if (rng.chance(2)) {
                whole.clear();
                for (parts[0..count]) |*part| part.clear();
                model = .{ .arrival = model.arrival };
            } else if (rng.chance(20)) {
                whole.arrive();
                for (parts[0..count]) |*part| part.arrive();
                model.arrival += 1;
            } else {
                const index: usize = @intCast(rng.below(session_count));
                const row = randomRow(&rng);
                const id = sessionId(index);
                try whole.apply(gpa, id, row);
                try parts[store_slice.home(&id, count)].apply(gpa, id, row);
                model.apply(index, row);
            }
            try expectPartitioned(&whole, parts[0..count], &model, count, &rng);
        }
    }
}

fn expectPartitioned(whole: *const ReadySet, parts: []const ReadySet, model: *const Model, count: u8, rng: *SplitMix) !void {
    var total: usize = 0;
    for (parts, 0..) |*part, home| {
        const homed = model.homed(count, @intCast(home));
        try std.testing.expectEqual(homed.len(), part.len());
        try expectSamePicks(part, &homed, rng);
        total += part.len();
    }
    try std.testing.expectEqual(whole.len(), total);
    try expectSameState(whole, model, rng);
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
        model.apply(index, row);
        try expectSameState(&set, &model, &rng);
    }
}

test "ready_set matches compares retry-only sessions by their full ids" {
    const gpa = std.testing.allocator;
    var kept: ReadySet = .empty;
    defer kept.deinit(gpa);
    var fresh: ReadySet = .empty;
    defer fresh.deinit(gpa);
    const row: Readiness = .{ .provider = 0, .retrying = true };
    try kept.apply(gpa, sessionId(1), row);
    try std.testing.expect(!kept.matches(&fresh));
    try fresh.apply(gpa, sessionId(2), row);
    try std.testing.expect(!kept.matches(&fresh));
    try kept.apply(gpa, sessionId(2), row);
    try fresh.apply(gpa, sessionId(1), row);
    try std.testing.expect(kept.matches(&fresh));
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

test "ready_set admits the continuation that became ready first, whatever its operation id" {
    const Step = struct { arrive: bool, session: u8, continuation: ?u64 };
    const Case = struct { steps: []const Step, order: []const u8 };
    const cases = [_]Case{
        .{ .steps = &.{ .{ .arrive = true, .session = 1, .continuation = 90 }, .{ .arrive = true, .session = 2, .continuation = 10 } }, .order = &.{ 1, 2 } },
        .{ .steps = &.{ .{ .arrive = true, .session = 1, .continuation = 90 }, .{ .arrive = false, .session = 2, .continuation = 10 } }, .order = &.{ 2, 1 } },
        .{ .steps = &.{ .{ .arrive = true, .session = 1, .continuation = 90 }, .{ .arrive = true, .session = 2, .continuation = 10 }, .{ .arrive = true, .session = 1, .continuation = 90 } }, .order = &.{ 1, 2 } },
        .{ .steps = &.{ .{ .arrive = true, .session = 1, .continuation = 90 }, .{ .arrive = true, .session = 2, .continuation = 10 }, .{ .arrive = true, .session = 1, .continuation = 91 } }, .order = &.{ 2, 1 } },
        .{ .steps = &.{ .{ .arrive = true, .session = 1, .continuation = 90 }, .{ .arrive = true, .session = 1, .continuation = null }, .{ .arrive = true, .session = 2, .continuation = 10 }, .{ .arrive = true, .session = 1, .continuation = 90 } }, .order = &.{ 2, 1 } },
    };
    for (cases) |case| {
        var set: ReadySet = .empty;
        defer set.deinit(std.testing.allocator);
        for (case.steps) |step| {
            if (step.arrive) set.arrive();
            try set.apply(std.testing.allocator, sessionId(step.session), .{ .provider = 0, .continuation = step.continuation });
        }
        var picks: [4]Pick = undefined;
        const oldest = set.oldestModels(.continuation, Providers.full, &picks);
        try std.testing.expectEqual(case.order.len, oldest.len);
        for (case.order, oldest) |session, pick| try std.testing.expectEqualSlices(u8, &sessionId(session), &pick.session);
    }
}

test "ready_set withholds only the recovering chat until its last settlement" {
    var order: RecoveryOrder = .{};
    defer order.deinit(std.testing.allocator);
    var set: ReadySet = .empty;
    defer set.deinit(std.testing.allocator);
    set.orderAdmissions(&order);
    for (1..3) |i| {
        var row: Readiness = .{ .provider = 0, .message = i };
        row.actions.set(.bash, .{ .key = i, .gone = false });
        try set.apply(std.testing.allocator, sessionId(i), row);
    }
    try order.order(std.testing.allocator, sessionId(1), 4);
    try order.order(std.testing.allocator, sessionId(1), 9);
    for ([_]usize{ 2, 2, 1 }, 0..) |expected, step| {
        var picks: [1]ActionPick = undefined;
        try std.testing.expectEqualDeep(sessionId(expected), set.pickOldest(.bash, &picks)[0].session);
        try std.testing.expectEqualDeep(sessionId(expected), set.pickModel(.message, Providers.full).?.session);
        if (step < 2) {
            try std.testing.expectEqual(4, order.through(sessionId(1)).?);
            order.recovered(std.testing.allocator, sessionId(1));
        }
    }
    try std.testing.expectEqual(0, order.positions.capacity());
}
