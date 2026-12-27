const std = @import("std");
const workflow = @import("github_workflow_attempt.zig");

const Attempt = workflow.Attempt;
const Key = Attempt.Key;
const Allocator = std.mem.Allocator;

const Plan = struct {
    due: []Key,
    current: []const usize,
    retained: []Key,
};

pub fn Baseline(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        const Index = std.math.IntFittingRange(0, capacity);
        const Run = struct {
            latest: ?Index = null,
            completed: ?Index = null,
            listed: ?workflow.AttemptNumber = null,

            fn remember(self: *Run, previous: []const Attempt, i: usize) void {
                const entry = previous[i];
                if (self.latest == null or before(previous[self.latest.?], entry)) self.latest = @intCast(i);
                if (entry.status != .completed) return;
                if (self.completed == null or before(previous[self.completed.?], entry)) self.completed = @intCast(i);
            }

            fn owesExact(self: Run, i: usize, entry: Attempt) bool {
                if (entry.status == .completed) return false;
                if (entry.superseded or self.latest.? != i) return true;
                const number = self.listed orelse return false;
                return @backingInt(entry.key.number) < @backingInt(number);
            }

            const Choice = union(enum) { listed, prior: Key, exact };

            fn choose(self: *Run, previous: []const Attempt, entry: Attempt) Choice {
                const latest = self.latest orelse return .listed;
                const old = previous[latest];
                const advances = before(old, entry);
                if (!advances and self.owesExact(latest, old)) return .exact;
                if (advances or (old.key.number == entry.key.number and old.status != .completed)) {
                    if (entry.status == .completed) self.completed = null;
                    return .listed;
                }
                if (old.status == .completed) self.completed = null;
                return .{ .prior = old.key };
            }
        };

        head: ?workflow.Digest = null,
        previous: []const Attempt = &.{},
        positions: std.AutoHashMapUnmanaged(Key, Index) = .empty,

        pub fn restore(a: Allocator, head: ?workflow.Digest, previous: []const Attempt) !Self {
            if (previous.len > capacity) return error.ObservationLimit;
            var result: Self = .{ .head = head, .previous = previous };
            try result.positions.ensureTotalCapacity(a, @intCast(previous.len));
            for (previous, 0..) |entry, i| {
                const slot = result.positions.getOrPutAssumeCapacity(entry.key);
                if (slot.found_existing) return error.DuplicateIdentity;
                slot.value_ptr.* = @intCast(i);
            }
            return result;
        }

        pub fn position(self: *const Self, key: Key) usize {
            return self.positions.get(key).?;
        }

        pub fn plan(self: *const Self, a: Allocator, head: ?workflow.Digest, current: []const Attempt) !Plan {
            if (current.len > capacity) return error.CapacityExceeded;
            const previous = if (std.meta.eql(self.head, head)) self.previous else &.{};
            var runs: std.AutoHashMapUnmanaged(workflow.RunId, Run) = .empty;
            try runs.ensureTotalCapacity(a, @intCast(previous.len + current.len));
            for (previous, 0..) |entry, i| {
                const run = (try runs.getOrPutValue(a, entry.key.run, .{})).value_ptr;
                run.remember(previous, i);
            }
            for (current) |entry| {
                const run = (try runs.getOrPutValue(a, entry.key.run, .{})).value_ptr;
                if (run.listed != null) return error.ConflictingCurrentAttempts;
                run.listed = entry.key.number;
            }

            const keys = try a.alloc(Key, previous.len);
            var due: std.ArrayList(Key) = .initBuffer(keys);
            for (previous, 0..) |entry, i| {
                if (runs.get(entry.key.run).?.owesExact(i, entry)) due.appendAssumeCapacity(entry.key);
            }
            var retained: std.ArrayList(Key) = .initBuffer(keys[due.items.len..]);
            var selected: std.ArrayList(usize) = .initBuffer(try a.alloc(usize, current.len));
            for (current, 0..) |entry, i| {
                const run = runs.getPtr(entry.key.run).?;
                switch (run.choose(previous, entry)) {
                    .listed => selected.appendAssumeCapacity(i),
                    .prior => |key| retained.appendAssumeCapacity(key),
                    .exact => {},
                }
            }
            const required = due.items.len + selected.items.len;
            if (required + retained.items.len > capacity) return error.CapacityExceeded;
            if (head != null) {
                for (previous, 0..) |entry, i| {
                    if (required + retained.items.len == capacity) break;
                    const latest = runs.get(entry.key.run).?.completed orelse continue;
                    if (latest != i) continue;
                    retained.appendAssumeCapacity(entry.key);
                }
            }
            return .{ .due = due.items, .current = selected.items, .retained = retained.items };
        }
    };
}

