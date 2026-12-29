const std = @import("std");
const Lane = @import("Store.zig").Lane;
const Store = @import("Store.zig").Store;
const Faults = @import("Store.zig").Faults;
const Unit = @import("lane_unit.zig").Unit;
const LaneLoan = @import("Store.zig").LaneLoan;
const DispatchWake = @import("../DispatchWake.zig");
const action_value = @import("domain/action_value.zig");
const action_domain = @import("domain/action.zig");
const tool_record = @import("../tool_record.zig");
const admission = @import("domain/model_admission.zig");
const historical = @import("domain/historical.zig");
const DispatchWork = admission.DispatchWork;
const mail_round = @import("mail_round.zig");
const capture = @import("domain/mail_capture.zig");
const MessageCapture = @import("domain/skills.zig").MessageCapture;

const Driven = struct { lane: *Lane, unit: Unit, wake: DispatchWake, owner: std.Thread.Id, next: ?*Driven = null };

var serial: std.Io.Mutex = .init;
var freed: std.Io.Condition = .init;
var driven: ?*Driven = null;
threadlocal var driving = false;

fn linkTo(lane: *const Lane) *?*Driven {
    var link = &driven;
    while (link.*) |held| : (link = &held.next) if (held.lane == lane) break;
    return link;
}

fn attach(allocator: std.mem.Allocator, lane: *Lane) !?*Driven {
    const held = try allocator.create(Driven);
    errdefer allocator.destroy(held);
    held.* = .{ .lane = lane, .wake = try DispatchWake.init(), .owner = std.Thread.getCurrentId(), .unit = undefined };
    held.unit.init(lane);
    if (lane.attachForTesting(&held.unit, held.wake.sender())) return held;
    held.wake.deinit();
    allocator.destroy(held);
    return null;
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
    const held = try attach(allocator, lane) orelse return false;
    driving = true;
    defer driving = false;
    defer if (lane.snapshotHeld()) {
        held.next = driven;
        driven = held;
    } else close(allocator, held);
    std.debug.assert(try lane.enqueue(client, session, .fixture));
    drive(&held.unit);
    std.debug.assert(client.returned());
    return true;
}

pub fn yielded(io: std.Io, lane: *Lane) bool {
    if (driving) return false;
    serial.lockUncancelable(io);
    defer serial.unlock(io);
    return othersReleased(io, lane) and lane.detachedForTesting();
}

pub fn enqueue(io: std.Io, lane: *Lane, client: *LaneLoan, session: []const u8) !bool {
    if (driving) return lane.enqueue(client, session, .{ .client = .direct });
    serial.lockUncancelable(io);
    defer serial.unlock(io);
    _ = othersReleased(io, lane);
    return lane.enqueue(client, session, .{ .client = .direct });
}

fn othersReleased(io: std.Io, lane: *Lane) bool {
    while (linkTo(lane).*) |held| {
        if (held.owner == std.Thread.getCurrentId()) return false;
        freed.waitUncancelable(io, &serial);
    }
    return true;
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
        const held = (try attach(allocator, lane)).?;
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
    allocator.destroy(held);
}

pub fn released(allocator: std.mem.Allocator, lane: *Lane) void {
    serial.lockUncancelable(lane.host.io);
    defer serial.unlock(lane.host.io);
    const link = linkTo(lane);
    const held = link.* orelse return;
    driving = true;
    defer driving = false;
    drive(&held.unit);
    link.* = held.next;
    close(allocator, held);
    freed.broadcast(lane.host.io);
}

const Waiting = struct { lane: *Lane, due: Unit.AppDeadline };

fn firstAppWait(driver: Driver) !?Waiting {
    var first: ?Waiting = null;
    for (driver.storage.lanes()) |*lane| {
        const due = try (try driver.run(lane, .app_wait)).?.app_wait orelse continue;
        if (first == null or due.wait_until < first.?.due.wait_until) first = .{ .lane = lane, .due = due };
    }
    return first;
}

pub fn nextAppCallDue(storage: *Store) !?u64 {
    const driver = try Driver.open(std.testing.allocator, storage);
    defer driver.close();
    const first = try firstAppWait(driver) orelse return null;
    return first.due.wait_until;
}

