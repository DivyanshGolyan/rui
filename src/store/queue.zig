const std = @import("std");
const builtin = @import("builtin");

pub const Measurement = struct {
    threadlocal var active: ?*Measurement = null;
    ns: u64 = 0,

    pub fn start(self: *Measurement) void {
        std.debug.assert(active == null);
        active = self;
    }

    pub fn stop(self: *Measurement) void {
        std.debug.assert(active == self);
        active = null;
    }

    fn now(io: std.Io) u64 {
        return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
    }

    fn begin(io: std.Io) ?u64 {
        return if (active != null) now(io) else null;
    }

    fn end(io: std.Io, began: ?u64) void {
        if (began) |at| active.?.ns +|= now(io) -| at;
    }
};

pub const Queue = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    released: std.Io.Condition = .init,
    owner: enum { none, offline } = .none,
    batch: Batch,
    observed: bool = false,
    testing: if (builtin.is_test) struct {
        grouped: std.atomic.Value(bool) = .init(false),
        waiting: std.atomic.Value(usize) = .init(0),
        locked_waits: usize = 0,
    } else void = if (builtin.is_test) .{} else {},

    pub const Settlement = enum { durable, committed_but_fenced, failed };

    pub const Proof = union(enum) {
        settled: Settlement,
        pending: u64,
    };

    pub const Batch = struct {
        offline: ?*const fn (*anyopaque) bool = null,
        start: *const fn (*anyopaque) void,
        finish: *const fn (*anyopaque, may_hold: bool) bool,
        arm: *const fn (*anyopaque, bool) void,
        recover: *const fn (*anyopaque) bool,
        request: *const fn (*anyopaque, ?*anyopaque) Proof,
        wait: *const fn (*anyopaque, u64) Settlement,
    };

    pub const Completion = union(enum) {
        rejected,
        accepted: ?Settlement,

        pub fn lost(self: Completion) bool {
            return self == .rejected or self.accepted == .failed;
        }
    };

    pub fn init(io: std.Io, batch: Batch) Queue {
        return .{ .io = io, .batch = batch };
    }

    fn coordinate(self: *Queue) void {
        self.mutex.lockUncancelable(self.io);
    }

    pub fn hold(self: *Queue) void {
        self.coordinate();
        defer self.mutex.unlock(self.io);
        while (self.owner != .none) self.released.waitUncancelable(self.io, &self.mutex);
        self.move(.held);
    }

    pub fn release(self: *Queue) void {
        self.coordinate();
        defer self.mutex.unlock(self.io);
        self.move(.released);
        self.released.signal(self.io);
    }

    fn move(self: *Queue, event: enum { held, released }) void {
        self.owner = switch (event) {
            .held => blk: {
                std.debug.assert(self.owner == .none);
                break :blk .offline;
            },
            .released => blk: {
                std.debug.assert(self.owner == .offline);
                break :blk .none;
            },
        };
    }

    fn offline(self: *Queue, context: *anyopaque) bool {
        const check = self.batch.offline orelse return true;
        return check(context);
    }

    pub fn lockedForTesting(self: *Queue) bool {
        comptime std.debug.assert(builtin.is_test);
        self.coordinate();
        defer self.mutex.unlock(self.io);
        return self.owner == .offline;
    }

    pub const TestGroup = struct {
        queue: *Queue,

        pub fn end(self: TestGroup) void {
            self.queue.testing.grouped.store(false, .release);
        }
    };

    pub fn groupForTesting(self: *Queue) TestGroup {
        self.testing.grouped.store(true, .release);
        return .{ .queue = self };
    }

    pub fn groupedForTesting(self: *const Queue) bool {
        return builtin.is_test and self.testing.grouped.load(.acquire);
    }

    pub noinline fn run(self: *Queue, comptime body: anytype, context: Context(body), args: anytype) ReadAnswer(body) {
        return self.runFollowed(body, context, args, null);
    }

    pub noinline fn runFollowed(self: *Queue, comptime body: anytype, context: Context(body), args: anytype, follow: ?*anyopaque) ReadAnswer(body) {
        const began = Measurement.begin(self.io);
        defer Measurement.end(self.io, began);
        self.hold();
        if (!self.offline(context)) {
            self.release();
            return error.StoreFenced;
        }
        if (self.groupedForTesting()) {
            defer self.release();
            return @call(.auto, body, .{context} ++ args);
        }
        const handle = context;
        const proof = self.batch.request(handle, follow);
        switch (proof) {
            .settled => |settlement| if (settlement != .durable) {
                self.release();
                return error.StoreFenced;
            },
            .pending => {},
        }
        const answer = @call(.auto, body, .{context} ++ args);
        self.release();
        switch (proof) {
            .settled => return answer,
            .pending => |serial| {
                if (self.batch.wait(handle, serial) != .durable) return error.StoreFenced;
                return answer;
            },
        }
    }

    pub noinline fn runSettled(self: *Queue, comptime body: anytype, context: Context(body), args: anytype) ReadAnswer(body) {
        const began = Measurement.begin(self.io);
        defer Measurement.end(self.io, began);
        self.hold();
        defer self.release();
        if (!self.offline(context)) return error.StoreFenced;
        if (!self.groupedForTesting() and self.resolveHeld(context, self.batch.request(context, null)) != .durable) return error.StoreFenced;
        return @call(.auto, body, .{context} ++ args);
    }

    pub noinline fn write(self: *Queue, comptime body: anytype, context: Context(body), args: anytype) Answer(body) {
        return self.writeWithCompletion(body, context, args, null);
    }

    pub noinline fn writeWithCompletion(self: *Queue, comptime body: anytype, context: Context(body), args: anytype, completion: ?*Completion) Answer(body) {
        const observed = !self.groupedForTesting();
        const began = Measurement.begin(self.io);
        defer Measurement.end(self.io, began);
        if (builtin.is_test) _ = self.testing.waiting.fetchAdd(1, .monotonic);
        self.hold();
        if (builtin.is_test) _ = self.testing.waiting.fetchSub(1, .monotonic);
        if (!self.offline(context)) {
            self.release();
            if (completion) |dest| dest.* = .rejected;
            return switch (@typeInfo(Answer(body))) {
                .error_union => error.StoreFenced,
                else => .infrastructure_failure,
            };
        }
        self.observed = observed;
        self.batch.start(context);
        self.batch.arm(context, true);
        var answer = @call(.auto, body, .{context} ++ args);
        var ok = self.batch.finish(context, true);
        self.batch.arm(context, false);
        if (self.batch.recover(context)) {
            self.batch.start(context);
            answer = @call(.auto, body, .{context} ++ args);
            ok = self.batch.finish(context, false);
        }
        self.observed = false;
        const proof = if (ok and observed) self.batch.request(context, null) else null;
        self.release();
        const resolved: Completion = if (!ok) .rejected else .{ .accepted = if (proof) |known| self.resolve(context, known) else null };
        if (completion) |dest| dest.* = resolved;
        return if (resolved.lost()) lostAnswer(Answer(body), answer) else answer;
    }

    pub fn resolveHeld(self: *Queue, context: *anyopaque, proof: Proof) Settlement {
        if (builtin.is_test and proof == .pending) self.testing.locked_waits += 1;
        return self.resolve(context, proof);
    }

    fn resolve(self: *Queue, context: *anyopaque, proof: Proof) Settlement {
        return switch (proof) {
            .settled => |settlement| settlement,
            .pending => |serial| self.batch.wait(context, serial),
        };
    }

    pub noinline fn callHeld(self: *Queue, comptime body: anytype, context: Context(body), args: anytype) Answer(body) {
        const began = Measurement.begin(self.io);
        defer Measurement.end(self.io, began);
        self.hold();
        if (!self.offline(context)) {
            self.release();
            return error.StoreFenced;
        }
        const answer = @call(.auto, body, .{context} ++ args);
        if (answer) |_| {} else |_| self.release();
        return answer;
    }

    pub fn lostAnswer(comptime T: type, answer: T) T {
        return switch (@typeInfo(T)) {
            .error_union => |info| if (answer) |payload|
                (if (comptime isReply(info.payload)) lostAnswer(info.payload, payload) else error.StoreFenced)
            else |err|
                err,
            .@"enum", .@"union" => .infrastructure_failure,
            else => @compileError("a write answers an error union or a reply with infrastructure_failure: " ++ @typeName(T)),
        };
    }

    fn isReply(comptime T: type) bool {
        return switch (@typeInfo(T)) {
            .@"enum", .@"union" => @hasField(T, "infrastructure_failure"),
            else => false,
        };
    }

    fn ReadAnswer(comptime body: anytype) type {
        const answer = @typeInfo(Answer(body)).error_union;
        return (answer.error_set || error{StoreFenced})!answer.payload;
    }

    fn Context(comptime body: anytype) type {
        return @typeInfo(@TypeOf(body)).@"fn".param_types[0].?;
    }

    fn Answer(comptime body: anytype) type {
        return @typeInfo(@TypeOf(body)).@"fn".return_type.?;
    }
};

