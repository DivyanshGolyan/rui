const std = @import("std");
const workflow = @import("github_workflow_attempt.zig");

const Attempt = workflow.Attempt;
const Key = Attempt.Key;

/// Owned by the watch for one PR. Complete samples contain at most one current,
/// attributed attempt per run. Partial samples cannot seed or advance it.
/// Capacity counts observed attempt keys per head. Overflow leaves the prior
/// baseline intact so the Watch can report Actions coverage as incomplete.
pub fn Baseline(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        const Error = error{ CapacityExceeded, ConflictingCurrentAttempts };

        pub const empty: Self = .{ .len = 0 };

        head: ?workflow.Digest = null,
        entries: [capacity]Attempt = undefined,
        len: usize = 0,

        pub fn init(self: *Self) void {
            self.selectHead(null);
        }

        /// Binds an empty baseline so the next complete sample can emit changes.
        pub fn seedHead(self: *Self, head: workflow.Digest) void {
            self.selectHead(head);
        }

        pub fn hasHead(self: *const Self, head: workflow.Digest) bool {
            return if (self.head) |saved| std.mem.eql(u8, &saved, &head) else false;
        }

        pub fn dueKeyCapacity(self: *const Self, head: workflow.Digest) usize {
            return self.forHead(head).len;
        }

        /// Returns the due keys in caller-owned storage of at least dueKeyCapacity.
        /// A request remains due until its terminal answer lands.
        pub fn dueKeys(self: *const Self, head: workflow.Digest, coverage: workflow.Coverage, current: []const Attempt, storage: []Key) Error![]const Key {
            if (coverage == .partial) return storage[0..0];
            const previous = self.forHead(head);
            try validateAdmission(previous, current);
            std.debug.assert(storage.len >= previous.len);
            var len: usize = 0;
            for (previous) |entry| {
                if (!owesExact(previous, current, entry)) continue;
                storage[len] = entry.key;
                len += 1;
            }
            return storage[0..len];
        }

        fn validateAdmission(previous: []const Attempt, current: []const Attempt) Error!void {
            var total = previous.len;
            for (current, 0..) |row, i| {
                if (findRun(current[0..i], row.key.run) != null) return error.ConflictingCurrentAttempts;
                if (!isStale(previous, row.key) and find(previous, row.key) == null) {
                    if (total == capacity) return error.CapacityExceeded;
                    total += 1;
                }
            }
        }

        fn owesExact(previous: []const Attempt, current: []const Attempt, entry: Attempt) bool {
            if (entry.status == .completed) return false;
            if (findRun(current, entry.key.run)) |row| {
                if (before(entry.key, row.key)) return true;
            }
            return isStale(previous, entry.key);
        }

        /// Reduces a complete sample and the exact replies the fetch owner has
        /// validated against the requested key and immutable run identity.
        /// Exact terminal replies are emitted before the current list changes.
        /// The caller stages the returned events in the Watch's existing delivery path.
        pub fn observe(self: *Self, head: workflow.Digest, coverage: workflow.Coverage, current: []const Attempt, exact: []const Attempt, events: []Attempt) Error![]const Attempt {
            const same_head = self.hasHead(head);
            if (coverage == .partial) {
                if (!same_head) self.init();
                return events[0..0];
            }
            try validateAdmission(self.forHead(head), current);
            std.debug.assert(events.len >= @min(capacity, current.len + exact.len));
            if (!same_head) self.seedHead(head);
            var emitted: usize = 0;
            // Replies keep their keys, so applying one cannot change which other keys are owed.
            if (exact.len != 0) {
                const previous = self.entries[0..self.len];
                for (previous) |*entry| {
                    const reply = terminalReply(exact, entry.key) orelse continue;
                    if (!owesExact(previous, current, entry.*)) continue;
                    entry.* = reply;
                    events[emitted] = reply;
                    emitted += 1;
                }
            }
            // A due key is older than the current key for its run. Therefore
            // exact and current events together can emit at most once per slot.
            for (current) |row| {
                const rows = self.entries[0..self.len];
                if (isStale(rows, row.key)) continue;
                if (find(rows, row.key)) |i| {
                    const previous = &self.entries[i];
                    if (previous.status == .completed or std.meta.eql(previous.*, row)) continue;
                    previous.* = row;
                } else {
                    self.entries[self.len] = row;
                    self.len += 1;
                }
                if (same_head) {
                    events[emitted] = row;
                    emitted += 1;
                }
            }
            return events[0..emitted];
        }

        fn selectHead(self: *Self, head: ?workflow.Digest) void {
            self.head = head;
            self.len = 0;
        }

        fn forHead(self: *const Self, head: workflow.Digest) []const Attempt {
            if (self.hasHead(head)) return self.entries[0..self.len];
            return &.{};
        }

        fn find(entries: []const Attempt, key: Key) ?usize {
            for (entries, 0..) |entry, i| if (std.meta.eql(entry.key, key)) return i;
            return null;
        }

        fn isStale(entries: []const Attempt, key: Key) bool {
            for (entries) |entry| {
                if (entry.key.run == key.run and before(key, entry.key)) return true;
            }
            return false;
        }
    };
}