pub fn expireAppCall(storage: *Store, now_ms: u64, faults: Faults) !bool {
    const driver = try Driver.open(std.testing.allocator, storage);
    defer driver.close();
    const first = try firstAppWait(driver) orelse return false;
    return (try driver.run(first.lane, .{ .expire = .{ .action_id = first.due.action_id, .now_ms = now_ms, .faults = faults } })).?.expire;
}

pub fn publishActionValue(storage: *Store, handle: []const u8, key: []const u8, payload: []const u8) !action_value.Result {
    return storage.publishActionValueFrom(null, handle, key, payload, .{});
}

pub fn publishActionValueFaulted(storage: *Store, handle: []const u8, key: []const u8, payload: []const u8, faults: Faults) !action_value.Result {
    return storage.publishActionValueFrom(null, handle, key, payload, faults);
}

fn noDirectories(_: std.mem.Allocator, _: std.Io, _: []const u8) ![]const []const u8 {
    return &.{};
}

fn noCapture(_: std.mem.Allocator, _: std.Io, _: []const @import("../skills.zig").Entry, _: []const []const u8) !?MessageCapture {
    return null;
}

pub const no_files: capture.Files = .{ .directories = noDirectories, .capture = noCapture };

fn lockDriver(storage: *Store) void {
    serial.lockUncancelable(storage.io);
    while (heldElsewhere(storage)) freed.waitUncancelable(storage.io, &serial);
}

fn heldElsewhere(storage: *Store) bool {
    for (storage.lanes()) |*lane| if (linkTo(lane).*) |held| if (held.owner != std.Thread.getCurrentId()) return true;
    return false;
}

const Home = struct {
    lane: *Lane,
    loop: mail_round.MailLoop,
    own: Unit,
    wake: DispatchWake,
    unit: *Unit,
    attached: bool,
    noticed: bool,

    fn step(home: *Home) !bool {
        const moved = try home.loop.advance();
        if (!home.unit.receive(false)) return moved;
        while (!home.unit.idle()) if (!home.unit.advance()) home.unit.awaitForTesting();
        return true;
    }
};

const Homes = struct {
    const Notices = enum { hold, serve, rescan };

    allocator: std.mem.Allocator,
    all: []Home,
    was_driving: bool,

    fn open(allocator: std.mem.Allocator, storage: *Store, files: capture.Files, faults: Faults, notices: Notices) !?Homes {
        lockDriver(storage);
        errdefer serial.unlock(storage.io);
        for (storage.lanes()) |*lane| if (lane.unit != null and linkTo(lane).* == null) {
            serial.unlock(storage.io);
            return null;
        };
        const all = try allocator.alloc(Home, storage.lanes().len);
        errdefer allocator.free(all);
        var opened: usize = 0;
        const homes: Homes = .{ .allocator = allocator, .all = all, .was_driving = driving };
        errdefer closeHomes(all[0..opened]);
        for (all, storage.lanes()) |*home, *lane| {
            home.lane = lane;
            if (linkTo(lane).*) |held| {
                home.unit = &held.unit;
                home.attached = false;
            } else {
                home.wake = try DispatchWake.init();
                errdefer home.wake.deinit();
                home.own.init(lane);
                home.unit = &home.own;
                home.attached = true;
                if (!lane.attachForTesting(home.unit, home.wake.sender())) return error.StoreFenced;
            }
            const noticed = lane.takeMailNotice();
            home.noticed = notices == .rescan or (notices == .hold and noticed);
            if (notices == .rescan or (notices == .serve and noticed)) lane.noticeMail();
            home.loop.init(storage, lane, faults, files);
            opened += 1;
        }
        driving = true;
        return homes;
    }

    fn closeHomes(all: []Home) void {
        for (all) |*home| if (home.attached) home.unit.stop();
        for (all) |*home| drive(home.unit);
        for (all) |*home| std.debug.assert(home.loop.drain());
        for (all) |*home| {
            if (home.attached) {
                home.unit.detach();
                home.wake.deinit();
            }
            if (home.noticed) home.lane.noticeMail();
        }
    }

    fn deinit(homes: Homes, storage: *Store) void {
        closeHomes(homes.all);
        homes.allocator.free(homes.all);
        driving = homes.was_driving;
        serial.unlock(storage.io);
    }

    fn waiting(homes: Homes) bool {
        for (homes.all) |*home| if (home.loop.waiting) return true;
        return false;
    }

    fn sweep(homes: Homes) !bool {
        var moved = false;
        for (homes.all) |*home| moved = try home.step() or moved;
        return moved;
    }
};