const Probe = struct {
    batches: Batches = .{},
    log: [32]u8 = undefined,
    len: std.atomic.Value(usize) = .init(0),

    fn note(self: *Probe, mark: u8) error{ Refused, StoreFenced }!void {
        self.log[self.len.fetchAdd(1, .monotonic)] = mark;
        if (mark == 'x') return error.Refused;
    }

    fn read(self: *Probe, mark: u8) error{Refused}!u8 {
        self.log[self.len.fetchAdd(1, .monotonic)] = mark;
        return mark;
    }

    fn attempt(self: *Probe, queue: *Queue, how: enum { read, write }, answer: *error{ Refused, StoreFenced }!void) void {
        answer.* = switch (how) {
            .read => queue.run(note, self, .{'q'}),
            .write => queue.write(note, self, .{'e'}),
        };
    }

    fn attemptRead(self: *Probe, queue: *Queue, answer: *error{ Refused, StoreFenced }!u8) void {
        answer.* = queue.run(read, self, .{'r'});
    }

    fn logged(self: *Probe) []const u8 {
        return self.log[0..self.len.load(.monotonic)];
    }
};

test "offline calls refuse a registered lane before requesting proof or invoking the body" {
    var hooks = Batches.hooks;
    hooks.offline = struct {
        fn check(_: *anyopaque) bool {
            return false;
        }
    }.check;
    var queue: Queue = .init(std.testing.io, hooks);
    var probe: Probe = .{};
    var result: Queue.Completion = .{ .accepted = .durable };
    try std.testing.expectError(error.StoreFenced, queue.run(Probe.read, &probe, .{'r'}));
    try std.testing.expectError(error.StoreFenced, queue.runSettled(Probe.read, &probe, .{'s'}));
    try std.testing.expectError(error.StoreFenced, queue.callHeld(Probe.note, &probe, .{'h'}));
    try std.testing.expectError(error.StoreFenced, queue.writeWithCompletion(Probe.note, &probe, .{'w'}, &result));
    try std.testing.expect(result == .rejected);
    try std.testing.expect(!queue.lockedForTesting());
    try std.testing.expectEqualStrings("", probe.logged());
    try std.testing.expectEqual(0, probe.batches.requests);
    try std.testing.expectEqual(0, probe.batches.started);
}

