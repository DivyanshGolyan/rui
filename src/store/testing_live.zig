const std = @import("std");
const Lane = @import("Store.zig").Lane;
const Store = @import("Store.zig").Store;
const Faults = @import("Store.zig").Faults;
const Unit = @import("lane_unit.zig").Unit;

fn answer(lane: *Lane, request: Unit.Request) !Unit.Result {
    var unit: Unit = .{ .lane = lane };
    try std.testing.expect(try unit.submit(request));
    unit.settleForTesting();
    return unit.completion();
}

const Waiting = struct { lane: *Lane, due: Unit.AppDeadline };

fn firstAppWait(storage: *Store) !?Waiting {
    var first: ?Waiting = null;
    for (storage.lanes()) |*lane| {
        const due = try (try answer(lane, .app_wait)).app_wait orelse continue;
        if (first == null or due.wait_until < first.?.due.wait_until) first = .{ .lane = lane, .due = due };
    }
    return first;
}

pub fn nextAppCallDue(storage: *Store) !?u64 {
    const first = try firstAppWait(storage) orelse return null;
    return first.due.wait_until;
}

pub fn expireAppCall(storage: *Store, now_ms: u64, faults: Faults) !bool {
    const first = try firstAppWait(storage) orelse return false;
    return (try answer(first.lane, .{ .expire = .{ .action_id = first.due.action_id, .now_ms = now_ms, .faults = faults } })).expire;
}