fn before(a: Key, b: Key) bool {
    return @backingInt(a.number) < @backingInt(b.number);
}

fn findRun(attempts: []const Attempt, run: workflow.RunId) ?Attempt {
    for (attempts) |attempt| if (attempt.key.run == run) return attempt;
    return null;
}

fn terminalReply(exact: []const Attempt, key: Key) ?Attempt {
    var result: ?Attempt = null;
    for (exact) |reply| {
        if (!std.meta.eql(reply.key, key)) continue;
        if (reply.status != .completed or reply.conclusion == null) continue;
        if (result) |prior| if (!std.meta.eql(prior, reply)) return null;
        result = reply;
    }
    return result;
}

fn fixture(run: u64, number: u32, status: Attempt.Status, conclusion: ?Attempt.Conclusion) Attempt {
    return .{ .key = .{ .run = @fromBackingInt(run), .number = @fromBackingInt(number) }, .status = status, .conclusion = conclusion };
}

test "PRW-ACTIONS baseline emits independently observed attempts once and reads only superseded pending keys" {
    var baseline: Baseline(8) = undefined;
    baseline.init();
    var due_storage: [8]Key = undefined;
    var events: [8]Attempt = undefined;
    const head: workflow.Digest = @splat(1);
    const pending = fixture(46859965472, 1, .in_progress, null);
    const failure = fixture(46859965472, 1, .completed, .failure);
    const success = fixture(46859965472, 2, .completed, .success);
    const skipped_number = fixture(46859965472, 4, .completed, .cancelled);
    const late = fixture(2, 2, .completed, .success);
    const initial = try baseline.dueKeys(head, .complete, &.{pending}, due_storage[0..baseline.dueKeyCapacity(head)]);
    try std.testing.expectEqual(@as(usize, 0), initial.len);
    try std.testing.expectEqual(@as(usize, 0), (try baseline.observe(head, .complete, &.{pending}, &.{}, &events)).len);
    const stable = try baseline.dueKeys(head, .complete, &.{pending}, due_storage[0..baseline.dueKeyCapacity(head)]);
    try std.testing.expectEqual(@as(usize, 0), stable.len);
    const advanced = try baseline.dueKeys(head, .complete, &.{ success, late }, due_storage[0..baseline.dueKeyCapacity(head)]);
    try std.testing.expectEqualDeep(@as([]const Key, &.{pending.key}), advanced);
    try std.testing.expectEqualDeep(@as([]const Attempt, &.{ failure, success, late }), try baseline.observe(head, .complete, &.{ success, late }, &.{failure}, &events));
    const jumped = try baseline.dueKeys(head, .complete, &.{skipped_number}, due_storage[0..baseline.dueKeyCapacity(head)]);
    try std.testing.expectEqual(@as(usize, 0), jumped.len);
    try std.testing.expectEqualDeep(@as([]const Attempt, &.{skipped_number}), try baseline.observe(head, .complete, &.{skipped_number}, &.{failure}, &events));
    try std.testing.expectEqual(@as(usize, 0), (try baseline.observe(head, .complete, &.{ success, late }, &.{failure}, &events)).len);
}

