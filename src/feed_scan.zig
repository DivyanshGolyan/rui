const std = @import("std");
const activity = @import("activity_facts.zig");
const window = @import("activity_window.zig");
const content = @import("content_value.zig");
const feed_reads = @import("feed_reads.zig");
const queue = @import("queue_lifecycle.zig");
const timer_failures = @import("timer_failures.zig");

const Address = activity.Search.Cursor;
const Row = window.Row;

pub const Item = struct {
    key: Address,
    index: usize,
    step: bool,
    previous_failure: ?u64,
    message_key: ?queue.Key,
    queue_terminal: bool,

    pub fn source(self: Item, facts: *const activity.Page) *const activity.Item {
        return Row.at(facts, self.index).item;
    }
};

pub const Entry = union(enum) {
    item: Item,
    steps: activity.StepRange,

    pub fn address(self: Entry) Address {
        return switch (self) {
            .item => |item| item.key,
            .steps => |range| range.first,
        };
    }
};

pub const Consumption = enum { empty, whole, partial };
pub const Placement = enum { skip, append, restart };

pub const Progress = struct {
    low: ?Address = null,
    high: ?Address = null,
    at_start: bool = false,
    at_end: bool = false,
    new_rows: usize = 0,
    cursor: union(enum) { unchanged, tail: u64, continuation, partial: Address } = .unchanged,
};

pub fn Projection(comptime Cursor: type) type {
    return struct {
        const Self = @This();
        const Policy = feed_reads.Policy(Cursor);

        plan: Policy.Page,
        facts: *const activity.Page,
        members: ?activity.StepRange = null,
        only: ?Cursor = null,
        revealing: bool = false,
        index: usize = 0,
        clipped: bool = false,
        first: ?Address = null,
        partial: ?Address = null,
        progress: Progress = .{},
        failures: timer_failures.Page = .{},

        pub fn next(self: *Self) ?Entry {
            if (self.partial != null and self.plan.direction == .forward) return null;
            const count = Row.count(self.facts);
            while (self.index < count) {
                if (self.revealing and self.plan.direction == .forward and self.progress.low != null and self.first == null) return null;
                const index = switch (self.facts.direction) {
                    .forward => self.index,
                    .backward => count - self.index - 1,
                };
                self.index += 1;
                const row = Row.at(self.facts, index);
                const address = row.boundary(.backward);
                const key = Cursor.from(address);
                if (self.members) |range| {
                    if (key.order(.from(range.first)) == .lt or key.order(.from(range.last)) == .gt) {
                        self.clipped = true;
                        continue;
                    }
                }
                if (self.progress.low == null) self.progress.low = address;
                self.progress.high = row.boundary(.forward);
                const item = switch (row) {
                    .steps => |range| return .{ .steps = range },
                    .item => |item| item,
                };
                const previous = self.failures.observe(item);
                const role = window.FeedRole.of(&item.value);
                if (role == .hidden or role == .watched) continue;
                if (self.only) |only| if (only.order(key) != .eq) continue;
                return .{ .item = .{
                    .key = address,
                    .index = index,
                    .step = role == .step,
                    .previous_failure = previous,
                    .message_key = switch (item.value) {
                        .admission, .received, .user => |*message| if (message.key.slice().len == 36) message.key.slice()[0..36].* else null,
                        else => null,
                    },
                    .queue_terminal = switch (item.value) {
                        .user => |*message| message.origin == .person and message.state == .applied,
                        .stop => true,
                        else => false,
                    },
                } };
            }
            return null;
        }

        pub fn consume(self: *Self, entry: Entry, consumed: Consumption) Placement {
            if (consumed == .empty) return .skip;
            const key = entry.address();
            const restart = consumed == .partial and self.plan.direction == .backward;
            if (consumed == .partial) self.partial = key;
            if (restart) {
                self.progress.low = key;
                self.progress.new_rows = 0;
            }
            if (restart or self.first == null) self.first = key;
            if (Policy.isNew(self.plan, .from(key))) self.progress.new_rows += 1;
            return if (restart) .restart else .append;
        }

        pub fn finish(self: *const Self) Progress {
            var result = self.progress;
            const backward = self.plan.direction == .backward;
            const complete = !self.facts.more and !self.clipped and self.partial == null;
            result.at_start = backward and complete;
            result.at_end = if (backward) self.plan.from == null else complete;
            const end = self.facts.end;
            if (result.at_end) result.high = if (end == 0) null else .{ .position = end, .ordinal = std.math.maxInt(u64) };
            if (self.plan.kinds == .all) {
                result.cursor = if (backward)
                    .{ .tail = end }
                else if (self.partial) |key|
                    .{ .partial = key }
                else if (self.facts.more)
                    .continuation
                else
                    .{ .tail = end };
            }
            return result;
        }
    };
}