test "an offline body owns the queue without holding its mutex, on every path" {
    const Watched = struct {
        probe: Probe = .{},
        queue: Queue = .init(std.testing.io, Batches.hooks),
        bodies: usize = 0,

        fn body(probe: *Probe) error{ Refused, StoreFenced }!void {
            const self: *@This() = @fieldParentPtr("probe", probe);
            if (!self.queue.mutex.tryLock()) return error.Refused;
            const owner = self.queue.owner;
            self.queue.mutex.unlock(self.queue.io);
            if (owner != .offline) return error.Refused;
            self.bodies += 1;
        }
    };
    var watched: Watched = .{};
    const queue = &watched.queue;
    const probe = &watched.probe;
    try queue.write(Watched.body, probe, .{});
    try queue.run(Watched.body, probe, .{});
    try queue.runSettled(Watched.body, probe, .{});
    try queue.callHeld(Watched.body, probe, .{});
    queue.release();
    try std.testing.expectEqual(4, watched.bodies);
    try std.testing.expect(!queue.lockedForTesting());
}

test "a free Store runs the body on its caller, and a refusal lets it go" {
    var queue: Queue = .init(std.testing.io, Batches.hooks);
    var probe: Probe = .{};
    try queue.write(Probe.note, &probe, .{'a'});
    try std.testing.expectError(error.Refused, queue.callHeld(Probe.note, &probe, .{'x'}));
    try std.testing.expect(!queue.lockedForTesting());
    try queue.run(Probe.note, &probe, .{'b'});
    try std.testing.expectEqualStrings("axb", probe.logged());
}

