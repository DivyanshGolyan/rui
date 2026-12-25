const std = @import("std");
const Lane = @import("Store.zig").Lane;
const Store = @import("Store.zig").Store;
const Faults = @import("Store.zig").Faults;
const Unit = @import("lane_unit.zig").Unit;
const LaneLoan = @import("Store.zig").LaneLoan;
const DispatchWake = @import("../DispatchWake.zig");

const Driven = struct { lane: *Lane, unit: *Unit, wake: DispatchWake };

var serial: std.Io.Mutex = .init;
var driven: [8]?*Driven = @splat(null);
threadlocal var driving = false;

fn find(lane: *const Lane) ?*?*Driven {
    for (&driven) |*slot| if (slot.*) |held| {
        if (held.lane == lane) return slot;
    };
    return null;
}

pub fn serve(allocator: std.mem.Allocator, lane: *Lane, client: *LaneLoan, session: []const u8) !bool {
    if (driving) return false;
    const io = lane.host.io;
    serial.lockUncancelable(io);
    defer serial.unlock(io);
    if (find(lane) != null) @panic("Store call on a lane whose snapshot marker is held");
    if (lane.unit != null) return false;
    driving = true;
    defer driving = false;
    const held = try allocator.create(Driven);
    held.lane = lane;
    held.wake = try DispatchWake.init();
    held.unit = try allocator.create(Unit);
    held.unit.init(lane);
    const noticed = lane.mail_notice.load(.acquire);
    held.unit.attach(held.wake.sender());
    lane.mail_notice.store(noticed, .release);
    defer if (lane.snapshotHeld()) {
        for (&driven) |*slot| if (slot.* == null) {
            slot.* = held;
            break;
        };
    } else close(allocator, held);
    std.debug.assert(try lane.enqueue(client, session, .fixture));
    drive(held.unit);
    std.debug.assert(client.returned());
    return true;
}

fn drive(unit: *Unit) void {
    while (unit.receive(false)) unit.settleForTesting();
}

fn close(allocator: std.mem.Allocator, held: *Driven) void {
    held.unit.stop();
    held.unit.detach();
    held.wake.deinit();
    allocator.destroy(held.unit);
    allocator.destroy(held);
}

pub fn released(allocator: std.mem.Allocator, lane: *Lane) void {
    serial.lockUncancelable(lane.host.io);
    defer serial.unlock(lane.host.io);
    const slot = find(lane) orelse return;
    const held = slot.*.?;
    driving = true;
    defer driving = false;
    drive(held.unit);
    slot.* = null;
    close(allocator, held);
}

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
