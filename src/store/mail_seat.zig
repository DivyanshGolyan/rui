const std = @import("std");
const builtin = @import("builtin");

pub const Request = struct {
    run: *const fn (*Request) void,
    next: ?*Request = null,
    done: std.Io.Event = .unset,
};

pub const Requests = struct {
    lock: std.Io.Mutex = .init,
    head: ?*Request = null,
    tail: ?*Request = null,
};

pub const Pause = struct {
    reached: std.atomic.Value(bool) = .init(false),
    release: std.Io.Event = .unset,
};

pub const Announce = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque) void,
};

pub const Seat = struct {
    driver: std.atomic.Value(std.Thread.Id) = .init(0),
    owner: std.atomic.Value(std.Thread.Id) = .init(0),
    requests: Requests = .{},
    pause: if (builtin.is_test) ?*Pause else void = if (builtin.is_test) null else {},
    driver_waits: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {},
};

pub const Ownership = struct {
    seat: *Seat,
    io: std.Io,

    pub fn end(self: Ownership) void {
        self.seat.owner.store(0, .release);
        self.seat.driver.store(0, .release);
        driveSeat(self.seat, self.io, std.Thread.getCurrentId());
    }
};

pub fn acquire(seat: *Seat, io: std.Io) Ownership {
    const me = std.Thread.getCurrentId();
    std.debug.assert(seat.driver.load(.monotonic) != me);
    acquireSpin(seat, me);
    seat.owner.store(me, .release);
    return .{ .seat = seat, .io = io };
}

pub fn ownedHere(seat: *const Seat) bool {
    return seat.owner.load(.acquire) == std.Thread.getCurrentId();
}

pub fn noteWait(seat: *Seat) void {
    if (comptime builtin.is_test) {
        if (ownedHere(seat)) seat.driver_waits += 1;
    }
}

pub fn waitsForTesting(seat: *const Seat) usize {
    comptime std.debug.assert(builtin.is_test);
    return seat.driver_waits;
}

pub fn serve(
    seat: *Seat,
    io: std.Io,
    announce: ?Announce,
    comptime body: anytype,
    args: anytype,
) ReturnOf(body) {
    const me = std.Thread.getCurrentId();
    if (seat.driver.load(.monotonic) == me) return @call(.auto, body, args);
    const Call = CallOf(body, @TypeOf(args));
    var call: Call = .{ .request = .{ .run = Call.run }, .args = args };
    enqueue(seat, io, &call.request);
    if (announce) |wake| wake.run(wake.context);
    driveSeat(seat, io, me);
    call.request.done.waitUncancelable(io);
    return call.result;
}

pub fn runQueued(seat: *Seat, io: std.Io) bool {
    var ran = false;
    while (pop(seat, io)) |request| {
        request.run(request);
        request.done.set(io);
        ran = true;
    }
    return ran;
}

pub fn queuedForTesting(seat: *Seat, io: std.Io) bool {
    comptime std.debug.assert(builtin.is_test);
    return queued(seat, io);
}

pub fn enqueueForTesting(seat: *Seat, io: std.Io, request: *Request) void {
    comptime std.debug.assert(builtin.is_test);
    enqueue(seat, io, request);
}

fn driveSeat(seat: *Seat, io: std.Io, me: std.Thread.Id) void {
    while (seat.driver.cmpxchgStrong(0, me, .acquire, .monotonic) == null) {
        _ = runQueued(seat, io);
        seat.driver.store(0, .release);
        if (comptime builtin.is_test) {
            if (seat.pause) |pause| {
                pause.reached.store(true, .release);
                pause.release.waitUncancelable(io);
            }
        }
        if (!queued(seat, io)) return;
    }
}

fn acquireSpin(seat: *Seat, me: std.Thread.Id) void {
    while (seat.driver.cmpxchgStrong(0, me, .acquire, .monotonic) != null) std.Thread.yield() catch {};
}

fn enqueue(seat: *Seat, io: std.Io, request: *Request) void {
    seat.requests.lock.lockUncancelable(io);
    defer seat.requests.lock.unlock(io);
    request.next = null;
    if (seat.requests.tail) |tail| tail.next = request else seat.requests.head = request;
    seat.requests.tail = request;
}

fn pop(seat: *Seat, io: std.Io) ?*Request {
    seat.requests.lock.lockUncancelable(io);
    defer seat.requests.lock.unlock(io);
    const request = seat.requests.head orelse return null;
    seat.requests.head = request.next;
    if (seat.requests.head == null) seat.requests.tail = null;
    return request;
}

fn queued(seat: *Seat, io: std.Io) bool {
    seat.requests.lock.lockUncancelable(io);
    defer seat.requests.lock.unlock(io);
    return seat.requests.head != null;
}

fn ReturnOf(comptime body: anytype) type {
    return @typeInfo(@TypeOf(body)).@"fn".return_type.?;
}

fn CallOf(comptime body: anytype, comptime Args: type) type {
    return struct {
        request: Request,
        args: Args,
        result: ReturnOf(body) = undefined,

        fn run(request: *Request) void {
            const call: *@This() = @fieldParentPtr("request", request);
            call.result = @call(.auto, body, call.args);
        }
    };
}
