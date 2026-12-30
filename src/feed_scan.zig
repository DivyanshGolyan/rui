const std = @import("std");
const activity = @import("activity_facts.zig");
const window = @import("activity_window.zig");
const read = @import("activity_read.zig");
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
    first: ?Address = null,
    last: ?Address = null,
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
        partial: ?Address = null,
        progress: Progress = .{},
        failures: timer_failures.Page = .{},

        pub fn request(comptime Request: type, plan: Policy.Page, members: ?activity.StepRange, frozen_end: ?u64) Request {
            var cursor: Request = .{
                .direction = if (plan.direction == .backward) .backward else .forward,
                .view = if (members != null) .expanded else plan.view,
                .limit = plan.limit,
                .kinds = if (plan.kinds == .all) .full else read.conversation,
                .end = if (plan.kinds == .all and plan.continuing) frozen_end else null,
            };
            if (plan.from) |from| startAt(&cursor, from);
            return cursor;
        }

        pub fn next(self: *Self) ?Entry {
            if (self.partial != null and self.plan.direction == .forward) return null;
            const count = Row.count(self.facts);
            while (self.index < count) {
                if (self.revealing and self.plan.direction == .forward and self.progress.low != null and self.progress.first == null) return null;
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
                if (!role.visible()) continue;
                if (self.only) |only| if (only.order(key) != .eq) continue;
                return .{ .item = .{
                    .key = address,
                    .index = index,
                    .step = role.joinsGroup(),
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

        pub fn restoredGroup(self: *const Self, item: Item) ?Reveal.Lookup {
            if (!self.revealing or self.plan.view != .raw or self.members != null or !item.step) return null;
            return Reveal.Lookup.group(item.key, item.key, item.source(self.facts).at, self.facts.end);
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
            if (restart or self.progress.first == null) self.progress.first = key;
            self.progress.last = key;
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

pub fn beforeItem(key: anytype) ?@TypeOf(key) {
    if (key.ordinal > 1) return .{ .position = key.position, .ordinal = key.ordinal - 1 };
    if (key.position == 1) return null;
    return .{ .position = key.position - 1, .ordinal = std.math.maxInt(u64) };
}

fn startAt(cursor: anytype, from: anytype) void {
    cursor.position = from.position;
    cursor.ordinal = if (from.ordinal != std.math.maxInt(u64)) from.ordinal else if (cursor.direction == .backward) @as(u64, std.math.maxInt(i64)) else null;
}

pub const Reveal = union(enum) {
    lookup: Lookup,
    page: Page,
    missing,

    pub const Outcome = union(enum) {
        page: Page,
        landed: struct { key: Address, near: bool, high: ?Address },
        unavailable,
    };

    const Neighbor = struct {
        target: Address,
        end: u64,
        direction: window.Window.Direction = .backward,
        range: activity.StepRange,

        fn extend(self: *Neighbor, facts: *const activity.Page) void {
            if (Row.count(facts) == 0) return;
            const row = Row.at(facts, 0);
            const key = row.boundary(self.direction);
            const adjacent = switch (row) {
                .steps => |range| range,
                .item => |item| if (window.FeedRole.of(&item.value).joinsGroup()) singleton(key, item.at) else return,
            };
            self.range.count += adjacent.count;
            switch (self.direction) {
                .backward => {
                    self.range.first = adjacent.first;
                    self.range.first_at = adjacent.first_at;
                },
                .forward => {
                    self.range.last = adjacent.last;
                    self.range.last_at = adjacent.last_at;
                },
            }
        }

        fn singleton(key: Address, at: u64) activity.StepRange {
            return .{ .first = key, .last = key, .first_at = at, .last_at = at, .count = 1 };
        }
    };

    pub const Lookup = struct {
        asked: Address,
        kind: union(enum) {
            exact,
            result: struct { ordinal: u64, end: u64 },
            batch: struct { ordinal: u64, end: u64, position: u64 },
            neighbor: Neighbor,
        } = .exact,

        fn group(asked: Address, key: Address, at: u64, end: u64) Lookup {
            return .{ .asked = asked, .kind = .{ .neighbor = .{ .target = key, .end = end, .range = Neighbor.singleton(key, at) } } };
        }

        pub fn cursor(self: Lookup, comptime Cursor: type) Cursor {
            return switch (self.kind) {
                .neighbor => |neighbor| .{
                    .view = .grouped,
                    .kinds = read.conversation,
                    .end = neighbor.end,
                    .position = neighbor.target.position,
                    .ordinal = neighbor.target.ordinal,
                    .direction = neighbor.direction,
                    .limit = 1,
                },
                .exact => blk: {
                    var request: Cursor = .{ .limit = 1 };
                    if (beforeItem(self.asked)) |from| startAt(&request, from);
                    break :blk request;
                },
                .result => |call| .{ .end = call.end, .position = self.asked.position, .kinds = .initOne(.tool_result), .limit = 1 },
                .batch => |batch| .{ .view = .expanded, .kinds = read.conversation, .end = batch.position, .position = batch.position, .ordinal = batch.ordinal, .limit = 1 },
            };
        }

        pub fn receive(self: Lookup, facts: *const activity.Page) Reveal {
            if (self.kind == .neighbor) {
                var neighbor = self.kind.neighbor;
                neighbor.extend(facts);
                if (neighbor.direction == .backward) {
                    neighbor.direction = .forward;
                    return .{ .lookup = .{ .asked = self.asked, .kind = .{ .neighbor = neighbor } } };
                }
                return .{ .page = .{
                    .asked = self.asked,
                    .seek = .{ .target = neighbor.target },
                    .members = if (neighbor.range.count > 1) neighbor.range else null,
                } };
            }
            if (facts.count != 1) return if (self.kind == .exact) .missing else .{ .page = earlier(self.asked) };
            const item = &facts.items[0];
            const key: Address = .{ .position = item.position, .ordinal = item.ordinal };
            const end = switch (self.kind) {
                .neighbor => unreachable,
                .exact => blk: {
                    if (!std.meta.eql(key, self.asked)) return .missing;
                    if (item.value == .call) return .{ .lookup = .{ .asked = self.asked, .kind = .{ .result = .{ .ordinal = item.value.call.call_ordinal, .end = facts.end } } } };
                    break :blk facts.end;
                },
                .result => |call| blk: {
                    if (item.value != .tool_result) return .{ .page = earlier(self.asked) };
                    const answered = item.value.tool_result.call;
                    if (answered == self.asked.position) break :blk call.end;
                    if (answered > self.asked.position or call.ordinal == 0) return .{ .page = earlier(self.asked) };
                    return .{ .lookup = .{ .asked = self.asked, .kind = .{ .batch = .{ .ordinal = call.ordinal, .end = call.end, .position = item.position } } } };
                },
                .batch => |batch| blk: {
                    if (item.value != .tool_result or item.value.tool_result.call != self.asked.position) return .{ .page = earlier(self.asked) };
                    break :blk batch.end;
                },
            };
            const role = window.FeedRole.of(&item.value);
            if (role == .hidden) return .{ .page = earlier(self.asked) };
            if (role.joinsGroup()) return .{ .lookup = group(self.asked, key, item.at, end) };
            return .{ .page = .{ .asked = self.asked, .seek = .{ .target = key } } };
        }
    };

    fn earlier(asked: Address) Page {
        return .{ .asked = asked, .seek = .{ .before = .{ .from = asked } } };
    }

    pub const Page = struct {
        asked: Address,
        members: ?activity.StepRange = null,
        seek: union(enum) {
            target: Address,
            before: struct { from: Address, high: ?Address = null },
        },

        pub fn plan(self: Page, comptime Key: type) feed_reads.Policy(Key).Page {
            switch (self.seek) {
                .target => |target| {
                    const start = beforeItem(Key.from(target));
                    return .{ .direction = .forward, .kinds = .visible, .started_from = start, .from = start };
                },
                .before => |prior| return .{ .direction = .backward, .kinds = .visible, .started_from = .from(self.asked), .from = .from(prior.from) },
            }
        }

        pub fn receive(self: Page, progress: Progress) Outcome {
            switch (self.seek) {
                .target => |target| {
                    const first = progress.first orelse return .{ .page = earlier(self.asked) };
                    if (!std.meta.eql(first, target)) return .{ .page = earlier(self.asked) };
                    return .{ .landed = .{ .key = first, .near = false, .high = progress.high } };
                },
                .before => |prior| {
                    const high = prior.high orelse progress.high;
                    if (progress.last) |last| {
                        if (!precedes(last, prior.from)) return .unavailable;
                        return .{ .landed = .{ .key = last, .near = true, .high = high } };
                    }
                    if (progress.at_start) return .unavailable;
                    const low = progress.low orelse return .unavailable;
                    if (!precedes(low, prior.from)) return .unavailable;
                    return .{ .page = .{ .asked = self.asked, .seek = .{ .before = .{ .from = low, .high = high } } } };
                },
            }
        }

        fn precedes(a: Address, b: Address) bool {
            return a.position < b.position or (a.position == b.position and a.ordinal < b.ordinal);
        }
    };
};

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

test "Activity reveal checks the exact identity and stops at a partial hit" {
    const asked: Address = .{ .position = 7, .ordinal = 0 };
    const lookup: Reveal.Lookup = .{ .asked = asked };
    const request = lookup.cursor(read.ActivityPage);
    try std.testing.expectEqual(6, request.position);
    try std.testing.expect(request.ordinal == null and request.kinds.eql(.full) and request.limit == 1);
    var facts: activity.Page = .{ .end = 9 };
    try std.testing.expect(lookup.receive(&facts) == .missing);
    facts.count = 1;
    facts.items[0] = answer(8);
    try std.testing.expect(lookup.receive(&facts) == .missing);
    facts.items[0] = answer(7);
    const page = lookup.receive(&facts).page;
    facts.count = 2;
    facts.items[1] = answer(8);
    for ([_]Consumption{ .partial, .empty }) |consumption| {
        var scan: TestProjection = .{ .plan = page.plan(TestKey), .facts = &facts, .revealing = true };
        const hit = scan.next().?;
        _ = scan.consume(hit, consumption);
        try std.testing.expect(scan.next() == null);
        const outcome = page.receive(scan.finish());
        if (consumption == .partial) {
            try std.testing.expectEqual(asked, outcome.landed.key);
            try std.testing.expect(!outcome.landed.near);
        } else try std.testing.expect(outcome.page.plan(TestKey).direction == .backward);
    }
}

test "Activity reveal searches strictly earlier pages, retaining the first high edge across invisible pages" {
    const asked: Address = .{ .position = 40, .ordinal = 0 };
    const lookup: Reveal.Lookup = .{ .asked = asked };
    var hidden: activity.Page = .{ .count = 1, .end = 55 };
    hidden.items[0] = .{ .position = 40, .at = 1, .value = .{ .instruction = .{ .turn = null, .revision = null, .content = .unavailable } } };
    const before = lookup.receive(&hidden).page;
    const high: Address = .{ .position = 39, .ordinal = 0 };
    const low: Address = .{ .position = 26, .ordinal = 4 };
    const next = before.receive(.{ .low = low, .high = high }).page;
    const plan = next.plan(TestKey);
    try std.testing.expectEqual(TestKey.from(asked), plan.started_from.?);
    try std.testing.expectEqual(TestKey.from(low), plan.from.?);
    try std.testing.expect(next.receive(.{}) == .unavailable);
    try std.testing.expect(next.receive(.{ .low = low }) == .unavailable);
    try std.testing.expect(next.receive(.{ .low = high }) == .unavailable);
    try std.testing.expect(next.receive(.{ .last = high }) == .unavailable);
    const previous: Address = .{ .position = 26, .ordinal = 3 };
    try std.testing.expect(next.receive(.{ .low = previous, .at_start = true }) == .unavailable);
    const landed = next.receive(.{ .last = previous, .high = previous }).landed;
    try std.testing.expect(landed.near);
    try std.testing.expectEqual(previous, landed.key);
    try std.testing.expectEqual(high, landed.high.?);
}

test "Activity reveal selects the answering batch member, groups both sides and rejects an unrelated answer" {
    const asked: Address = .{ .position = 20, .ordinal = 0 };
    const first: Reveal.Lookup = .{ .asked = asked };
    var facts: activity.Page = .{ .end = 99, .count = 1 };
    facts.items[0] = .{ .position = 20, .at = 1, .value = .{ .call = .{ .position = 20, .operation = 1, .turn = 1, .call_ordinal = 19, .action = 20, .rejection = null, .fields = @splat(null) } } };
    const result = first.receive(&facts).lookup;
    const result_query = result.cursor(read.ActivityPage);
    try std.testing.expectEqual(20, result_query.position);
    try std.testing.expect(result_query.kinds.eql(.initOne(.tool_result)));
    try std.testing.expectEqual(99, result_query.end.?);
    try std.testing.expect(result.receive(&.{ .end = 99 }).page.plan(TestKey).direction == .backward);
    const line = try @import("protocol.zig").ToolLine.plain("Check");
    facts.items[0] = .{ .position = 42, .ordinal = 1, .at = 2, .value = .{ .tool_result = .{ .content = .unavailable, .presentation = .{ .line = line, .code = .succeeded, .sign = .finished, .publication_position = 42 }, .call = 1, .input = .unavailable } } };
    const batch = result.receive(&facts).lookup;
    const query = batch.cursor(read.ActivityPage);
    try std.testing.expect(query.view == .expanded and query.limit == 1);
    try std.testing.expectEqual(42, query.position);
    try std.testing.expectEqual(19, query.ordinal.?);
    try std.testing.expectEqual(42, query.end.?);
    facts.end = 42;
    facts.items[0].ordinal = 20;
    try std.testing.expectEqual(TestKey.from(asked), batch.receive(&facts).page.plan(TestKey).from.?);
    facts.items[0].value.tool_result.call = 20;
    const previous = batch.receive(&facts).lookup;
    const key: Address = .{ .position = 42, .ordinal = 20 };
    const before = previous.cursor(read.ActivityPage);
    try std.testing.expect(before.direction == .backward and before.view == .grouped and before.limit == 1);
    try std.testing.expectEqual(99, before.end.?);
    try std.testing.expectEqual(key.position, before.position);
    try std.testing.expectEqual(key.ordinal, before.ordinal.?);
    facts.count = 0;
    facts.direction = .backward;
    facts.groups[0] = .{ .first = .{ .position = 42, .ordinal = 1 }, .last = .{ .position = 42, .ordinal = 19 }, .first_at = 1, .last_at = 2, .count = 19 };
    var after = before;
    after.direction = .forward;
    const following = previous.receive(&facts).lookup;
    try std.testing.expectEqualDeep(after, following.cursor(read.ActivityPage));
    facts.direction = .forward;
    facts.groups[0] = .{ .first = .{ .position = 42, .ordinal = 21 }, .last = .{ .position = 42, .ordinal = 31 }, .first_at = 2, .last_at = 3, .count = 11 };
    const wanted = following.receive(&facts).page;
    const members = wanted.members.?;
    const expanded = TestProjection.request(read.ActivityPage, wanted.plan(TestKey), members, null);
    try std.testing.expect(expanded.view == .expanded and expanded.kinds.eql(read.conversation));
    try std.testing.expectEqual(42, expanded.position);
    try std.testing.expectEqual(19, expanded.ordinal.?);
    try std.testing.expectEqual(31, members.count);
    try std.testing.expectEqual(1, members.first.ordinal);
    try std.testing.expectEqual(31, members.last.ordinal);
    try std.testing.expectEqual(key, wanted.receive(.{ .first = key }).landed.key);
}

test "Activity reveal requests and outcomes are plain values" {
    try @import("plain_value.zig").expectRoundTrip(Reveal);
    try @import("plain_value.zig").expectRoundTrip(Reveal.Outcome);
}