const Batches = struct {
    started: u32 = 0,
    finished: u32 = 0,
    may_hold: u32 = 0,
    fail: bool = false,
    armed: u32 = 0,
    rerun: u32 = 0,
    requests: u32 = 0,
    waits: u32 = 0,
    requested_owned: u32 = 0,
    waited_unowned: u32 = 0,
    queue: ?*Queue = null,
    settled_at_request: ?Queue.Settlement = null,
    blocked: ?Gate = null,
    settlement: Queue.Settlement = .durable,

    const Gate = struct {
        entered: *std.Io.Event,
        open: *std.Io.Event,
    };

    const hooks: Queue.Batch = .{ .start = start, .finish = finish, .arm = arm, .recover = recover, .request = request, .wait = wait };

    fn of(context: *anyopaque) *Batches {
        const probe: *Probe = @ptrCast(@alignCast(context));
        return &probe.batches;
    }

    fn request(context: *anyopaque, _: ?*anyopaque) Queue.Proof {
        const self = of(context);
        self.requests += 1;
        if (self.queue) |queue| {
            if (queue.lockedForTesting()) self.requested_owned += 1;
        }
        if (self.settled_at_request) |settled| return .{ .settled = settled };
        return .{ .pending = 7 };
    }

    fn wait(context: *anyopaque, _: u64) Queue.Settlement {
        const self = of(context);
        self.waits += 1;
        if (self.queue) |queue| {
            if (!queue.lockedForTesting()) self.waited_unowned += 1;
        }
        if (self.blocked) |gate| {
            gate.entered.set(std.testing.io);
            gate.open.waitUncancelable(std.testing.io);
        }
        return self.settlement;
    }

    fn arm(context: *anyopaque, on: bool) void {
        const self = of(context);
        if (on) self.armed += 1;
    }

    fn recover(context: *anyopaque) bool {
        const self = of(context);
        if (self.rerun == 0) return false;
        self.rerun -= 1;
        return true;
    }

    fn start(context: *anyopaque) void {
        const self = of(context);
        self.started += 1;
    }

    fn finish(context: *anyopaque, may_hold: bool) bool {
        const self = of(context);
        self.finished += 1;
        if (may_hold) self.may_hold += 1;
        return !self.fail;
    }
};

test "a batch that ran again is never offered the hold that would answer its jobs undurably" {
    const io = std.testing.io;
    var queue: Queue = .init(io, Batches.hooks);
    var probe: Probe = .{ .batches = .{ .rerun = 1 } };
    const batches = &probe.batches;
    try queue.write(Probe.note, &probe, .{'a'});
    try std.testing.expectEqualStrings("aa", probe.logged());
    try std.testing.expectEqual(@as(u32, 2), batches.finished);
    try std.testing.expectEqual(@as(u32, 1), batches.may_hold);
}

test "a committed write keeps its answer when a post-commit read fenced the Store" {
    var queue: Queue = .init(std.testing.io, Batches.hooks);
    var probe: Probe = .{ .batches = .{ .settlement = .committed_but_fenced } };
    try queue.write(Probe.note, &probe, .{'w'});
    try std.testing.expectError(error.StoreFenced, queue.run(Probe.note, &probe, .{'r'}));
    try std.testing.expectEqualStrings("wr", probe.logged());
}

const Submit = struct {
    queue: *Queue,
    probe: *Probe,
    deferring: bool = false,
    outcome: Queue.Completion = .rejected,
    result: error{ Refused, StoreFenced }!void = undefined,

    fn run(self: *Submit) void {
        const deferral = if (self.deferring) self.queue.groupForTesting() else null;
        defer if (deferral) |ended| ended.end();
        self.result = self.queue.writeWithCompletion(Probe.note, self.probe, .{'a'}, &self.outcome);
    }
};

test "a write requests its sync while it owns the queue and waits for it after release" {
    const Row = struct {
        deferring: bool = false,
        reject: bool = false,
        rerun: u32 = 0,
        settled_at_request: ?Queue.Settlement = null,
        settlement: Queue.Settlement = .durable,
        requests: u32 = 1,
        waits: u32 = 1,
        outcome: Queue.Completion,
        fenced: bool = false,
    };
    const rows = [_]Row{
        .{ .outcome = .{ .accepted = .durable } },
        .{ .deferring = true, .requests = 0, .waits = 0, .outcome = .{ .accepted = null } },
        .{ .reject = true, .requests = 0, .waits = 0, .outcome = .rejected, .fenced = true },
        .{ .rerun = 1, .outcome = .{ .accepted = .durable } },
        .{ .settled_at_request = .failed, .waits = 0, .outcome = .{ .accepted = .failed }, .fenced = true },
        .{ .settled_at_request = .committed_but_fenced, .waits = 0, .outcome = .{ .accepted = .committed_but_fenced } },
        .{ .settlement = .failed, .outcome = .{ .accepted = .failed }, .fenced = true },
    };
    for (rows) |row| {
        var queue: Queue = .init(std.testing.io, Batches.hooks);
        var probe: Probe = .{ .batches = .{
            .queue = &queue,
            .rerun = row.rerun,
            .fail = row.reject,
            .settled_at_request = row.settled_at_request,
            .settlement = row.settlement,
        } };
        var submit: Submit = .{ .queue = &queue, .probe = &probe, .deferring = row.deferring };
        submit.run();
        try std.testing.expectEqual(row.requests, probe.batches.requests);
        try std.testing.expectEqual(row.requests, probe.batches.requested_owned);
        try std.testing.expectEqual(row.waits, probe.batches.waits);
        try std.testing.expectEqual(row.waits, probe.batches.waited_unowned);
        try std.testing.expect(std.meta.eql(row.outcome, submit.outcome));
        if (row.fenced) try std.testing.expectError(error.StoreFenced, submit.result) else try submit.result;
    }
}

