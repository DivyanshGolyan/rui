const std = @import("std");
const upgrade_status = @import("upgrade_status.zig");
const Version = upgrade_status.Version;

const minute_ms: u64 = 60 * 1000;
pub const shortest_gap_ms: u64 = 50 * minute_ms;
pub const longest_gap_ms: u64 = 70 * minute_ms;

pub const asked_again_ms: u64 = minute_ms;

pub const Schedule = struct {
    due_ms: ?u64 = null,
    read_ms: ?u64 = null,
    reading: bool = false,
    settled: bool = false,
    latest: upgrade_status.Release.Latest = .unknown,

    pub fn deadline(self: Schedule) ?u64 {
        if (self.reading or self.settled) return null;
        return self.due_ms orelse 0;
    }

    pub fn startsRead(self: Schedule, now_ms: u64) bool {
        return now_ms >= (self.deadline() orelse return false);
    }

    pub fn release(self: Schedule) upgrade_status.Release {
        return .{ .reading = self.reading, .latest = self.latest };
    }
};

pub const Event = union(enum) {
    started,
    start_failed: Moment,
    read: struct { moment: Moment, running: ?Version, found: ?Version },
    asked: u64,
    settled,
};

pub const Moment = struct { now_ms: u64, gap_ms: u64 };

pub fn next(schedule: Schedule, event: Event) Schedule {
    var result = schedule;
    switch (event) {
        .started => result.reading = true,
        .start_failed => |moment| {
            result.due_ms = moment.now_ms + moment.gap_ms;
            if (result.latest != .newer) result.latest = .failed;
        },
        .read => |read| {
            result.reading = false;
            result.due_ms = read.moment.now_ms + read.moment.gap_ms;
            result.read_ms = read.moment.now_ms;
            if (read.found) |found| result.latest = latestOf(read.running, found) else if (result.latest != .newer) result.latest = .failed;
        },
        .asked => |now_ms| if (!result.reading and !result.settled) {
            const fresh = if (result.read_ms) |at| now_ms -| at < asked_again_ms else false;
            if (!fresh) result.due_ms = now_ms;
        },
        .settled => {
            result.reading = false;
            result.settled = true;
        },
    }
    return result;
}

pub fn gap(random: u64) u64 {
    return shortest_gap_ms + random % (longest_gap_ms - shortest_gap_ms + 1);
}

fn latestOf(running: ?Version, found: Version) upgrade_status.Release.Latest {
    const build = running orelse return .unknown;
    return if (build.order(found) == .lt) .{ .newer = found } else .current;
}

test "SH-149 the watch reads at its first poll, again only once its gap has passed, and a failed read keeps the last offer" {
    const hour: u64 = 60 * minute_ms;
    const running: Version = .{ .schema = 80, .patch = 1 };
    const newer: Version = .{ .schema = 80, .patch = 2 };
    var schedule: Schedule = .{};
    try std.testing.expect(schedule.startsRead(0));
    schedule = next(schedule, .started);
    try std.testing.expect(!schedule.startsRead(0) and !schedule.startsRead(10 * hour));
    schedule = next(schedule, .{ .read = .{ .moment = .{ .now_ms = 5, .gap_ms = hour }, .running = running, .found = newer } });
    try std.testing.expectEqual(@as(?u64, 5 + hour), schedule.due_ms);
    try std.testing.expectEqual(@as(?Version, newer), schedule.release().offer());
    try std.testing.expect(!schedule.startsRead(5 + hour - 1));
    try std.testing.expect(schedule.startsRead(5 + hour));
    schedule = next(next(schedule, .started), .{ .read = .{ .moment = .{ .now_ms = 2 * hour, .gap_ms = hour }, .running = running, .found = null } });
    try std.testing.expectEqual(@as(?Version, newer), schedule.release().offer());
    try std.testing.expectEqual(@as(?u64, 3 * hour), schedule.due_ms);
    schedule = next(schedule, .{ .start_failed = .{ .now_ms = 3 * hour, .gap_ms = hour } });
    try std.testing.expect(!schedule.reading and !schedule.startsRead(4 * hour - 1) and schedule.startsRead(4 * hour));
    schedule = next(next(schedule, .started), .settled);
    try std.testing.expect(!schedule.reading and !schedule.startsRead(std.math.maxInt(u64)));
    try std.testing.expectEqual(@as(?Version, newer), schedule.release().offer());

    for ([_]u64{ 0, 1, longest_gap_ms - shortest_gap_ms, longest_gap_ms - shortest_gap_ms + 1, std.math.maxInt(u64) }) |random| {
        const drawn = gap(random);
        try std.testing.expect(drawn >= shortest_gap_ms and drawn <= longest_gap_ms);
    }
    try std.testing.expectEqual(shortest_gap_ms, gap(0));
    try std.testing.expectEqual(longest_gap_ms, gap(longest_gap_ms - shortest_gap_ms));
}

