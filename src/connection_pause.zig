//! Rate-limit pauses per connection: a 429 holds a connection until its deadline, and model
//! admission skips every Session on a held connection. Deadlines live in memory only; a restarted
//! Host forgets them and the next 429 sets one again.
const std = @import("std");
const connection = @import("connection.zig");
const provider_route = @import("provider_route.zig");

/// What model admission may send to: a served connection that no pause holds.
pub const Gate = struct {
    served: *const provider_route.Served,
    pauses: *const Pauses,

    pub fn of(served: *const provider_route.Served, pauses: *const Pauses) Gate {
        return .{ .served = served, .pauses = pauses };
    }

    pub fn admits(self: Gate, name: []const u8) bool {
        return self.served.route(name) != .unserved and !self.pauses.holds(name);
    }
};

pub const none: Pauses = .{};

pub const Pauses = struct {
    held: [connection.max_served]Held = undefined,
    len: usize = 0,
    /// Counts every pause that starts, moves later, lifts or ends, so an idle loop knows admission's
    /// answer may have changed with no commit.
    pacing: u64 = 0,

    const Held = struct { name: connection.Name, until_ms: i64 };

    /// Holds `name` until `until_ms`; a later pause keeps the later deadline.
    pub fn pause(self: *Pauses, name: []const u8, until_ms: i64) void {
        if (self.find(name)) |index| {
            if (until_ms <= self.held[index].until_ms) return;
            self.held[index].until_ms = until_ms;
        } else {
            const parsed = connection.Name.parse(name) orelse return;
            if (self.len == self.held.len) return;
            self.held[self.len] = .{ .name = parsed, .until_ms = until_ms };
            self.len += 1;
        }
        self.pacing +%= 1;
    }

    /// Ends `name`'s pause early, after the connection answers.
    pub fn lift(self: *Pauses, name: []const u8) void {
        self.remove(self.find(name) orelse return);
    }

    /// Ends every pause whose deadline is at or before `now_ms`.
    pub fn release(self: *Pauses, now_ms: i64) void {
        var index: usize = 0;
        while (index < self.len) {
            if (self.held[index].until_ms <= now_ms) self.remove(index) else index += 1;
        }
    }

    pub fn holds(self: *const Pauses, name: []const u8) bool {
        return self.find(name) != null;
    }

    /// The earliest deadline still held, which the loop wakes at.
    pub fn nextEnd(self: *const Pauses) ?i64 {
        var earliest: ?i64 = null;
        for (self.held[0..self.len]) |each| earliest = if (earliest) |at| @min(at, each.until_ms) else each.until_ms;
        return earliest;
    }

    fn find(self: *const Pauses, name: []const u8) ?usize {
        for (self.held[0..self.len], 0..) |each, index| if (std.mem.eql(u8, each.name.slice(), name)) return index;
        return null;
    }

    fn remove(self: *Pauses, index: usize) void {
        self.len -= 1;
        self.held[index] = self.held[self.len];
        self.pacing +%= 1;
    }
};

test "a pause holds its connection until its deadline, a later pause moves it, and a lift ends it early" {
    var pauses: Pauses = .{};
    pauses.pause("codex", 5000);
    pauses.pause("codex", 4000);
    try std.testing.expectEqual(@as(?i64, 5000), pauses.nextEnd());
    pauses.release(4999);
    try std.testing.expect(pauses.holds("codex"));
    pauses.release(5000);
    try std.testing.expect(!pauses.holds("codex"));
    try std.testing.expectEqual(@as(?i64, null), pauses.nextEnd());
    pauses.pause("codex", 9000);
    pauses.lift("codex");
    try std.testing.expect(!pauses.holds("codex"));
}

test "release ends only due pauses, keeps the earliest deadline left, and pacing counts every change and nothing else" {
    var pauses: Pauses = .{};
    const before = pauses.pacing;
    pauses.release(1000);
    pauses.lift("codex");
    pauses.pause("codex", 9000);
    pauses.pause("openai", 7000);
    pauses.pause("codex", 8000);
    try std.testing.expectEqual(before + 2, pauses.pacing);
    pauses.release(7000);
    try std.testing.expect(!pauses.holds("openai"));
    try std.testing.expect(pauses.holds("codex"));
    try std.testing.expectEqual(@as(?i64, 9000), pauses.nextEnd());
    pauses.pause("codex", 9500);
    pauses.release(9500);
    try std.testing.expectEqual(before + 5, pauses.pacing);
    try std.testing.expectEqual(@as(?i64, null), pauses.nextEnd());
}

test "a paused connection stays served but is not admitted, and other connections are unaffected" {
    const served = provider_route.builtIns(.endpoint);
    var pauses: Pauses = .{};
    const gate: Gate = .of(&served, &pauses);
    try std.testing.expect(gate.admits("codex"));
    pauses.pause("codex", 5000);
    try std.testing.expect(!gate.admits("codex"));
    try std.testing.expectEqual(provider_route.Route.endpoint, served.route("codex"));
    try std.testing.expect(gate.admits("openai"));
    try std.testing.expect(!gate.admits("nope"));
    pauses.release(5000);
    try std.testing.expect(gate.admits("codex"));
}
