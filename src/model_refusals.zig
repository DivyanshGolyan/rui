const std = @import("std");
const connection = @import("connection.zig");
const model_capability = @import("model_capability.zig");
const Bounded = @import("bounded.zig").Bounded;
const Self = @This();

// Host memory only: a restart forgets every refusal, so the table is never persisted.
pub const Model = Bounded(model_capability.max_model_bytes);
pub const capacity = 32;

pub const Entry = struct {
    connection: connection.Name,
    model: Model,
    epoch: u64,
};

entries: [capacity]Entry = undefined,
len: usize = 0,

// A failed turn with provider_model_unavailable is the only evidence of a refusal.
// A full table drops the new refusal: the pair then reads as unknown, which is the safe side.
pub fn observe(self: *Self, name: connection.Name, model: []const u8, epoch: u64) void {
    if (self.index(name, model)) |found| {
        self.entries[found].epoch = epoch;
        return;
    }
    if (self.len == capacity) return;
    var entry: Entry = .{ .connection = name, .model = .{}, .epoch = epoch };
    entry.model.set(model) catch return;
    self.entries[self.len] = entry;
    self.len += 1;
}

// A successful turn of the pair clears the refusal only at the epoch the refusal was observed at:
// a stale success from an older owner cannot clear a refusal observed under the current one.
pub fn succeed(self: *Self, name: connection.Name, model: []const u8, epoch: u64) void {
    const found = self.index(name, model) orelse return;
    if (self.entries[found].epoch != epoch) return;
    self.len -= 1;
    self.entries[found] = self.entries[self.len];
}

// The refusal holds only while the connection is still at the epoch it was observed at.
pub fn refused(self: *const Self, name: connection.Name, model: []const u8, current_epoch: u64) bool {
    const found = self.index(name, model) orelse return false;
    return self.entries[found].epoch == current_epoch;
}

fn index(self: *const Self, name: connection.Name, model: []const u8) ?usize {
    for (self.entries[0..self.len], 0..) |entry, found| {
        if (entry.connection.eql(name) and entry.model.eql(model)) return found;
    }
    return null;
}

test "MRF-1 a refusal is observed for its pair at its epoch and nowhere else" {
    var refusals: Self = .{};
    const work = connection.Name.parse("work").?;
    const home = connection.Name.parse("home").?;

    try std.testing.expect(!refusals.refused(work, "gpt-a", 1));
    refusals.observe(work, "gpt-a", 1);
    try std.testing.expect(refusals.refused(work, "gpt-a", 1));
    try std.testing.expect(!refusals.refused(work, "gpt-b", 1));
    try std.testing.expect(!refusals.refused(home, "gpt-a", 1));
}

test "MRF-2 a later success of the pair clears only that pair" {
    var refusals: Self = .{};
    const work = connection.Name.parse("work").?;
    const home = connection.Name.parse("home").?;
    refusals.observe(work, "gpt-a", 1);
    refusals.observe(work, "gpt-b", 1);
    refusals.observe(home, "gpt-a", 1);

    refusals.succeed(work, "gpt-a", 1);
    try std.testing.expect(!refusals.refused(work, "gpt-a", 1));
    try std.testing.expect(refusals.refused(work, "gpt-b", 1));
    try std.testing.expect(refusals.refused(home, "gpt-a", 1));

    refusals.succeed(work, "gpt-a", 1);
    refusals.succeed(work, "never-refused", 1);
    try std.testing.expectEqual(@as(usize, 2), refusals.len);
}

test "MRF-2b a success at another epoch than the refusal's observed epoch leaves the refusal standing" {
    var refusals: Self = .{};
    const work = connection.Name.parse("work").?;
    refusals.observe(work, "gpt-a", 2);

    refusals.succeed(work, "gpt-a", 1);
    try std.testing.expect(refusals.refused(work, "gpt-a", 2));
    try std.testing.expectEqual(@as(usize, 1), refusals.len);

    refusals.succeed(work, "gpt-a", 2);
    try std.testing.expect(!refusals.refused(work, "gpt-a", 2));
    try std.testing.expectEqual(@as(usize, 0), refusals.len);
}

test "MRF-3 a connection epoch change ends the refusal until a new one is observed" {
    var refusals: Self = .{};
    const work = connection.Name.parse("work").?;
    refusals.observe(work, "gpt-a", 1);

    try std.testing.expect(!refusals.refused(work, "gpt-a", 2));
    refusals.observe(work, "gpt-a", 2);
    try std.testing.expect(refusals.refused(work, "gpt-a", 2));
    try std.testing.expect(!refusals.refused(work, "gpt-a", 1));
    try std.testing.expectEqual(@as(usize, 1), refusals.len);
}

test "MRF-4 a Host restart forgets every refusal" {
    var before: Self = .{};
    const work = connection.Name.parse("work").?;
    before.observe(work, "gpt-a", 1);
    try std.testing.expect(before.refused(work, "gpt-a", 1));

    const after: Self = .{};
    try std.testing.expect(!after.refused(work, "gpt-a", 1));
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "MRF-5 a full table drops a new refusal and reads the pair as unknown" {
    var refusals: Self = .{};
    var buffer: [16]u8 = undefined;
    for (0..capacity) |ordinal| {
        const model = try std.fmt.bufPrint(&buffer, "model-{d}", .{ordinal});
        refusals.observe(connection.Name.parse("work").?, model, 1);
    }
    const work = connection.Name.parse("work").?;
    refusals.observe(work, "overflow", 1);
    try std.testing.expectEqual(@as(usize, capacity), refusals.len);
    try std.testing.expect(!refusals.refused(work, "overflow", 1));
    try std.testing.expect(refusals.refused(work, "model-0", 1));
}

test "MRF-6 re-observing a pair replaces its epoch without a second entry" {
    var refusals: Self = .{};
    const work = connection.Name.parse("work").?;
    refusals.observe(work, "gpt-a", 1);
    refusals.observe(work, "gpt-a", 3);
    try std.testing.expectEqual(@as(usize, 1), refusals.len);
    try std.testing.expect(refusals.refused(work, "gpt-a", 3));
}
