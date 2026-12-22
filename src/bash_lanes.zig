const std = @import("std");

pub const Stage = enum { queued, preparing, parked };

pub const Use = struct { lane: u8, stage: Stage, available: bool = true };

pub fn Lanes(comptime count: usize) type {
    return struct {
        pub fn free(uses: []const Use, into: *[count]u8) []u8 {
            var used: std.StaticBitSet(count) = .empty;
            for (uses) |use| {
                std.debug.assert(!used.isSet(use.lane));
                used.set(use.lane);
            }
            var found: usize = 0;
            for (0..count) |lane| if (!used.isSet(lane)) {
                into[found] = @intCast(lane);
                found += 1;
            };
            return into[0..found];
        }

        pub fn nextToPrepare(uses: []const Use) ?usize {
            var oldest: ?usize = null;
            for (uses, 0..) |use, at| switch (use.stage) {
                .preparing => return null,
                .parked => {},
                .queued => if (use.available and oldest == null) {
                    oldest = at;
                },
            };
            return oldest;
        }
    };
}

test "the one preparation engine takes the oldest queued lane, never while a lane prepares, and parked lanes wait aside" {
    const L = Lanes(4);
    const cases = .{
        .{ .uses = &[_]Use{}, .next = null },
        .{ .uses = &[_]Use{.{ .lane = 2, .stage = .queued }}, .next = 0 },
        .{ .uses = &[_]Use{ .{ .lane = 0, .stage = .parked }, .{ .lane = 1, .stage = .queued }, .{ .lane = 2, .stage = .queued } }, .next = 1 },
        .{ .uses = &[_]Use{ .{ .lane = 3, .stage = .queued }, .{ .lane = 0, .stage = .queued } }, .next = 0 },
        .{ .uses = &[_]Use{ .{ .lane = 0, .stage = .queued }, .{ .lane = 1, .stage = .preparing } }, .next = null },
        .{ .uses = &[_]Use{ .{ .lane = 0, .stage = .parked }, .{ .lane = 1, .stage = .parked } }, .next = null },
    };
    inline for (cases) |case| try std.testing.expectEqual(@as(?usize, case.next), L.nextToPrepare(case.uses));
}

test "a lane is free until its call leaves the preparing slots, whatever its stage, and a full set leaves none" {
    const L = Lanes(4);
    var into: [4]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3 }, L.free(&.{}, &into));
    try std.testing.expectEqualSlices(u8, &.{ 0, 2 }, L.free(&.{ .{ .lane = 3, .stage = .parked }, .{ .lane = 1, .stage = .queued } }, &into));
    try std.testing.expectEqualSlices(u8, &.{}, L.free(&.{
        .{ .lane = 0, .stage = .parked },
        .{ .lane = 1, .stage = .preparing },
        .{ .lane = 2, .stage = .queued },
        .{ .lane = 3, .stage = .parked },
    }, &into));
    try std.testing.expectEqualSlices(u8, &.{1}, L.free(&.{
        .{ .lane = 0, .stage = .parked },
        .{ .lane = 2, .stage = .queued },
        .{ .lane = 3, .stage = .parked },
    }, &into));
}

test "a busy Bash home cannot block a queued sibling or lend out its input" {
    const L = Lanes(3);
    var uses = [_]Use{ .{ .lane = 0, .stage = .queued, .available = false }, .{ .lane = 2, .stage = .queued } };
    var into: [3]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{1}, L.free(&uses, &into));
    try std.testing.expectEqual(@as(?usize, 1), L.nextToPrepare(&uses));
    uses[0].available = true;
    try std.testing.expectEqual(@as(?usize, 0), L.nextToPrepare(&uses));
    uses[1].stage = .preparing;
    try std.testing.expectEqual(@as(?usize, null), L.nextToPrepare(&uses));
}