pub fn birth(allocator: std.mem.Allocator, storage: *Store, pending: *mail_round.Birth) !bool {
    {
        const homes = try Homes.open(allocator, storage, no_files, .{}, .hold) orelse return false;
        defer homes.deinit(storage);
        std.debug.assert(try pending.enqueue(storage));
        while (!pending.returned()) {
            var moved = false;
            for (homes.all) |*home| {
                home.noticed = home.lane.takeMailNotice() or home.noticed;
                moved = try home.step() or moved;
            }
            if (!moved) for (homes.all) |*home| home.lane.awaitAnswers();
        }
    }
    try pending.wait(storage);
    return true;
}

threadlocal var given: ?*const MessageCapture = null;

fn giveCapture(_: std.mem.Allocator, _: std.Io, _: []const @import("../skills.zig").Entry, _: []const []const u8) !?MessageCapture {
    return if (given) |captured| captured.* else null;
}

pub fn deliverCaptured(allocator: std.mem.Allocator, storage: *Store, captured: ?*const MessageCapture, faults: Faults) !void {
    given = captured;
    return deliverMail(allocator, storage, .{ .directories = noDirectories, .capture = giveCapture }, faults);
}

pub fn deliverMail(allocator: std.mem.Allocator, storage: *Store, files: capture.Files, faults: Faults) !void {
    return deliver(allocator, storage, files, faults, .rescan);
}

pub fn deliverNoticedMail(allocator: std.mem.Allocator, storage: *Store) !void {
    return deliver(allocator, storage, no_files, .{}, .serve);
}

fn deliver(allocator: std.mem.Allocator, storage: *Store, files: capture.Files, faults: Faults, notices: Homes.Notices) !void {
    const homes = try Homes.open(allocator, storage, files, faults, notices) orelse return error.StoreAlreadyDriven;
    defer homes.deinit(storage);
    while (try homes.sweep() or homes.waiting()) for (homes.all) |*home| home.lane.awaitAnswers();
}

const Driver = struct {
    const Seat = struct { unit: Unit, wake: DispatchWake, attached: bool };

    allocator: std.mem.Allocator,
    storage: *Store,
    seats: []Seat,

    fn open(allocator: std.mem.Allocator, storage: *Store) !Driver {
        lockDriver(storage);
        errdefer serial.unlock(storage.io);
        if (storage.isFenced()) return error.StoreFenced;
        const seats = try allocator.alloc(Seat, storage.lanes().len);
        errdefer allocator.free(seats);
        var taken: usize = 0;
        errdefer leaveFirstLaneLast(seats[0..taken]);
        for (seats, storage.lanes()) |*seat, *lane| {
            seat.unit.init(lane);
            seat.wake = try DispatchWake.init();
            errdefer seat.wake.deinit();
            seat.attached = lane.attachForTesting(&seat.unit, seat.wake.sender());
            if (!seat.attached and !(lane.ownsCurrentThread() and lane.acceptsClients() and lane.available())) return error.StoreFenced;
            taken += 1;
        }
        driving = true;
        return .{ .allocator = allocator, .storage = storage, .seats = seats };
    }

    fn leave(seat: *Seat) void {
        if (seat.attached) {
            seat.unit.stop();
            seat.unit.detach();
        }
        seat.wake.deinit();
    }

    fn leaveFirstLaneLast(seats: []Seat) void {
        var left = seats.len;
        while (left != 0) : (left -= 1) leave(&seats[left - 1]);
    }

    fn close(d: Driver) void {
        leaveFirstLaneLast(d.seats);
        d.allocator.free(d.seats);
        driving = false;
        serial.unlock(d.storage.io);
    }

    fn run(d: Driver, lane: *Lane, request: Unit.Request) !?Unit.Result {
        const unit = &d.seats[lane.index].unit;
        if (!try unit.submit(request)) return null;
        return settle(unit);
    }

    fn settle(unit: *Unit) Unit.Result {
        unit.settleUngroupedForTesting();
        return unit.completion();
    }

    fn survey(d: Driver, paused: bool, capacity: action_domain.Capacity) !void {
        for (d.seats) |*seat| {
            if (try seat.unit.survey(paused, capacity)) try settle(&seat.unit).survey;
        }
    }
};