fn before(a: Attempt, b: Attempt) bool {
    return @backingInt(a.key.number) < @backingInt(b.key.number);
}

fn fixture(run: u64, number: u32, status: Attempt.Status, conclusion: ?Attempt.Conclusion) Attempt {
    return .{ .key = .{ .run = @fromBackingInt(run), .number = @fromBackingInt(number) }, .status = status, .conclusion = conclusion };
}

test "PRW-ACTIONS restore accepts complete checkpoints atomically and forgets other heads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Tracker = Baseline(2);
    const head: workflow.Digest = @splat(1);
    const other: workflow.Digest = @splat(2);
    var first = fixture(7, 1, .in_progress, null);
    first.superseded = true;
    const second = fixture(7, 2, .completed, .failure);
    const third = fixture(7, 3, .completed, .success);
    const empty = try Tracker.restore(a, head, &.{});
    try std.testing.expectEqual(0, (try empty.plan(a, head, &.{second})).due.len);
    const encoded = try std.json.Stringify.valueAlloc(a, [_]Attempt{ first, second }, .{});
    const saved = try std.json.parseFromSliceLeaky([]Attempt, a, encoded, .{});
    const tracker = try Tracker.restore(a, head, saved);
    try std.testing.expectError(error.ObservationLimit, Tracker.restore(a, head, &.{ first, second, third }));
    try std.testing.expectError(error.DuplicateIdentity, Tracker.restore(a, head, &.{ second, second }));
    const retry = try tracker.plan(a, head, &.{});
    try std.testing.expectEqualDeep(@as([]const Key, &.{first.key}), retry.due);
    try std.testing.expectEqualDeep(@as([]const Key, &.{second.key}), retry.retained);
    const changed = try tracker.plan(a, other, &.{first});
    try std.testing.expectEqual(1, changed.current.len);
    try std.testing.expectEqual(0, changed.retained.len);
    try std.testing.expectEqual(0, changed.due.len);
}

test "PRW-ACTIONS one slot per current or superseded key leaves no space for stale attempts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head: workflow.Digest = @splat(3);
    const older = fixture(4, 1, .completed, .success);
    var pending = fixture(4, 2, .queued, null);
    const next = fixture(4, 3, .in_progress, null);
    const other = fixture(5, 1, .completed, .failure);
    const Tracker = Baseline(2);
    const original = try Tracker.restore(a, head, &.{pending});
    try std.testing.expectError(error.ConflictingCurrentAttempts, original.plan(a, head, &.{ pending, next }));
    try std.testing.expectError(error.CapacityExceeded, original.plan(a, head, &.{ next, other }));
    const advanced = try original.plan(a, head, &.{next});
    try std.testing.expectEqualDeep(@as([]const Key, &.{pending.key}), advanced.due);
    try std.testing.expectEqual(1, advanced.current.len);
    pending.superseded = true;
    const restored = try Tracker.restore(a, head, &.{pending});
    for ([_]Attempt{ older, pending, fixture(4, 2, .completed, .failure) }) |listed| {
        const result = try restored.plan(a, head, &.{ listed, other });
        try std.testing.expectEqualDeep(@as([]const usize, &.{1}), result.current);
        try std.testing.expectEqualDeep(@as([]const Key, &.{pending.key}), result.due);
        try std.testing.expectEqual(0, result.retained.len);
    }
}

test "PRW-ACTIONS keep only the latest completion per run and yield space to new work" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head: workflow.Digest = @splat(5);
    const old = fixture(1, 1, .completed, .failure);
    const latest = fixture(1, 2, .completed, .success);
    const tracker = try Baseline(2).restore(a, head, &.{ latest, old });
    const missing = try tracker.plan(a, head, &.{});
    try std.testing.expectEqualDeep(@as([]const Key, &.{latest.key}), missing.retained);
    try std.testing.expectEqual(0, missing.due.len);
    const next = try tracker.plan(a, head, &.{fixture(1, 4, .in_progress, null)});
    try std.testing.expectEqual(1, next.current.len);
    try std.testing.expectEqualDeep(@as([]const Key, &.{latest.key}), next.retained);
    const active = try Baseline(2).restore(a, head, &.{ fixture(1, 4, .in_progress, null), latest });
    const done = try active.plan(a, head, &.{fixture(1, 4, .completed, .success)});
    try std.testing.expectEqual(1, done.current.len);
    try std.testing.expectEqual(0, done.retained.len);
    const full = try tracker.plan(a, head, &.{ fixture(2, 1, .queued, null), fixture(3, 1, .queued, null) });
    try std.testing.expectEqual(2, full.current.len);
    try std.testing.expectEqual(0, full.retained.len);
}
