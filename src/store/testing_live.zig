const std = @import("std");
const Lane = @import("Store.zig").Lane;
const Store = @import("Store.zig").Store;
const Faults = @import("Store.zig").Faults;
const Unit = @import("lane_unit.zig").Unit;
const LaneLoan = @import("Store.zig").LaneLoan;
const DispatchWake = @import("../DispatchWake.zig");
const action_value = @import("domain/action_value.zig");

const Driven = struct { lane: *Lane, unit: *Unit, wake: DispatchWake, owner: std.Thread.Id, next: ?*Driven = null };

var serial: std.Io.Mutex = .init;
var freed: std.Io.Condition = .init;
var driven: ?*Driven = null;
threadlocal var driving = false;

fn linkTo(lane: *const Lane) *?*Driven {
    var link = &driven;
    while (link.*) |held| : (link = &held.next) if (held.lane == lane) break;
    return link;
}

fn attach(allocator: std.mem.Allocator, lane: *Lane) !*Driven {
    const held = try allocator.create(Driven);
    errdefer allocator.destroy(held);
    var wake = try DispatchWake.init();
    errdefer wake.deinit();
    held.* = .{ .lane = lane, .wake = wake, .owner = std.Thread.getCurrentId(), .unit = try allocator.create(Unit) };
    held.unit.init(lane);
    lane.attachForTesting(held.unit, held.wake.sender());
    return held;
}

pub fn serve(allocator: std.mem.Allocator, lane: *Lane, client: *LaneLoan, session: []const u8) !bool {
    if (driving) return false;
    const io = lane.host.io;
    serial.lockUncancelable(io);
    defer serial.unlock(io);
    while (linkTo(lane).*) |held| {
        if (held.owner == std.Thread.getCurrentId()) @panic("Store call on a lane whose snapshot marker this thread holds");
        freed.waitUncancelable(io, &serial);
    }
    if (lane.unit != null) return false;
    driving = true;
    defer driving = false;
    const held = try attach(allocator, lane);
    defer if (lane.snapshotHeld()) {
        held.next = driven;
        driven = held;
    } else close(allocator, held);
    std.debug.assert(try lane.enqueue(client, session, .fixture));
    drive(held.unit);
    std.debug.assert(client.returned());
    return true;
}

pub fn yielded(io: std.Io, lane: *Lane) bool {
    if (driving) return false;
    serial.lockUncancelable(io);
    defer serial.unlock(io);
    while (linkTo(lane).*) |held| {
        if (held.owner == std.Thread.getCurrentId()) return false;
        freed.waitUncancelable(io, &serial);
    }
    return lane.detachedForTesting();
}

pub fn whileDriven(allocator: std.mem.Allocator, lane: *Lane, comptime call: fn (*Store) anyerror!void, storage: *Store) !void {
    const Caller = struct {
        answer: anyerror!void = undefined,
        returned: std.atomic.Value(bool) = .init(false),

        fn run(caller: *@This(), db: *Store) void {
            caller.answer = call(db);
            caller.returned.store(true, .release);
        }
    };
    var caller: Caller = .{};
    const thread = blk: {
        const io = lane.host.io;
        serial.lockUncancelable(io);
        defer serial.unlock(io);
        const held = try attach(allocator, lane);
        defer close(allocator, held);
        const thread = try std.Thread.spawn(.{}, Caller.run, .{ &caller, storage });
        while (serial.state.load(.acquire) != .contended and !caller.returned.load(.acquire)) std.Thread.yield() catch {};
        break :blk thread;
    };
    thread.join();
    try caller.answer;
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
    const link = linkTo(lane);
    const held = link.* orelse return;
    driving = true;
    defer driving = false;
    drive(held.unit);
    link.* = held.next;
    close(allocator, held);
    freed.broadcast(lane.host.io);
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

pub fn publishActionValue(storage: *Store, handle: []const u8, key: []const u8, payload: []const u8) !action_value.Result {
    return storage.publishActionValueFrom(null, handle, key, payload, .{});
}

pub fn publishActionValueFaulted(storage: *Store, handle: []const u8, key: []const u8, payload: []const u8, faults: Faults) !action_value.Result {
    return storage.publishActionValueFrom(null, handle, key, payload, faults);
}
