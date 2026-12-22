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
    held: bool = false,
    head: ?*Job = null,
    tail: ?*Job = null,
    owner: std.atomic.Value(std.Thread.Id) = .init(0),
    deferring: std.atomic.Value(std.Thread.Id) = .init(0),
    owner_only: OwnerOnly = .{},
    batch: Batch,
    owned_waits: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {},

    pub const OwnerOnly = struct {
        observed: bool = false,
    };

    pub const Settlement = enum { durable, committed_but_fenced, failed };

    pub const Proof = union(enum) {
        settled: Settlement,
        pending: u64,
    };

    pub const Batch = struct {
        offline: ?*const fn (*anyopaque) bool = null,
        allowed: ?*const fn (*anyopaque) bool = null,
        start: *const fn (*anyopaque) void,
        finish: *const fn (*anyopaque, may_hold: bool) bool,
        finish_set: *const fn ([]const *anyopaque, []bool) void,
        closed: *const fn (*anyopaque) bool,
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

    const Outcome = union(enum) {
        rejected,
        accepted: ?Proof,
    };

    pub const Job = struct {
        next: ?*Job = null,
        context: ?*anyopaque = null,
        run: ?*const fn (*Job) void,
        done: std.Io.Event = .unset,
        own: bool,
        defers: bool = false,
        handed: bool = false,
        completion: Outcome = .rejected,

        fn call(job: *const Job, comptime body: anytype, args: anytype) Answer(body) {
            const context: Context(body) = @ptrCast(@alignCast(job.context.?));
            return @call(.auto, body, .{context} ++ args);
        }
    };

    pub const drain_limit = 64;

    pub fn init(io: std.Io, batch: Batch) Queue {
        return .{ .io = io, .held = true, .owner = .init(std.Thread.getCurrentId()), .batch = batch };
    }

    pub fn opened(self: *Queue) void {
        self.release();
    }

    pub noinline fn run(self: *Queue, comptime body: anytype, context: Context(body), args: anytype) ReadAnswer(body) {
        return self.runFollowed(body, context, args, null);
    }

    pub noinline fn runFollowed(self: *Queue, comptime body: anytype, context: Context(body), args: anytype, follow: ?*anyopaque) ReadAnswer(body) {
        const began = Measurement.begin(self.io);
        defer Measurement.end(self.io, began);
        var job: Job = .{ .context = context, .run = null, .own = true };
        std.debug.assert(self.take(&job));
        if (!self.allowed(job.context.?)) {
            self.release();
            return error.StoreFenced;
        }
        if (self.defers()) {
            defer self.release();
            return job.call(body, args);
        }
        const handle = job.context.?;
        const proof = self.batch.request(handle, follow);
        switch (proof) {
            .settled => |settlement| if (settlement != .durable) {
                self.release();
                return error.StoreFenced;
            },
            .pending => {},
        }
        const answer = job.call(body, args);
        self.release();
        switch (proof) {
            .settled => return answer,
            .pending => |serial| {
                std.debug.assert(!self.owned());
                if (self.batch.wait(handle, serial) != .durable) return error.StoreFenced;
                return answer;
            },
        }
    }

    pub noinline fn runSettled(self: *Queue, comptime body: anytype, context: Context(body), args: anytype) ReadAnswer(body) {
        const began = Measurement.begin(self.io);
        defer Measurement.end(self.io, began);
        var job: Job = .{ .context = context, .run = null, .own = true };
        std.debug.assert(self.take(&job));
        defer self.release();
        if (!self.allowed(job.context.?)) return error.StoreFenced;
        if (!self.defers() and self.settleNow(job.context.?, null) != .durable) return error.StoreFenced;
        return job.call(body, args);
    }

    pub noinline fn runBody(self: *Queue, comptime body: anytype, context: Context(body), args: anytype) Answer(body) {
        const began = Measurement.begin(self.io);
        defer Measurement.end(self.io, began);
        var job: Job = .{ .context = context, .run = null, .own = true };
        std.debug.assert(self.take(&job));
        defer self.release();
        return job.call(body, args);
    }

    fn allowed(self: *Queue, context: *anyopaque) bool {
        const check = self.batch.allowed orelse return true;
        return check(context);
    }

    pub fn noteWait(self: *Queue) void {
        if (comptime builtin.is_test) {
            if (self.owned()) self.owned_waits += 1;
        }
    }

    pub noinline fn write(self: *Queue, comptime body: anytype, context: Context(body), args: anytype) Answer(body) {
        return self.writeWithCompletion(body, context, args, null);
    }

    pub noinline fn writeWithCompletion(self: *Queue, comptime body: anytype, context: Context(body), args: anytype, completion: ?*Completion) Answer(body) {
        const began = Measurement.begin(self.io);
        defer Measurement.end(self.io, began);
        const Request = Write(body, @TypeOf(args));
        var request: Request = .{
            .job = .{ .context = context, .run = Request.run, .own = false, .defers = self.defers() },
            .args = args,
        };
        if (self.take(&request.job)) {
            if (!self.allowed(request.job.context.?)) {
                self.release();
                if (completion) |dest| dest.* = .rejected;
                return switch (@typeInfo(Answer(body))) {
                    .error_union => error.StoreFenced,
                    else => .infrastructure_failure,
                };
            }
            self.drain(&request.job);
        }
        const resolved = self.settleOutcome(request.job.context.?, request.job.completion);
        if (completion) |dest| dest.* = resolved;
        return if (resolved.lost()) lostAnswer(Answer(body), request.answer) else request.answer;
    }

    pub const set_max = 16;

    pub const SetItem = struct {
        context: *anyopaque,
        run: *anyopaque,
        input: ?*const anyopaque = null,
        began: bool = false,
        begin: *const fn (*SetItem) bool,
        end: *const fn (*SetItem) void,
        rerun: ?*const fn (*SetItem) void = null,
        after: ?*const fn (*SetItem) void = null,
        advance: *const fn (run: *anyopaque) bool,
        answered: *const fn (run: *anyopaque) bool,
        awaitAnswer: *const fn (run: *anyopaque) void,
        completion: Completion = .rejected,
    };

    pub noinline fn writeSet(self: *Queue, items: []SetItem, drive: *const fn ([]SetItem) void) void {
        const began = Measurement.begin(self.io);
        defer Measurement.end(self.io, began);
        std.debug.assert(items.len >= 1 and items.len <= set_max);
        for (items) |item| std.debug.assert(item.rerun != null);
        var job: Job = .{ .run = null, .own = true };
        std.debug.assert(self.take(&job));
        if (self.batch.offline) |offline| for (items) |item| if (!offline(item.context)) {
            self.release();
            return;
        };
        const owner_only = self.ownerOnly();
        owner_only.observed = !self.defers();
        for (items, 0..) |*item, index| {
            for (items[0..index]) |earlier| std.debug.assert(earlier.context != item.context);
            self.batch.start(item.context);
            self.batch.arm(item.context, true);
            item.began = item.begin(item);
        }
        drive(items);
        var contexts: [set_max]*anyopaque = undefined;
        var finished: [set_max]bool = undefined;
        var outcomes: [set_max]Outcome = undefined;
        for (items, 0..) |*item, index| {
            item.end(item);
            if (item.began) if (item.after) |after| after(item);
            contexts[index] = item.context;
        }
        self.batch.finish_set(contexts[0..items.len], finished[0..items.len]);
        for (items, 0..) |*item, index| {
            outcomes[index] = self.closeBatch(item.context, owner_only.observed, finished[index], item, rerunItem);
        }
        owner_only.observed = false;
        self.release();
        for (items, 0..) |*item, index| item.completion = self.settleOutcome(item.context, outcomes[index]);
    }

    pub noinline fn runSet(self: *Queue, items: []SetItem, drive: *const fn ([]SetItem) void) void {
        const began = Measurement.begin(self.io);
        defer Measurement.end(self.io, began);
        std.debug.assert(items.len >= 1 and items.len <= set_max);
        var job: Job = .{ .run = null, .own = true };
        std.debug.assert(self.take(&job));
        defer self.release();
        if (self.batch.offline) |offline| for (items) |item| if (!offline(item.context)) return;
        const observes = !self.defers();
        for (items, 0..) |*item, index| {
            for (items[0..index]) |earlier| std.debug.assert(earlier.context != item.context);
            item.completion = if (observes and self.settleNow(item.context, null) != .durable) .rejected else .{ .accepted = null };
            item.began = item.completion != .rejected and item.begin(item);
        }
        drive(items);
        for (items) |*item| item.end(item);
    }

    fn rerunItem(item: *anyopaque) void {
        const set: *SetItem = @ptrCast(@alignCast(item));
        set.rerun.?(set);
        if (set.began) if (set.after) |after| after(set);
    }

    pub noinline fn callHeld(self: *Queue, comptime body: anytype, context: Context(body), args: anytype) Answer(body) {
        const began = Measurement.begin(self.io);
        defer Measurement.end(self.io, began);
        var job: Job = .{ .context = context, .run = null, .own = true };
        std.debug.assert(self.take(&job));
        if (!self.allowed(job.context.?)) {
            self.release();
            return error.StoreFenced;
        }
        const answer = job.call(body, args);
        if (answer) |_| {} else |_| self.release();
        return answer;
    }

    pub const Deferral = struct {
        queue: *Queue,

        pub fn end(self: Deferral) void {
            self.queue.deferring.store(0, .monotonic);
        }
    };

    pub fn deferOnThisThread(self: *Queue) Deferral {
        self.deferring.store(std.Thread.getCurrentId(), .monotonic);
        return .{ .queue = self };
    }

    pub fn defers(self: *const Queue) bool {
        return std.Thread.getCurrentId() == self.deferring.load(.monotonic);
    }

    pub fn release(self: *Queue) void {
        self.drain(null);
    }

    fn closeBatch(self: *Queue, context: *anyopaque, observed: bool, closed_ok: bool, replayed: *anyopaque, replay: *const fn (*anyopaque) void) Outcome {
        var ok = closed_ok;
        self.batch.arm(context, false);
        if (self.batch.recover(context)) {
            self.batch.start(context);
            replay(replayed);
            ok = self.batch.finish(context, false);
        }
        return if (!ok) .rejected else .{ .accepted = if (observed) self.batch.request(context, null) else null };
    }

    noinline fn drain(self: *Queue, own: ?*Job) void {
        const owner_only = self.ownerOnly();
        var ran: u32 = 0;
        var batched: ?*Job = null;
        owner_only.observed = false;
        if (own) |job| {
            owner_only.observed = !job.defers;
            self.batch.start(job.context.?);
            self.batch.arm(job.context.?, true);
            job.run.?(job);
            job.next = null;
            batched = job;
        }
        while (true) {
            const context = if (batched) |last| last.context else null;
            const closed = if (context) |active| self.batch.closed(active) else false;
            self.mutex.lockUncancelable(self.io);
            const next = self.head;
            if (next) |job| if (!job.own and (self.batch.offline == null or self.batch.offline.?(job.context.?)) and ran < drain_limit and !closed and (context == null or context == job.context)) {
                self.pop();
                self.mutex.unlock(self.io);
                if (batched == null) {
                    self.batch.start(job.context.?);
                    self.batch.arm(job.context.?, true);
                }
                owner_only.observed = owner_only.observed or !job.defers;
                job.run.?(job);
                ran += 1;
                job.next = batched;
                batched = job;
                continue;
            };
            if (context) |active| {
                self.mutex.unlock(self.io);
                const closed_ok = self.batch.finish(active, true);
                const outcome = self.closeBatch(active, owner_only.observed, closed_ok, @ptrCast(&batched), replayJobs);
                owner_only.observed = false;
                answerBatch(self.io, batched, outcome);
                batched = null;
                continue;
            }
            const job = next orelse {
                self.held = false;
                self.owner.store(0, .monotonic);
                self.mutex.unlock(self.io);
                return;
            };
            self.pop();
            self.mutex.unlock(self.io);
            self.owner.store(0, .monotonic);
            job.handed = true;
            job.done.set(self.io);
            return;
        }
    }

    fn reversed(list: ?*Job) ?*Job {
        var result: ?*Job = null;
        var at = list;
        while (at) |job| {
            at = job.next;
            job.next = result;
            result = job;
        }
        return result;
    }

    fn replayJobs(list: *anyopaque) void {
        const jobs: *?*Job = @ptrCast(@alignCast(list));
        jobs.* = reversed(jobs.*);
        var at = jobs.*;
        while (at) |job| : (at = job.next) job.run.?(job);
    }

    fn pop(self: *Queue) void {
        const job = self.head.?;
        self.head = job.next;
        if (self.head == null) self.tail = null;
    }

    fn answerBatch(io: std.Io, batched: ?*Job, outcome: Outcome) void {
        var at = batched;
        while (at) |job| {
            at = job.next;
            job.completion = if (job.defers) forDeferring(outcome) else outcome;
            job.done.set(io);
        }
    }

    fn forDeferring(outcome: Outcome) Outcome {
        return switch (outcome) {
            .rejected => .rejected,
            .accepted => |proof| .{ .accepted = if (proof) |known| switch (known) {
                .settled => |settlement| if (settlement == .durable) null else known,
                .pending => null,
            } else null },
        };
    }

    fn settleNow(self: *Queue, context: *anyopaque, follow: ?*anyopaque) Settlement {
        return switch (self.batch.request(context, follow)) {
            .settled => |settlement| settlement,
            .pending => |serial| self.batch.wait(context, serial),
        };
    }

    fn settleOutcome(self: *Queue, context: *anyopaque, outcome: Outcome) Completion {
        std.debug.assert(!self.owned());
        return switch (outcome) {
            .rejected => .rejected,
            .accepted => |proof| .{ .accepted = if (proof) |known| switch (known) {
                .settled => |settlement| settlement,
                .pending => |serial| self.batch.wait(context, serial),
            } else null },
        };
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

    pub fn closing(self: *Queue) void {
        self.hold();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        std.debug.assert(self.head == null);
    }

    pub fn drainObserved(self: *Queue) bool {
        return self.ownerOnly().observed;
    }

    fn ownerOnly(self: *Queue) *OwnerOnly {
        std.debug.assert(self.owned());
        return &self.owner_only;
    }

    pub fn writeWaiting(self: *Queue) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return if (self.head) |job| !job.own else false;
    }

    pub fn owned(self: *const Queue) bool {
        return std.Thread.getCurrentId() == self.owner.load(.monotonic);
    }

    pub fn borrow(self: *Queue) void {
        comptime std.debug.assert(builtin.is_test);
        self.hold();
    }

    pub fn giveBack(self: *Queue) void {
        comptime std.debug.assert(builtin.is_test);
        self.release();
    }

    pub fn hold(self: *Queue) void {
        const began = Measurement.begin(self.io);
        defer Measurement.end(self.io, began);
        var job: Job = .{ .run = null, .own = true };
        std.debug.assert(self.take(&job));
    }

    fn take(self: *Queue, job: *Job) bool {
        std.debug.assert(!self.owned());
        self.mutex.lockUncancelable(self.io);
        if (!self.held) {
            self.held = true;
            self.mutex.unlock(self.io);
            self.owner.store(std.Thread.getCurrentId(), .monotonic);
            return true;
        }
        if (self.tail) |tail| tail.next = job else self.head = job;
        self.tail = job;
        self.mutex.unlock(self.io);
        job.done.waitUncancelable(self.io);
        if (!job.handed) return false;
        self.owner.store(std.Thread.getCurrentId(), .monotonic);
        return true;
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

    fn Write(comptime body: anytype, comptime Args: type) type {
        return struct {
            job: Job,
            args: Args,
            answer: Answer(body) = undefined,

            fn run(job: *Job) void {
                const self: *@This() = @fieldParentPtr("job", job);
                self.answer = job.call(body, self.args);
            }
        };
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

    fn other(self: *Probe, queue: *Queue, mark: u8, how: enum { run, write, held }) void {
        switch (how) {
            .run => queue.run(note, self, .{mark}) catch unreachable,
            .write => queue.write(note, self, .{mark}) catch unreachable,
            .held => {
                queue.callHeld(note, self, .{mark}) catch unreachable;
                queue.release();
            },
        }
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

pub fn waitQueued(queue: *Queue, count: usize) void {
    while (true) {
        queue.mutex.lockUncancelable(queue.io);
        defer queue.mutex.unlock(queue.io);
        var queued: usize = 0;
        var at = queue.head;
        while (at) |job| : (at = job.next) queued += 1;
        if (queued == count) return;
    }
}

test "a free Store runs the body on its caller, and a refusal lets it go" {
    var queue: Queue = .init(std.testing.io, Batches.hooks);
    queue.opened();
    var probe: Probe = .{};
    try queue.write(Probe.note, &probe, .{'a'});
    try std.testing.expectError(error.Refused, queue.callHeld(Probe.note, &probe, .{'x'}));
    try std.testing.expect(!queue.owned());
    try queue.run(Probe.note, &probe, .{'b'});
    try std.testing.expectEqualStrings("axb", probe.logged());
}

test "the holder runs queued writes in order, and hands the Store to anything else" {
    const io = std.testing.io;
    var queue: Queue = .init(io, Batches.hooks);
    queue.opened();
    var probe: Probe = .{};
    try queue.callHeld(Probe.note, &probe, .{'a'});
    const first = try std.Thread.spawn(.{}, Probe.other, .{ &probe, &queue, 'b', .write });
    waitQueued(&queue, 1);
    const second = try std.Thread.spawn(.{}, Probe.other, .{ &probe, &queue, 'c', .held });
    waitQueued(&queue, 2);
    const third = try std.Thread.spawn(.{}, Probe.other, .{ &probe, &queue, 'd', .write });
    waitQueued(&queue, 3);
    const fourth = try std.Thread.spawn(.{}, Probe.other, .{ &probe, &queue, 'e', .run });
    waitQueued(&queue, 4);
    try probe.note('h');
    queue.release();
    first.join();
    second.join();
    third.join();
    fourth.join();
    try std.testing.expectEqualStrings("ahbcde", probe.logged());
    try std.testing.expect(!queue.held);
}

const Batches = struct {
    started: u32 = 0,
    finished: u32 = 0,
    may_hold: u32 = 0,
    fail: bool = false,
    armed: u32 = 0,
    rerun: u32 = 0,
    closes: bool = false,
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

    const hooks: Queue.Batch = .{ .start = start, .finish = finish, .finish_set = finishSet, .closed = closed, .arm = arm, .recover = recover, .request = request, .wait = wait };

    fn of(context: *anyopaque) *Batches {
        const probe: *Probe = @ptrCast(@alignCast(context));
        return &probe.batches;
    }

    fn request(context: *anyopaque, _: ?*anyopaque) Queue.Proof {
        const self = of(context);
        self.requests += 1;
        if (self.queue) |queue| {
            if (queue.owned()) self.requested_owned += 1;
        }
        if (self.settled_at_request) |settled| return .{ .settled = settled };
        return .{ .pending = 7 };
    }

    fn wait(context: *anyopaque, _: u64) Queue.Settlement {
        const self = of(context);
        self.waits += 1;
        if (self.queue) |queue| {
            if (!queue.owned()) self.waited_unowned += 1;
        }
        if (self.blocked) |gate| {
            gate.entered.set(std.testing.io);
            gate.open.waitUncancelable(std.testing.io);
        }
        return self.settlement;
    }

    fn closed(context: *anyopaque) bool {
        const self = of(context);
        return self.closes;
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

    fn finishSet(contexts: []const *anyopaque, ok: []bool) void {
        for (contexts, ok) |context, *done| done.* = finish(context, true);
    }
};

test "a batch that ran again is never offered the hold that would answer its jobs undurably" {
    const io = std.testing.io;
    var queue: Queue = .init(io, Batches.hooks);
    queue.opened();
    var probe: Probe = .{ .batches = .{ .rerun = 1 } };
    const batches = &probe.batches;
    try queue.write(Probe.note, &probe, .{'a'});
    try std.testing.expectEqualStrings("aa", probe.logged());
    try std.testing.expectEqual(@as(u32, 2), batches.finished);
    try std.testing.expectEqual(@as(u32, 1), batches.may_hold);
}

test "writes queued behind the holder share one batch and hear it fail together" {
    const io = std.testing.io;
    var queue: Queue = .init(io, Batches.hooks);
    queue.opened();
    var probe: Probe = .{};
    const batches = &probe.batches;
    try queue.write(Probe.note, &probe, .{'a'});
    try std.testing.expectEqual(@as(u32, 1), batches.finished);
    try queue.callHeld(Probe.note, &probe, .{'h'});
    var threads: [3]std.Thread = undefined;
    for (&threads, "bcd", 1..) |*thread, mark, queued| {
        thread.* = try std.Thread.spawn(.{}, Probe.other, .{ &probe, &queue, mark, .write });
        waitQueued(&queue, queued);
    }
    queue.release();
    for (threads) |thread| thread.join();
    try std.testing.expectEqualStrings("ahbcd", probe.logged());
    try std.testing.expectEqual(@as(u32, 2), batches.started);
    try std.testing.expectEqual(@as(u32, 2), batches.finished);
    batches.closes = true;
    try queue.callHeld(Probe.note, &probe, .{'j'});
    for (&threads, "klm", 1..) |*thread, mark, queued| {
        thread.* = try std.Thread.spawn(.{}, Probe.other, .{ &probe, &queue, mark, .write });
        waitQueued(&queue, queued);
    }
    queue.release();
    for (threads) |thread| thread.join();
    try std.testing.expectEqualStrings("ahbcdjklm", probe.logged());
    try std.testing.expectEqual(@as(u32, 5), batches.started);
    try std.testing.expectEqual(@as(u32, 5), batches.finished);
    batches.closes = false;
    batches.fail = true;
    try queue.callHeld(Probe.note, &probe, .{'i'});
    var write_answer: error{ Refused, StoreFenced }!void = undefined;
    const lost = try std.Thread.spawn(.{}, Probe.attempt, .{ &probe, &queue, .write, &write_answer });
    waitQueued(&queue, 1);
    queue.release();
    lost.join();
    try std.testing.expectError(error.StoreFenced, write_answer);
    try std.testing.expectError(error.StoreFenced, queue.write(Probe.note, &probe, .{'f'}));
}

test "a batch that lost its connection with nothing saved runs once more, whole and in order" {
    const io = std.testing.io;
    var queue: Queue = .init(io, Batches.hooks);
    queue.opened();
    var probe: Probe = .{};
    const batches = &probe.batches;
    try queue.run(Probe.note, &probe, .{'r'});
    try std.testing.expectEqual(@as(u32, 0), batches.armed);
    try queue.callHeld(Probe.note, &probe, .{'h'});
    var threads: [3]std.Thread = undefined;
    for (&threads, "bcd", 1..) |*thread, mark, queued| {
        thread.* = try std.Thread.spawn(.{}, Probe.other, .{ &probe, &queue, mark, .write });
        waitQueued(&queue, queued);
    }
    batches.rerun = 1;
    const started = batches.started;
    queue.release();
    for (threads) |thread| thread.join();
    try std.testing.expectEqualStrings("rhbcdbcd", probe.logged());
    try std.testing.expectEqual(started + 2, batches.started);
    batches.rerun = 1;
    try queue.write(Probe.note, &probe, .{'w'});
    try std.testing.expectEqualStrings("rhbcdbcdww", probe.logged());
}

test "a deferral ends, and this thread settles its own commits again" {
    const io = std.testing.io;
    var queue: Queue = .init(io, Batches.hooks);
    queue.opened();
    var probe: Probe = .{};
    const batches = &probe.batches;
    const deferral = queue.deferOnThisThread();
    try queue.run(Probe.note, &probe, .{'r'});
    try std.testing.expectEqual(@as(u32, 0), batches.requests);
    deferral.end();
    try queue.run(Probe.note, &probe, .{'s'});
    try std.testing.expectEqual(@as(u32, 1), batches.requests);
}

test "commits settle once someone outside the deferring thread hears them, and a failed settle loses the batch" {
    const io = std.testing.io;
    var queue: Queue = .init(io, Batches.hooks);
    queue.opened();
    var probe: Probe = .{};
    const batches = &probe.batches;
    const deferral = queue.deferOnThisThread();
    defer deferral.end();
    try queue.write(Probe.note, &probe, .{'a'});
    try queue.run(Probe.note, &probe, .{'r'});
    try std.testing.expectEqual(@as(u32, 0), batches.requests);

    const writer = try std.Thread.spawn(.{}, Probe.other, .{ &probe, &queue, 'o', .write });
    writer.join();
    try std.testing.expectEqual(@as(u32, 1), batches.requests);
    const reader = try std.Thread.spawn(.{}, Probe.other, .{ &probe, &queue, 'o', .run });
    reader.join();
    try std.testing.expectEqual(@as(u32, 2), batches.requests);

    try queue.callHeld(Probe.note, &probe, .{'h'});
    const joined = try std.Thread.spawn(.{}, Probe.other, .{ &probe, &queue, 'j', .write });
    waitQueued(&queue, 1);
    queue.release();
    joined.join();
    try std.testing.expectEqual(@as(u32, 3), batches.requests);

    batches.settlement = .failed;
    try queue.write(Probe.note, &probe, .{'d'});
    try std.testing.expectEqual(@as(u32, 3), batches.requests);
    var write_answer: error{ Refused, StoreFenced }!void = undefined;
    const lost = try std.Thread.spawn(.{}, Probe.attempt, .{ &probe, &queue, .write, &write_answer });
    lost.join();
    try std.testing.expectError(error.StoreFenced, write_answer);
    try std.testing.expectEqualStrings("aroohjde", probe.logged());

    var read_answer: error{ Refused, StoreFenced }!void = undefined;
    const lost_read = try std.Thread.spawn(.{}, Probe.attempt, .{ &probe, &queue, .read, &read_answer });
    lost_read.join();
    try std.testing.expectError(error.StoreFenced, read_answer);
    try std.testing.expectEqualStrings("aroohjdeq", probe.logged());
}

test "a committed write keeps its answer when a post-commit read fenced the Store" {
    var queue: Queue = .init(std.testing.io, Batches.hooks);
    queue.opened();
    var probe: Probe = .{ .batches = .{ .settlement = .committed_but_fenced } };
    try queue.write(Probe.note, &probe, .{'w'});
    try std.testing.expectError(error.StoreFenced, queue.run(Probe.note, &probe, .{'r'}));
    try std.testing.expectEqualStrings("wr", probe.logged());
}

test "a drain finishes each context before the next and retries only the lost pair" {
    const Trace = struct {
        const Self = @This();
        log: *std.ArrayList(u8),
        id: u8,
        lost: bool = false,
        holder: std.Thread.Id,

        fn record(raw: *anyopaque, event: u8) *Self {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.log.appendSliceAssumeCapacity(&.{ self.id, event });
            return self;
        }

        fn start(raw: *anyopaque) void {
            _ = record(raw, '[');
        }

        fn arm(raw: *anyopaque, on: bool) void {
            _ = record(raw, if (on) '+' else '-');
        }

        fn closed(raw: *anyopaque) bool {
            _ = record(raw, '?');
            return false;
        }

        fn finish(raw: *anyopaque, may_hold: bool) bool {
            const self = record(raw, if (may_hold) ']' else '!');
            return !self.lost;
        }

        fn finishSet(contexts: []const *anyopaque, ok: []bool) void {
            for (contexts, ok) |context, *done| done.* = finish(context, true);
        }

        fn recover(raw: *anyopaque) bool {
            const self = record(raw, 'r');
            const lost = self.lost;
            self.lost = false;
            return lost;
        }

        fn request(raw: *anyopaque, follow: ?*anyopaque) Queue.Proof {
            const self = record(raw, if (follow == null) 's' else 'f');
            if (follow) |expected| std.debug.assert(expected == @as(*anyopaque, self));
            return .{ .pending = 1 };
        }

        fn wait(raw: *anyopaque, serial: u64) Queue.Settlement {
            _ = raw;
            std.debug.assert(serial == 1);
            return .durable;
        }

        fn body(self: *Self, mark: u8) error{StoreFenced}!u8 {
            std.debug.assert(self.holder == std.Thread.getCurrentId());
            _ = record(self, mark);
            return self.id;
        }

        fn submit(self: *Self, queue: *Queue, mark: u8, answer: *error{StoreFenced}!u8) void {
            answer.* = queue.write(body, self, .{mark});
        }
    };
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(std.testing.allocator);
    try log.ensureTotalCapacity(std.testing.allocator, 128);
    var a: Trace = .{ .log = &log, .id = 'A', .lost = true, .holder = std.Thread.getCurrentId() };
    var b: Trace = .{ .log = &log, .id = 'B', .holder = std.Thread.getCurrentId() };
    var queue: Queue = .init(std.testing.io, .{ .start = Trace.start, .arm = Trace.arm, .closed = Trace.closed, .finish = Trace.finish, .finish_set = Trace.finishSet, .recover = Trace.recover, .request = Trace.request, .wait = Trace.wait });
    var threads: [4]std.Thread = undefined;
    var answers: [4]error{StoreFenced}!u8 = undefined;
    for ([_]*Trace{ &a, &a, &b, &a }, "1234", &threads, &answers, 1..) |context, mark, *thread, *answer, count| {
        thread.* = try std.Thread.spawn(.{}, Trace.submit, .{ context, &queue, mark, answer });
        waitQueued(&queue, count);
    }
    queue.opened();
    for (threads) |thread| thread.join();
    for (answers, "AABA") |answer, expected| try std.testing.expectEqual(expected, try answer);
    try std.testing.expectEqual('B', try queue.runFollowed(Trace.body, &b, .{'5'}, &b));
    try std.testing.expectEqualStrings("A[A+A1A?A2A?A]A-ArA[A1A2A!As" ++
        "B[B+B3B?B]B-BrBs" ++ "A[A+A4A?A]A-ArAs" ++ "BfB5", log.items);
}

test "a batch completion reaches the drain owner and queued writer after the final run" {
    const Case = struct {
        outcome: Queue.Completion = .rejected,
        result: error{ Refused, StoreFenced }!void = undefined,

        fn submit(c: *@This(), queue: *Queue, probe: *Probe, mark: u8) void {
            c.result = queue.writeWithCompletion(Probe.note, probe, .{mark}, &c.outcome);
        }
    };
    for ([_]bool{ false, true }) |waiter| for ([_]bool{ false, true }) |reject| for ([_]u8{ 'x', 'a' }) |mark| {
        var queue: Queue = .init(std.testing.io, Batches.hooks);
        queue.opened();
        var probe: Probe = .{ .batches = .{ .rerun = 1, .fail = reject, .settlement = .failed } };
        var c: Case = .{};
        if (waiter) {
            queue.borrow();
            const writer = try std.Thread.spawn(.{}, Case.submit, .{ &c, &queue, &probe, mark });
            waitQueued(&queue, 1);
            queue.giveBack();
            writer.join();
        } else c.submit(&queue, &probe, mark);
        try std.testing.expectEqual(2, probe.batches.finished);
        try std.testing.expectEqual(@intFromBool(!reject), probe.batches.requests);
        try std.testing.expectEqual(reject, c.outcome == .rejected);
        if (!reject) try std.testing.expect(c.outcome.accepted == .failed);
        try std.testing.expectError(if (mark == 'x') error.Refused else error.StoreFenced, c.result);
    };
}

const Submit = struct {
    queue: *Queue,
    probe: *Probe,
    deferring: bool = false,
    outcome: Queue.Completion = .rejected,
    result: error{ Refused, StoreFenced }!void = undefined,

    fn run(self: *Submit) void {
        const deferral = if (self.deferring) self.queue.deferOnThisThread() else null;
        defer if (deferral) |ended| ended.end();
        self.result = self.queue.writeWithCompletion(Probe.note, self.probe, .{'a'}, &self.outcome);
    }
};

const SetTrace = struct {
    log: [32]u8 = undefined,
    len: usize = 0,

    fn note(item: *Queue.SetItem, kind: u8) void {
        const self: *SetTrace = @ptrCast(@alignCast(item.run));
        const id: *const u8 = @ptrCast(@alignCast(item.input.?));
        self.log[self.len] = kind;
        self.log[self.len + 1] = id.*;
        self.len += 2;
    }

    fn begin(item: *Queue.SetItem) bool {
        note(item, 'B');
        return true;
    }

    fn end(item: *Queue.SetItem) void {
        note(item, 'E');
    }

    fn rerun(item: *Queue.SetItem) void {
        note(item, 'R');
    }

    fn after(item: *Queue.SetItem) void {
        note(item, 'A');
    }

    fn logged(self: *const SetTrace) []const u8 {
        return self.log[0..self.len];
    }
};

fn driveNothing(_: []Queue.SetItem) void {}

const Idle = struct {
    fn advance(_: *anyopaque) bool {
        return true;
    }

    fn answered(_: *anyopaque) bool {
        return true;
    }

    fn awaitAnswer(_: *anyopaque) void {}
};

test "writeSet runs each began item's after right after its end, and again after a rerun" {
    const io = std.testing.io;
    var queue: Queue = .init(io, Batches.hooks);
    queue.opened();
    var trace: SetTrace = .{};
    var probes: [2]Probe = .{ .{}, .{} };
    probes[0].batches.rerun = 1;
    const ids = [_]u8{ 'a', 'b' };
    var items: [2]Queue.SetItem = undefined;
    for (&items, &probes, &ids) |*item, *probe, *id| item.* = .{
        .context = probe,
        .run = &trace,
        .input = id,
        .begin = SetTrace.begin,
        .end = SetTrace.end,
        .rerun = SetTrace.rerun,
        .after = SetTrace.after,
        .advance = Idle.advance,
        .answered = Idle.answered,
        .awaitAnswer = Idle.awaitAnswer,
    };
    queue.writeSet(&items, driveNothing);
    try std.testing.expectEqualStrings("BaBbEaAaEbAbRaAa", trace.logged());
}

test "writeSet requests each item's sync under the queue and waits for each after release" {
    var queue: Queue = .init(std.testing.io, Batches.hooks);
    queue.opened();
    var trace: SetTrace = .{};
    var probes: [2]Probe = .{ .{}, .{} };
    probes[1].batches.settlement = .failed;
    for (&probes) |*probe| probe.batches.queue = &queue;
    const ids = [_]u8{ 'a', 'b' };
    var items: [2]Queue.SetItem = undefined;
    for (&items, &probes, &ids) |*item, *probe, *id| item.* = .{
        .context = probe,
        .run = &trace,
        .input = id,
        .begin = SetTrace.begin,
        .end = SetTrace.end,
        .rerun = SetTrace.rerun,
        .after = SetTrace.after,
        .advance = Idle.advance,
        .answered = Idle.answered,
        .awaitAnswer = Idle.awaitAnswer,
    };
    queue.writeSet(&items, driveNothing);
    try std.testing.expect(std.meta.eql(Queue.Completion{ .accepted = .durable }, items[0].completion));
    try std.testing.expect(std.meta.eql(Queue.Completion{ .accepted = .failed }, items[1].completion));
    for (probes) |probe| {
        try std.testing.expectEqual(@as(u32, 1), probe.batches.requests);
        try std.testing.expectEqual(@as(u32, 1), probe.batches.requested_owned);
        try std.testing.expectEqual(@as(u32, 1), probe.batches.waits);
        try std.testing.expectEqual(@as(u32, 1), probe.batches.waited_unowned);
    }
}

test "a write requests its sync while it owns the queue and waits for it after release" {
    const Row = struct {
        deferring: bool = false,
        queued: bool = false,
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
        .{ .queued = true, .outcome = .{ .accepted = .durable } },
        .{ .queued = true, .deferring = true, .requests = 0, .waits = 0, .outcome = .{ .accepted = null } },
        .{ .queued = true, .settlement = .failed, .outcome = .{ .accepted = .failed }, .fenced = true },
    };
    for (rows) |row| {
        var queue: Queue = .init(std.testing.io, Batches.hooks);
        queue.opened();
        var probe: Probe = .{ .batches = .{
            .queue = &queue,
            .rerun = row.rerun,
            .fail = row.reject,
            .settled_at_request = row.settled_at_request,
            .settlement = row.settlement,
        } };
        var submit: Submit = .{ .queue = &queue, .probe = &probe, .deferring = row.deferring };
        if (row.queued) {
            queue.borrow();
            const writer = try std.Thread.spawn(.{}, Submit.run, .{&submit});
            waitQueued(&queue, 1);
            queue.giveBack();
            writer.join();
        } else submit.run();
        try std.testing.expectEqual(row.requests, probe.batches.requests);
        try std.testing.expectEqual(row.requests, probe.batches.requested_owned);
        try std.testing.expectEqual(row.waits, probe.batches.waits);
        try std.testing.expectEqual(row.waits, probe.batches.waited_unowned);
        try std.testing.expect(std.meta.eql(row.outcome, submit.outcome));
        if (row.fenced) try std.testing.expectError(error.StoreFenced, submit.result) else try submit.result;
    }
}

test "a deferring follower batched with an observed one gets no proof, and only the observed one waits" {
    var queue: Queue = .init(std.testing.io, Batches.hooks);
    queue.opened();
    var probe: Probe = .{ .batches = .{ .queue = &queue } };
    var observed: Submit = .{ .queue = &queue, .probe = &probe };
    var deferred: Submit = .{ .queue = &queue, .probe = &probe, .deferring = true };
    queue.borrow();
    const first = try std.Thread.spawn(.{}, Submit.run, .{&observed});
    waitQueued(&queue, 1);
    const second = try std.Thread.spawn(.{}, Submit.run, .{&deferred});
    waitQueued(&queue, 2);
    queue.giveBack();
    first.join();
    second.join();
    try std.testing.expectEqual(@as(u32, 1), probe.batches.requests);
    try std.testing.expectEqual(@as(u32, 1), probe.batches.requested_owned);
    try std.testing.expectEqual(@as(u32, 1), probe.batches.waits);
    try std.testing.expectEqual(@as(u32, 1), probe.batches.waited_unowned);
    try std.testing.expect(std.meta.eql(Queue.Completion{ .accepted = .durable }, observed.outcome));
    try std.testing.expect(std.meta.eql(Queue.Completion{ .accepted = null }, deferred.outcome));
    try observed.result;
    try deferred.result;
    try std.testing.expectEqualStrings("aa", probe.logged());
}

test "a writer waiting for its sync does not hold the queue, so a deferring write on another thread completes" {
    const io = std.testing.io;
    var queue: Queue = .init(io, Batches.hooks);
    queue.opened();
    var entered: std.Io.Event = .unset;
    var open: std.Io.Event = .unset;
    var probe: Probe = .{ .batches = .{ .queue = &queue, .blocked = .{ .entered = &entered, .open = &open } } };
    var writer_answer: error{ Refused, StoreFenced }!void = undefined;
    const writer = try std.Thread.spawn(.{}, Probe.attempt, .{ &probe, &queue, .write, &writer_answer });
    entered.waitUncancelable(io);
    const deferral = queue.deferOnThisThread();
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
        queue.opened();
        var probe: Probe = .{ .batches = .{
            .queue = &queue,
            .settled_at_request = row.settled_at_request,
            .settlement = row.settlement,
        } };
        var deferral: ?Queue.Deferral = null;
        if (row.deferring) deferral = queue.deferOnThisThread();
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
    queue.opened();
    var entered: std.Io.Event = .unset;
    var open: std.Io.Event = .unset;
    var probe: Probe = .{ .batches = .{ .queue = &queue, .blocked = .{ .entered = &entered, .open = &open } } };
    var reader_answer: error{ Refused, StoreFenced }!u8 = undefined;
    const reader = try std.Thread.spawn(.{}, Probe.attemptRead, .{ &probe, &queue, &reader_answer });
    entered.waitUncancelable(io);
    const deferral = queue.deferOnThisThread();
    try queue.write(Probe.note, &probe, .{'d'});
    deferral.end();
    open.set(io);
    reader.join();
    try std.testing.expectEqual('r', try reader_answer);
    try std.testing.expectEqualStrings("rd", probe.logged());
}

const ReadSetIdle = struct {
    fn advance(_: *anyopaque) bool {
        return true;
    }

    fn answered(_: *anyopaque) bool {
        return true;
    }

    fn awaitAnswer(_: *anyopaque) void {}
};

test "runSet begins, drives and ends each item and never starts, arms or finishes a batch" {
    const io = std.testing.io;
    var queue: Queue = .init(io, Batches.hooks);
    queue.opened();
    var trace: SetTrace = .{};
    var probes: [2]Probe = .{ .{}, .{} };
    const ids = [_]u8{ 'a', 'b' };
    var items: [2]Queue.SetItem = undefined;
    for (&items, &probes, &ids) |*item, *probe, *id| item.* = .{
        .context = probe,
        .run = &trace,
        .input = id,
        .begin = SetTrace.begin,
        .end = SetTrace.end,
        .rerun = SetTrace.rerun,
        .after = SetTrace.after,
        .advance = ReadSetIdle.advance,
        .answered = ReadSetIdle.answered,
        .awaitAnswer = ReadSetIdle.awaitAnswer,
    };
    queue.runSet(&items, driveNothing);
    try std.testing.expectEqualStrings("BaBbEaEb", trace.logged());
    for (&probes) |*probe| {
        try std.testing.expectEqual(@as(u32, 1), probe.batches.requests);
        try std.testing.expectEqual(@as(u32, 0), probe.batches.started);
        try std.testing.expectEqual(@as(u32, 0), probe.batches.armed);
        try std.testing.expectEqual(@as(u32, 0), probe.batches.finished);
        try std.testing.expectEqual(@as(u32, 0), probe.batches.rerun);
    }
}

test "runSet on a thread that does not defer settles each lane first and rejects an item whose lane is not durable" {
    const io = std.testing.io;
    var queue: Queue = .init(io, Batches.hooks);
    queue.opened();
    var trace: SetTrace = .{};
    var probes: [2]Probe = .{ .{}, .{} };
    probes[1].batches.settlement = .failed;
    const ids = [_]u8{ 'a', 'b' };
    var items: [2]Queue.SetItem = undefined;
    for (&items, &probes, &ids) |*item, *probe, *id| item.* = .{
        .context = probe,
        .run = &trace,
        .input = id,
        .begin = SetTrace.begin,
        .end = SetTrace.end,
        .rerun = SetTrace.rerun,
        .after = SetTrace.after,
        .advance = ReadSetIdle.advance,
        .answered = ReadSetIdle.answered,
        .awaitAnswer = ReadSetIdle.awaitAnswer,
    };
    queue.runSet(&items, driveNothing);
    try std.testing.expectEqualStrings("BaEaEb", trace.logged());
    try std.testing.expectEqual(@as(u32, 1), probes[0].batches.requests);
    try std.testing.expectEqual(@as(u32, 1), probes[1].batches.requests);
    try std.testing.expect(!items[0].completion.lost());
    try std.testing.expect(items[1].completion.lost());
    try std.testing.expect(!items[1].began);
}