pub fn recoverOnRestart(storage: *Store) !void {
    const driver = try Driver.open(std.testing.allocator, storage);
    defer driver.close();
    for (storage.lanes()) |*lane| {
        while (try driver.run(lane, .{ .recover = .{ .actions = .empty(), .models = .empty() } })) |result| {
            _ = try result.recovery;
        }
    }
}

pub fn dispatchWork(allocator: std.mem.Allocator, storage: *Store, paused: bool, capacity: action_domain.Capacity) !DispatchWork {
    const driver = try Driver.open(allocator, storage);
    defer driver.close();
    try driver.survey(paused, capacity);
    var work: DispatchWork = .{ .core = false, .mcp = false, .bash = false, .message = false, .tool_continuation = false, .retry = false, .retry_waiting = false };
    for (storage.lanes()) |*lane| {
        try lane.checkSurveyForTesting(paused, capacity);
        work = work.merge(lane.surveyedWork(paused, capacity));
    }
    return work;
}

pub fn nextCoreWork(allocator: std.mem.Allocator, storage: *Store, capacity: action_domain.Capacity) !?action_domain.CoreWork {
    return nextPicked(allocator, storage, .core, capacity);
}

pub fn nextAction(allocator: std.mem.Allocator, storage: *Store, comptime runner: tool_record.Runner, capacity: action_domain.Capacity) !?action_domain.ReadyAction {
    return nextPicked(allocator, storage, runner, capacity);
}

fn nextPicked(allocator: std.mem.Allocator, storage: *Store, comptime runner: tool_record.Runner, capacity: action_domain.Capacity) !?(if (runner == .core) action_domain.CoreWork else action_domain.ReadyAction) {
    const driver = try Driver.open(allocator, storage);
    defer driver.close();
    const order = storage.turnOrder();
    for (order.lanes[0..order.len]) |index| {
        const lane = &storage.lanes()[index];
        while (true) {
            try driver.survey(false, capacity);
            const left = lane.ready.leftOut().count();
            const picked = if (runner == .core) try (try driver.run(lane, .{ .pick_core = capacity })).?.core_pick else try Store.nextActionHeld(lane, runner, capacity);
            if (picked) |work| {
                storage.turnServed(lane);
                return work;
            }
            if (lane.ready.leftOut().count() == left) break;
        }
    }
    return null;
}

pub fn coreWrite(allocator: std.mem.Allocator, lane: *Lane, faults: Faults, input: @FieldType(Unit.CoreWrite, "input")) !void {
    const driver = try Driver.open(allocator, lane.host);
    defer driver.close();
    return (try driver.run(lane, .{ .core_write = .{ .faults = faults, .input = input } })).?.core_done;
}

pub fn stopAction(allocator: std.mem.Allocator, lane: *Lane, source: action_domain.ActionAttemptBinding, target: u64, faults: Faults) !@import("domain/action_stop.zig").Outcome {
    const driver = try Driver.open(allocator, lane.host);
    defer driver.close();
    return (try driver.run(lane, .{ .stop = .{ .binding = source, .target = target, .faults = faults } })).?.stopped;
}

pub fn prepareModels(allocator: std.mem.Allocator, storage: *Store, preparation: *admission.AdmissionPreparation) !void {
    const driver = try Driver.open(allocator, storage);
    defer driver.close();
    return prepare(driver, preparation);
}

fn prepare(driver: Driver, preparation: *admission.AdmissionPreparation) !void {
    try (try driver.run(driver.storage.bindTo(&preparation.owner()), .{ .prepare = preparation })).?.preparation;
}

pub fn admitModels(allocator: std.mem.Allocator, storage: *Store, kind: admission.ModelAdmissionKind, faults: Faults, start: ?historical.RequestStart, preparation: *admission.AdmissionPreparation, out: []admission.AttemptAdmission) !usize {
    if (out.len == 0) return 0;
    errdefer preparation.deinit();
    const driver = try Driver.open(allocator, storage);
    defer driver.close();
    var opened = false;
    errdefer if (opened) start.?.view.close();
    var step: usize = 0;
    while (true) : (step += 1) switch (preparation.next()) {
        .pressure, .floor => return if (step == 0) blk: {
            try prepare(driver, preparation);
            break :blk 0;
        } else 0,
        .dropped, .measure, .freeze => try prepare(driver, preparation),
        .idle => {
            const width = @min(out.len, Store.AdmissionUnit.limit);
            try driver.survey(false, .fromFree(width, true));
            const lane = if (preparation.pending()) storage.bindTo(&preparation.owner()) else storage.turnLane(kind);
            var fallback = false;
            const count = admitted: {
                const done = (try driver.run(lane, .{ .admit = .{ .kind = kind, .preparation = preparation, .width = width, .first = start, .faults = faults } })).?.admission;
                for (done.saved) |saved| {
                    opened = opened or saved.request_started;
                    lane.finishAttempt(.of(saved.permit.binding), null);
                }
                const saved = try done.result;
                @memcpy(out[0..saved], done.saved);
                fallback = done.fallback;
                break :admitted saved;
            };
            if (count != 0) storage.turnServed(lane);
            if (count != 0 or (!fallback and preparation.next() == .idle)) return count;
        },
    };
}