pub fn watchedAdmission(page: *const activity.Page, watched: ?queue.Key) ?queue.WatchedAdmission {
    const key = watched orelse return null;
    for (page.items[0..page.count]) |*item| {
        const message = switch (item.value) {
            .admission => |*message| message,
            else => continue,
        };
        if (!std.mem.eql(u8, message.key.slice(), &key)) continue;
        return .{ .key = key, .admission = message.admission, .position = item.position, .state = switch (message.state) {
            .queued => .queued,
            .applied => .applied,
            .excluded => .excluded,
        }, .end = page.end };
    }
    return null;
}

pub fn queuedPreview(queued: activity.Queued, shown: u64) error{InvalidActivityPage}!?content.Available {
    if (queued.count == 0 or queued.newest_admission == shown) return null;
    return queued.newest_content orelse return error.InvalidActivityPage;
}

pub fn messageContent(item: *const activity.Item) content.Available {
    return switch (item.value) {
        .user, .received => |*message| message.content,
        .assistant => |*assistant| assistant.content,
        else => .unavailable,
    };
}

const TestKey = struct {
    position: u64,
    ordinal: u64 = 0,

    pub fn from(address: Address) TestKey {
        return .{ .position = address.position, .ordinal = address.ordinal };
    }

    pub fn order(a: TestKey, b: TestKey) std.math.Order {
        if (a.position != b.position) return std.math.order(a.position, b.position);
        return std.math.order(a.ordinal, b.ordinal);
    }
};
const TestProjection = Projection(TestKey);

fn answer(position: u64) activity.Item {
    return .{ .position = position, .at = position, .value = .{ .assistant = .{ .content = .{ .value = .{ .text = .{ .length = 41, .digest = @splat(5) } } } } } };
}

test "feed_scan orders Activities and folded ranges, retaining the same cursor through empty and partial consumption" {
    var facts: activity.Page = .{ .end = 11, .count = 4, .more = true };
    facts.items[0] = answer(1);
    facts.items[1] = .{ .position = 2, .at = 2, .value = .{ .instruction = .{ .turn = null, .revision = null, .content = .unavailable } } };
    facts.groups[2] = .{ .first = .{ .position = 3, .ordinal = 1 }, .last = .{ .position = 3, .ordinal = 9 }, .count = 9, .first_at = 3, .last_at = 4 };
    facts.items[2] = answer(5);
    facts.items[3] = answer(6);
    for ([_]Consumption{ .partial, .whole }) |consumed| {
        var scan: TestProjection = .{ .facts = &facts, .plan = .{ .direction = .forward, .kinds = .all, .started_from = null, .from = null, .novelty_after = .{ .position = 3, .ordinal = 1 } } };
        const empty = scan.next().?;
        try std.testing.expectEqual(1, empty.address().position);
        try std.testing.expectEqual(.skip, scan.consume(empty, .empty));
        const folded = scan.next().?;
        try std.testing.expectEqual(facts.groups[2].?, folded.steps);
        try std.testing.expectEqual(.append, scan.consume(folded, .whole));
        try std.testing.expectEqual(folded.steps.last, scan.finish().high.?);
        const item = scan.next().?;
        try std.testing.expectEqual(5, item.address().position);
        try std.testing.expectEqual(41, messageContent(item.item.source(&facts)).value.text.length);
        try std.testing.expectEqual(.append, scan.consume(item, consumed));
        if (consumed == .whole) {
            const tail = scan.next().?;
            try std.testing.expectEqual(6, tail.address().position);
            try std.testing.expectEqual(.append, scan.consume(tail, .whole));
        }
        try std.testing.expect(scan.next() == null);
        const result = scan.finish();
        try std.testing.expectEqual(1, result.low.?.position);
        try std.testing.expect(!result.at_start and !result.at_end);
        if (consumed == .partial) {
            try std.testing.expectEqual(item.address(), result.cursor.partial);
            try std.testing.expectEqual(5, result.high.?.position);
            try std.testing.expectEqual(1, result.new_rows);
        } else {
            try std.testing.expect(result.cursor == .continuation);
            try std.testing.expectEqual(6, result.high.?.position);
            try std.testing.expectEqual(2, result.new_rows);
        }
    }
}

