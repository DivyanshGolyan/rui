const std = @import("std");
const core = @import("Store.zig");
const Store = core.Store;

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

pub const Ownership = struct {
    db: *Store,

    pub fn end(self: Ownership) void {
        const state = self.db.mailState();
        state.driver.store(0, .release);
        driveSeat(self.db, state, std.Thread.getCurrentId());
    }
};

pub fn acquire(db: *Store) Ownership {
    const state = db.mailState();
    const me = std.Thread.getCurrentId();
    std.debug.assert(state.driver.load(.monotonic) != me);
    acquireSpin(state, me);
    return .{ .db = db };
}

pub fn serve(db: *Store, comptime body: anytype, args: anytype) ReturnOf(body) {
    const state = db.mailState();
    const me = std.Thread.getCurrentId();
    if (state.driver.load(.monotonic) == me) return @call(.auto, body, args);
    const Call = CallOf(body, @TypeOf(args));
    var call: Call = .{ .request = .{ .run = Call.run }, .args = args };
    enqueue(db, state, &call.request);
    db.peerCommitted();
    driveSeat(db, state, me);
    call.request.done.waitUncancelable(db.io);
    return call.result;
}

pub fn runQueued(db: *Store, state: *core.MailState) bool {
    var ran = false;
    while (pop(db, state)) |request| {
        request.run(request);
        request.done.set(db.io);
        ran = true;
    }
    return ran;
}

pub fn queuedForTesting(db: *Store) bool {
    return queued(db, db.mailState());
}

fn driveSeat(db: *Store, state: *core.MailState, me: std.Thread.Id) void {
    while (state.driver.cmpxchgStrong(0, me, .acquire, .monotonic) == null) {
        _ = runQueued(db, state);
        state.driver.store(0, .release);
        // A request appended after the last pop but before the release must not be stranded.
        if (!queued(db, state)) return;
    }
}

fn acquireSpin(state: *core.MailState, me: std.Thread.Id) void {
    while (state.driver.cmpxchgStrong(0, me, .acquire, .monotonic) != null) std.Thread.yield() catch {};
}

fn enqueue(db: *Store, state: *core.MailState, request: *Request) void {
    state.requests.lock.lockUncancelable(db.io);
    defer state.requests.lock.unlock(db.io);
    request.next = null;
    if (state.requests.tail) |tail| tail.next = request else state.requests.head = request;
    state.requests.tail = request;
}

fn pop(db: *Store, state: *core.MailState) ?*Request {
    state.requests.lock.lockUncancelable(db.io);
    defer state.requests.lock.unlock(db.io);
    const request = state.requests.head orelse return null;
    state.requests.head = request.next;
    if (state.requests.head == null) state.requests.tail = null;
    return request;
}

fn queued(db: *Store, state: *core.MailState) bool {
    state.requests.lock.lockUncancelable(db.io);
    defer state.requests.lock.unlock(db.io);
    return state.requests.head != null;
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
