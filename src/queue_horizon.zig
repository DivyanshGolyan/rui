//! The Host queue the chat shows: the newest aggregate a read brought, and the fence that keeps an
//! older aggregate from covering rows the feed already attached. Pure: no allocator, no I/O.

const std = @import("std");
const Queued = @import("activity_facts.zig").Queued;
const queue_lifecycle = @import("queue_lifecycle.zig");
const queued_line = @import("queued_line.zig");

const Self = @This();
/// The furthest position the shown queue accounts for, by an attached row or an adopted aggregate.
through: u64 = 0,
queued: Queued = .{},
/// The newest queued Message's line, kept until a newer aggregate brings another.
line: ?queued_line.Shown = null,

pub const Event = union(enum) {
    /// An opening read replaces the feed: nothing is attached and nothing shows queued.
    opening,
    /// The feed attached a row that ends a queued Message at this position.
    terminal: u64,
    /// A read landed the Host's queue aggregate, valid through `cutoff`.
    landed: struct { cutoff: ?u64, queued: Queued, line: ?queued_line.Shown },
};

pub fn update(self: *Self, event: Event) void {
    switch (event) {
        .opening => {
            self.through = 0;
            self.queued = .{};
        },
        .terminal => |position| if (self.attach(position)) {
            self.queued = .{};
        },
        .landed => |landed| if (if (landed.cutoff) |cutoff| self.adopt(cutoff) else false) {
            self.queued = landed.queued;
            if (landed.line) |shown| self.line = shown;
        },
    }
}

/// The queue the chat shows, or null when nothing waits.
pub fn facts(self: *const Self) ?queue_lifecycle.Queue {
    if (self.queued.count == 0) return null;
    return .{ .count = self.queued.count, .oldest = self.queued.oldest_position, .newest = self.queued.newest_admission, .position = self.queued.newest_position, .line_matches = self.line != null and self.line.?.admission == self.queued.newest_admission };
}

/// What the queue row says for how the submission presents the durable queue.
pub fn waiting(self: *const Self, durable: queue_lifecycle.Durable) ?queued_line.Waiting {
    return switch (durable) {
        .none => null,
        .line => .{ .line = self.line.?.line.slice(), .count = self.queued.count },
        .summary => |count| .{ .line = "in Host queue", .count = count },
    };
}

/// The admission of the line the chat holds, so a read sends it again only when it changed.
pub fn lineAdmission(self: *const Self) u64 {
    return if (self.line) |shown| shown.admission else 0;
}

fn attach(self: *Self, position: u64) bool {
    if (position <= self.through) return false;
    self.through = position;
    return true;
}

fn adopt(self: *Self, cutoff: u64) bool {
    if (cutoff < self.through) return false;
    self.through = cutoff;
    return true;
}

test "SUI-166 an aggregate is adopted only at or beyond what the attached rows and the held aggregate cover" {
    for ([_]u64{ 0, 1, 20, 40 }) |floor| for ([_]u64{ 0, 1, 20, 40 }) |cutoff| {
        var state: Self = .{};
        _ = state.attach(floor);
        try std.testing.expectEqual(cutoff >= floor, state.adopt(cutoff));
        if (cutoff >= floor) {
            try std.testing.expect(!state.attach(floor));
            try std.testing.expectEqual(floor + 1 > cutoff, state.attach(floor + 1));
        }
    };
    var state: Self = .{};
    try std.testing.expect(state.adopt(50));
    try std.testing.expect(!state.adopt(49));
    try std.testing.expect(state.adopt(51));
    try std.testing.expect(!state.attach(50));
    try std.testing.expect(state.attach(52));
    try std.testing.expect(!state.adopt(51));
    try std.testing.expect(state.adopt(52));
}

test "the queue the chat shows follows the opening, terminal rows and adopted aggregates" {
    var line: queued_line.Line = .{};
    try line.set("still waiting");
    const waiting_line: queued_line.Shown = .{ .admission = 22, .line = line };
    const two: Queued = .{ .count = 2, .oldest_position = 5, .newest_admission = 22, .newest_position = 24 };
    const one: Queued = .{ .count = 1, .oldest_position = 24, .newest_admission = 22, .newest_position = 24 };

    var state: Self = .{};
    try std.testing.expect(state.facts() == null);
    state.update(.{ .landed = .{ .cutoff = null, .queued = two, .line = waiting_line } });
    try std.testing.expect(state.facts() == null);

    state.update(.{ .landed = .{ .cutoff = 30, .queued = two, .line = waiting_line } });
    try std.testing.expectEqual(queue_lifecycle.Queue{ .count = 2, .oldest = 5, .newest = 22, .position = 24, .line_matches = true }, state.facts().?);
    try std.testing.expectEqualStrings("still waiting", state.waiting(.line).?.line);
    try std.testing.expectEqual(@as(u64, 2), state.waiting(.line).?.count);
    try std.testing.expectEqualStrings("in Host queue", state.waiting(.{ .summary = 3 }).?.line);
    try std.testing.expect(state.waiting(.none) == null);
    try std.testing.expectEqual(@as(u64, 22), state.lineAdmission());

    // An aggregate with no line keeps the preview the chat already holds.
    state.update(.{ .landed = .{ .cutoff = 31, .queued = one, .line = null } });
    try std.testing.expectEqual(@as(u64, 1), state.facts().?.count);
    try std.testing.expectEqualStrings("still waiting", state.waiting(.line).?.line);

    // A terminal row past the fence hides the queue; an older aggregate cannot bring it back.
    state.update(.{ .terminal = 40 });
    try std.testing.expect(state.facts() == null);
    state.update(.{ .landed = .{ .cutoff = 39, .queued = two, .line = waiting_line } });
    try std.testing.expect(state.facts() == null);
    // A terminal row the fence already covers changes nothing.
    state.update(.{ .landed = .{ .cutoff = 45, .queued = two, .line = null } });
    state.update(.{ .terminal = 44 });
    try std.testing.expectEqual(@as(u64, 2), state.facts().?.count);

    // A newer line that is not the newest admission does not match.
    var other: queued_line.Shown = waiting_line;
    other.admission = 21;
    state.update(.{ .landed = .{ .cutoff = 46, .queued = two, .line = other } });
    try std.testing.expect(!state.facts().?.line_matches);

    // An opening clears the count and the fence but keeps the line.
    state.update(.opening);
    try std.testing.expect(state.facts() == null);
    try std.testing.expectEqual(@as(u64, 21), state.lineAdmission());
    state.update(.{ .landed = .{ .cutoff = 0, .queued = one, .line = null } });
    try std.testing.expectEqual(@as(u64, 1), state.facts().?.count);
}