test "PRW-ACTIONS exact read failures retain due work across missing and partial lists until completion" {
    var baseline: Baseline(4) = undefined;
    baseline.init();
    var due_storage: [4]Key = undefined;
    var events: [4]Attempt = undefined;
    const head: workflow.Digest = @splat(2);
    const pending = fixture(4, 1, .queued, null);
    const rerun = fixture(4, 2, .in_progress, null);
    const failure = fixture(4, 1, .completed, .failure);
    const conflicting = fixture(4, 1, .completed, .success);
    const wrong_run = fixture(5, 1, .completed, .failure);
    const success = fixture(4, 2, .completed, .success);
    _ = try baseline.observe(head, .complete, &.{pending}, &.{}, &events);
    const partial = try baseline.dueKeys(head, .partial, &.{rerun}, due_storage[0..baseline.dueKeyCapacity(head)]);
    try std.testing.expectEqual(@as(usize, 0), partial.len);
    try std.testing.expectEqual(@as(usize, 0), (try baseline.observe(head, .partial, &.{rerun}, &.{failure}, &events)).len);
    const still_stable = try baseline.dueKeys(head, .complete, &.{pending}, due_storage[0..baseline.dueKeyCapacity(head)]);
    try std.testing.expectEqual(@as(usize, 0), still_stable.len);
    try std.testing.expectEqualDeep(@as([]const Attempt, &.{rerun}), try baseline.observe(head, .complete, &.{rerun}, &.{ pending, wrong_run }, &events));
    const missing = try baseline.dueKeys(head, .complete, &.{}, due_storage[0..baseline.dueKeyCapacity(head)]);
    try std.testing.expectEqualDeep(@as([]const Key, &.{pending.key}), missing);
    try std.testing.expectEqual(@as(usize, 0), (try baseline.observe(head, .complete, &.{pending}, &.{ failure, conflicting }, &events)).len);
    try std.testing.expectEqualDeep(@as([]const Attempt, &.{ failure, success }), try baseline.observe(head, .complete, &.{success}, &.{failure}, &events));
    const confirmed = try baseline.dueKeys(head, .complete, &.{success}, due_storage[0..baseline.dueKeyCapacity(head)]);
    try std.testing.expectEqual(@as(usize, 0), confirmed.len);
}

test "PRW-ACTIONS baseline bounds are atomic and the first complete sample of each head seeds silently" {
    var baseline: Baseline(1) = undefined;
    baseline.init();
    var due_storage: [1]Key = undefined;
    var events: [1]Attempt = undefined;
    const head: workflow.Digest = @splat(3);
    const next_head: workflow.Digest = @splat(4);
    const pending = fixture(4, 1, .in_progress, null);
    const done = fixture(4, 1, .completed, .failure);
    const rerun = fixture(4, 2, .completed, .success);
    _ = try baseline.observe(head, .complete, &.{pending}, &.{}, &events);
    try std.testing.expectError(error.CapacityExceeded, baseline.dueKeys(head, .complete, &.{rerun}, due_storage[0..baseline.dueKeyCapacity(head)]));
    try std.testing.expectError(error.ConflictingCurrentAttempts, baseline.observe(head, .complete, &.{ pending, rerun }, &.{}, &events));
    try std.testing.expectError(error.CapacityExceeded, baseline.observe(head, .complete, &.{rerun}, &.{done}, &events));
    try std.testing.expectEqualDeep(@as([]const Attempt, &.{done}), try baseline.observe(head, .complete, &.{done}, &.{}, &events));
    _ = try baseline.observe(next_head, .partial, &.{rerun}, &.{}, &events);
    try std.testing.expectEqual(@as(usize, 0), (try baseline.observe(next_head, .complete, &.{rerun}, &.{done}, &events)).len);
    try std.testing.expectEqual(@as(usize, 0), (try baseline.observe(head, .complete, &.{pending}, &.{}, &events)).len);
}

test "PRW-ACTIONS an explicitly seeded empty head emits its first admitted attempt" {
    var baseline: Baseline(1) = undefined;
    baseline.init();
    var events: [1]Attempt = undefined;
    const head: workflow.Digest = @splat(5);
    const done = fixture(4, 1, .completed, .failure);
    try std.testing.expect(!baseline.hasHead(head));
    baseline.seedHead(head);
    try std.testing.expect(baseline.hasHead(head));
    try std.testing.expectEqualDeep(@as([]const Attempt, &.{done}), try baseline.observe(head, .complete, &.{done}, &.{}, &events));
}