test "a writer waiting for its sync does not hold the queue, so a deferring write on another thread completes" {
    const io = std.testing.io;
    var queue: Queue = .init(io, Batches.hooks);
    var entered: std.Io.Event = .unset;
    var open: std.Io.Event = .unset;
    var probe: Probe = .{ .batches = .{ .queue = &queue, .blocked = .{ .entered = &entered, .open = &open } } };
    var writer_answer: error{ Refused, StoreFenced }!void = undefined;
    const writer = try std.Thread.spawn(.{}, Probe.attempt, .{ &probe, &queue, .write, &writer_answer });
    entered.waitUncancelable(io);
    const deferral = queue.groupForTesting();
    try queue.write(Probe.note, &probe, .{'d'});
    deferral.end();
    open.set(io);
    writer.join();
    try writer_answer;
    try std.testing.expectEqualStrings("ed", probe.logged());
}

test "a read requests its sync under the queue, runs its body, and waits for the sync after release" {
    const Row = struct {
        deferring: bool = false,
        settled_at_request: ?Queue.Settlement = null,
        settlement: Queue.Settlement = .durable,
        requests: u32 = 1,
        waits: u32 = 1,
        ran: []const u8 = "r",
        fenced: bool = false,
    };
    const rows = [_]Row{
        .{},
        .{ .deferring = true, .requests = 0, .waits = 0 },
        .{ .settled_at_request = .durable, .waits = 0 },
        .{ .settled_at_request = .failed, .waits = 0, .ran = "", .fenced = true },
        .{ .settled_at_request = .committed_but_fenced, .waits = 0, .ran = "", .fenced = true },
        .{ .settlement = .failed, .fenced = true },
    };
    for (rows) |row| {
        var queue: Queue = .init(std.testing.io, Batches.hooks);
        var probe: Probe = .{ .batches = .{
            .queue = &queue,
            .settled_at_request = row.settled_at_request,
            .settlement = row.settlement,
        } };
        var deferral: ?Queue.TestGroup = null;
        if (row.deferring) deferral = queue.groupForTesting();
        const answer = queue.run(Probe.read, &probe, .{'r'});
        if (deferral) |held| held.end();
        if (row.fenced) try std.testing.expectError(error.StoreFenced, answer) else try std.testing.expectEqual('r', try answer);
        try std.testing.expectEqualStrings(row.ran, probe.logged());
        try std.testing.expectEqual(row.requests, probe.batches.requests);
        try std.testing.expectEqual(row.requests, probe.batches.requested_owned);
        try std.testing.expectEqual(row.waits, probe.batches.waits);
        try std.testing.expectEqual(row.waits, probe.batches.waited_unowned);
    }
}

test "a reader parked in its sync wait does not keep another thread out of the queue" {
    const io = std.testing.io;
    var queue: Queue = .init(io, Batches.hooks);
    var entered: std.Io.Event = .unset;
    var open: std.Io.Event = .unset;
    var probe: Probe = .{ .batches = .{ .queue = &queue, .blocked = .{ .entered = &entered, .open = &open } } };
    var reader_answer: error{ Refused, StoreFenced }!u8 = undefined;
    const reader = try std.Thread.spawn(.{}, Probe.attemptRead, .{ &probe, &queue, &reader_answer });
    entered.waitUncancelable(io);
    const deferral = queue.groupForTesting();
    try queue.write(Probe.note, &probe, .{'d'});
    deferral.end();
    open.set(io);
    reader.join();
    try std.testing.expectEqual('r', try reader_answer);
    try std.testing.expectEqualStrings("rd", probe.logged());
}