test "feed_scan reads backward in chronological order and restarts at a partial item without losing the tail" {
    var facts: activity.Page = .{ .end = 4, .direction = .backward, .count = 4 };
    for (0..4) |i| facts.items[i] = answer(4 - i);
    for ([_]bool{ false, true }) |split| {
        var scan: TestProjection = .{ .facts = &facts, .plan = .{ .direction = .backward, .kinds = .all, .started_from = null, .from = null } };
        for (1..5) |position| {
            const entry = scan.next().?;
            try std.testing.expectEqual(position, entry.address().position);
            if (split and position == 3) {
                try std.testing.expectEqual(.restart, scan.consume(entry, .partial));
            } else try std.testing.expectEqual(.append, scan.consume(entry, .whole));
        }
        try std.testing.expect(scan.next() == null);
        const result = scan.finish();
        try std.testing.expectEqual(!split, result.at_start);
        try std.testing.expect(result.at_end);
        try std.testing.expectEqual(@as(u64, if (split) 3 else 1), result.low.?.position);
        try std.testing.expectEqual(@as(usize, if (split) 2 else 4), result.new_rows);
        try std.testing.expectEqual(Address{ .position = 4, .ordinal = std.math.maxInt(u64) }, result.high.?);
        try std.testing.expectEqual(4, result.cursor.tail);
    }
}

test "feed_scan clips expanded members, restricts a toggle and keeps missing content addressable" {
    var facts: activity.Page = .{ .end = 1, .count = 4 };
    for (0..4) |i| {
        facts.items[i] = answer(1);
        facts.items[i].ordinal = i + 1;
    }
    facts.items[2].value.assistant.content = .unavailable;
    var scan: TestProjection = .{
        .facts = &facts,
        .plan = .{ .direction = .forward, .kinds = .visible, .started_from = null, .from = null },
        .members = .{ .first = .{ .position = 1, .ordinal = 2 }, .last = .{ .position = 1, .ordinal = 3 }, .count = 2, .first_at = 1, .last_at = 1 },
        .only = .{ .position = 1, .ordinal = 3 },
    };
    const item = scan.next().?;
    try std.testing.expectEqual(3, item.address().ordinal);
    try std.testing.expect(messageContent(item.item.source(&facts)) == .unavailable);
    try std.testing.expectEqual(.append, scan.consume(item, .whole));
    try std.testing.expect(scan.next() == null);
    const result = scan.finish();
    try std.testing.expectEqual(2, result.low.?.ordinal);
    try std.testing.expectEqual(3, result.high.?.ordinal);
    try std.testing.expect(!result.at_end and result.cursor == .unchanged);
}

test "feed_scan a watched admission remains evidence beyond a partial item and never adds a row" {
    const key: queue.Key = @splat('K');
    var facts: activity.Page = .{ .end = 17, .count = 2 };
    facts.items[0] = answer(1);
    var message: activity.Item.Message = .{ .admission = 7, .key = .{}, .turn = null, .state = .excluded, .content = .unavailable, .admitted_at = 1 };
    try message.key.set(&key);
    facts.items[1] = .{ .position = 12, .at = 12, .value = .{ .admission = message } };
    for ([_]Consumption{ .partial, .whole }) |consumed| {
        var scan: TestProjection = .{ .facts = &facts, .plan = .{ .direction = .forward, .kinds = .all, .started_from = null, .from = null } };
        const first = scan.next().?;
        _ = scan.consume(first, consumed);
        try std.testing.expect(scan.next() == null);
        try std.testing.expectEqual(1, scan.finish().new_rows);
        try std.testing.expectEqual(queue.WatchedAdmission{ .key = key, .admission = 7, .position = 12, .state = .excluded, .end = 17 }, watchedAdmission(&facts, key).?);
    }
}

test "feed_scan page messages are plain values" {
    const plain = @import("plain_value.zig");
    try plain.expectRoundTrip(Entry);
    try plain.expectRoundTrip(Progress);
}