pub fn admitModelAttemptStep(allocator: std.mem.Allocator, storage: *Store, kind: admission.ModelAdmissionKind, faults: Faults, start: ?historical.RequestStart, preparation: *admission.AdmissionPreparation) !admission.AdmissionProgress {
    var out: [1]admission.AttemptAdmission = undefined;
    if (try admitModels(allocator, storage, kind, faults, start, preparation, &out) != 0) return .{ .done = out[0] };
    return if (preparation.pending()) .progress else .{ .done = null };
}

pub fn admitModelAttemptInto(allocator: std.mem.Allocator, storage: *Store, kind: admission.ModelAdmissionKind, faults: Faults, start: ?historical.RequestStart) !?admission.AttemptAdmission {
    const preparation = try allocator.create(admission.AdmissionPreparation);
    defer allocator.destroy(preparation);
    preparation.init();
    defer preparation.deinit();
    while (true) switch (try admitModelAttemptStep(allocator, storage, kind, faults, start, preparation)) {
        .progress => {},
        .done => |selected| return selected,
    };
}

pub fn admitModelAttempt(allocator: std.mem.Allocator, storage: *Store, kind: admission.ModelAdmissionKind, faults: Faults) !?admission.AttemptAdmission {
    return admitModelAttemptInto(allocator, storage, kind, faults, null);
}

pub fn admitNextModelAttempt(allocator: std.mem.Allocator, storage: *Store, faults: Faults) !?admission.AttemptAdmission {
    return try admitModelAttempt(allocator, storage, .message, faults) orelse
        admitModelAttempt(allocator, storage, .tool_continuation, faults);
}

pub fn tryAdmitNextModelRetry(allocator: std.mem.Allocator, storage: *Store, active: action_domain.ActiveOperationFilter, faults: Faults, scheduled: ?*?u64) !?admission.AttemptAdmission {
    const driver = try Driver.open(allocator, storage);
    defer driver.close();
    const now_ms: u64 = @intCast(std.Io.Timestamp.now(storage.io, .real).toMilliseconds());
    while (true) {
        try driver.survey(false, .fromFree(1, true));
        if (scheduled) |next| {
            next.* = null;
            for (storage.lanes()) |*lane| if (lane.nextAdmittedRetry(now_ms)) |due| {
                next.* = @min(due, next.* orelse due);
            };
        }
        var declined = false;
        for (storage.lanes()) |*lane| {
            const done = (try driver.run(lane, .{ .retry = .{ .now_ms = now_ms, .reach = .scheduled_and_running, .active = active, .faults = faults } }) orelse continue).admission;
            if (try done.result == 0) {
                declined = true;
                continue;
            }
            const saved = done.saved[0];
            lane.finishAttempt(.of(saved.permit.binding), null);
            return saved;
        }
        if (!declined) return null;
    }
}

pub fn admitNextBash(allocator: std.mem.Allocator, storage: *Store, capacity: action_domain.Capacity, timeout_ms: u64, faults: Faults, out: *action_domain.ActionExecutionInput) !?action_domain.ActionAttemptAdmission {
    const driver = try Driver.open(allocator, storage);
    defer driver.close();
    const order = storage.turnOrder();
    for (order.lanes[0..order.len]) |index| {
        const lane = &storage.lanes()[index];
        while (true) {
            try driver.survey(false, capacity);
            const done = try driver.run(lane, .{ .bash = .{ .reservation = .{ .out = out, .capacity = capacity, .timeout_ms = timeout_ms }, .faults = faults } }) orelse break;
            const saved = try done.bash orelse continue;
            lane.finishAttempt(.of(saved.permit.binding), null);
            storage.turnServed(lane);
            return saved;
        }
    }
    return null;
}