test "SH-150 only a release newer than this build is offered; equal or older reads as current, and an unparsable build learns nothing" {
    const v = struct {
        fn of(schema: u32, patch: u32) Version {
            return .{ .schema = schema, .patch = patch };
        }
    }.of;
    const moment: Moment = .{ .now_ms = 0, .gap_ms = 1 };
    for ([_]struct { ?Version, Version, bool }{
        .{ v(60, 1), v(60, 0), false },
        .{ v(60, 1), v(60, 1), false },
        .{ v(60, 1), v(60, 2), true },
        .{ v(60, 1), v(61, 0), true },
        .{ v(60, 1), v(59, 999), false },
        .{ null, v(60, 2), false },
    }) |case| {
        const before: Schedule = .{ .reading = true, .latest = .{ .newer = v(99, 0) } };
        const after = next(before, .{ .read = .{ .moment = moment, .running = case[0], .found = case[1] } });
        try std.testing.expectEqual(if (case[2]) @as(?Version, case[1]) else null, after.release().offer());
        try std.testing.expectEqual(if (case[2]) .newer else if (case[0] == null) @as(std.meta.Tag(upgrade_status.Release.Latest), .unknown) else .current, std.meta.activeTag(after.latest));
    }
}

test "opening Settings asks for a read now unless one finished within the last minute; a failed read says so unless an offer stands" {
    const running: Version = .{ .schema = 80, .patch = 1 };
    var schedule: Schedule = .{};
    try std.testing.expectEqual(upgrade_status.Release{}, schedule.release());
    schedule = next(schedule, .started);
    try std.testing.expect(schedule.release().reading);
    schedule = next(schedule, .{ .asked = 10 });
    try std.testing.expect(schedule.reading and schedule.due_ms == null);
    schedule = next(schedule, .{ .read = .{ .moment = .{ .now_ms = 10, .gap_ms = 60 * minute_ms }, .running = running, .found = running } });
    try std.testing.expectEqual(upgrade_status.Release{ .latest = .current }, schedule.release());
    schedule = next(schedule, .{ .asked = 10 + asked_again_ms - 1 });
    try std.testing.expect(!schedule.startsRead(10 + asked_again_ms - 1));
    schedule = next(schedule, .{ .asked = 10 + asked_again_ms });
    try std.testing.expect(schedule.startsRead(10 + asked_again_ms));
    schedule = next(next(schedule, .started), .{ .read = .{ .moment = .{ .now_ms = 20 + asked_again_ms, .gap_ms = 1 }, .running = running, .found = null } });
    try std.testing.expectEqual(upgrade_status.Release{ .latest = .failed }, schedule.release());
    schedule = next(schedule, .{ .start_failed = .{ .now_ms = 30 + asked_again_ms, .gap_ms = 1 } });
    try std.testing.expectEqual(upgrade_status.Release{ .latest = .failed }, schedule.release());
    const newer: Version = .{ .schema = 80, .patch = 2 };
    schedule = next(next(schedule, .started), .{ .read = .{ .moment = .{ .now_ms = 40 + asked_again_ms, .gap_ms = 1 }, .running = running, .found = newer } });
    schedule = next(next(schedule, .started), .{ .read = .{ .moment = .{ .now_ms = 50 + asked_again_ms, .gap_ms = 1 }, .running = running, .found = null } });
    try std.testing.expectEqual(@as(?Version, newer), schedule.release().offer());
    schedule = next(schedule, .settled);
    schedule = next(schedule, .{ .asked = std.math.maxInt(u32) });
    try std.testing.expect(!schedule.startsRead(std.math.maxInt(u64)));
}
