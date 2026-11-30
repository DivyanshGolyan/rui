const std = @import("std");
const deadline = @import("deadline.zig");

const Self = @This();

pub const termination_grace_ms: u64 = 100;
pub const cleanup_observation_ms: u64 = 5_000;

pub const Timestamp = deadline.Timestamp;

pub const Term = union(enum) {
    exited: u8,
    signal: u8,
    unknown: u32,
};

pub const StopReason = enum { none, stopped, timed_out, infrastructure_shutdown, capture_failed };
pub const CaptureFailure = enum { none, read, write, exhausted, seal };
pub const PipeClose = enum { eof, incomplete, failed };

pub const Resolution = enum { succeeded, failed, cancelled, timed_out, infrastructure_shutdown, storage_failed };

pub const Signal = enum { terminate_group, kill_group, kill_group_and_leader };

pub const SignalResult = enum { delivered, failed, group_permission_denied };

pub const Process = union(enum) {
    running: struct {
        deadline: Timestamp,
        observed: ?Term = null,
    },
    grace: struct {
        kill_at: Timestamp,
        cleanup_deadline: Timestamp,
        observed: ?Term,
    },
    reaping: struct {
        cleanup_deadline: Timestamp,
        observed: ?Term,
    },
    checking_group: struct {
        term: Term,
        cleanup_deadline: Timestamp,
    },
    gone: Term,
};

pub const Pipe = union(enum) {
    reading,
    tail: u64,
    closed: PipeClose,
};

pub const Stream = enum(u1) { stdout, stderr };
pub const Pipes = std.enums.EnumArray(Stream, Pipe);

pub const PipeRead = union(enum) {
    empty,
    bytes: u64,
    end,
    failed: CaptureFailure,
};

pub const Expiry = struct {
    deadline: Timestamp,
    signal: Signal,
};

pub const Cutoff = struct {
    snapshot: std.enums.EnumSet(Stream),
    unconfirmed: bool,
};

process: Process,
pipes: Pipes = .initFill(.reading),
stop_reason: StopReason = .none,
capture_failure: CaptureFailure = .none,
signal_failure: bool = false,
group_permission_denied: bool = false,

pub fn start(started: Timestamp, timeout_ms: u64) Self {
    return .{ .process = .{ .running = .{ .deadline = deadline.after(started, timeout_ms) } } };
}

pub fn requestTermination(self: *Self, reason: StopReason, now: Timestamp) ?Signal {
    std.debug.assert(reason != .none);
    if (self.stop_reason == .none) self.stop_reason = reason;
    return self.beginGrace(now);
}

pub fn expireDeadline(self: *Self, now: Timestamp) ?Expiry {
    if (self.process != .running or !deadline.reached(now, self.process.running.deadline)) return null;
    const expired = self.process.running.deadline;
    if (self.stop_reason == .none) self.stop_reason = .timed_out;
    return .{ .deadline = expired, .signal = self.beginGrace(now).? };
}

pub fn awaitsLeader(self: *const Self) bool {
    return switch (self.process) {
        .running => |value| value.observed == null,
        .grace => |value| value.observed == null,
        .reaping, .checking_group, .gone => false,
    };
}

pub fn observeLeader(self: *Self, term: Term, now: Timestamp) ?Signal {
    std.debug.assert(self.awaitsLeader());
    switch (self.process) {
        .running => |*value| value.observed = term,
        .grace => |*value| value.observed = term,
        else => unreachable,
    }
    return self.beginGrace(now);
}

fn beginGrace(self: *Self, now: Timestamp) ?Signal {
    if (self.process != .running) return null;
    const observed = self.process.running.observed;
    self.process = .{ .grace = .{
        .kill_at = deadline.after(now, termination_grace_ms),
        .cleanup_deadline = deadline.after(now, cleanup_observation_ms),
        .observed = observed,
    } };
    return .terminate_group;
}

pub fn expireGrace(self: *Self, now: Timestamp) ?Signal {
    if (self.process != .grace or !deadline.reached(now, self.process.grace.kill_at)) return null;
    return self.endGrace();
}

pub fn awaitsGroup(self: *const Self) bool {
    return self.process == .grace and self.process.grace.observed != null;
}

pub fn groupHoldsOnlyLeader(self: *Self) Signal {
    std.debug.assert(self.awaitsGroup());
    return self.endGrace();
}

fn endGrace(self: *Self) Signal {
    const grace = self.process.grace;
    self.process = .{ .reaping = .{
        .cleanup_deadline = grace.cleanup_deadline,
        .observed = grace.observed,
    } };
    return if (grace.observed == null) .kill_group_and_leader else .kill_group;
}

pub fn signalFailed(self: *const Self) bool {
    return self.signal_failure or self.group_permission_denied;
}

pub fn recordSignal(self: *Self, result: SignalResult) void {
    switch (result) {
        .delivered => {},
        .failed => self.signal_failure = true,
        .group_permission_denied => self.group_permission_denied = true,
    }
}

pub fn reapPending(self: *const Self, now: Timestamp) error{BashCleanupUnconfirmed}!void {
    std.debug.assert(self.process == .reaping);
    if (deadline.reached(now, self.process.reaping.cleanup_deadline)) return error.BashCleanupUnconfirmed;
}

pub fn reaped(self: *Self, term: Term) error{BashStatusChanged}!void {
    std.debug.assert(self.process == .reaping);
    const reaping = self.process.reaping;
    self.process = .{ .checking_group = .{
        .term = reaping.observed orelse term,
        .cleanup_deadline = reaping.cleanup_deadline,
    } };
    if (reaping.observed) |observed| {
        if (!std.meta.eql(observed, term)) return error.BashStatusChanged;
    }
}

pub fn groupAbsent(self: *Self) void {
    std.debug.assert(self.process == .checking_group);
    const term = self.process.checking_group.term;
    self.process = .{ .gone = term };
}

pub fn cutoff(self: *const Self, now: Timestamp) ?Cutoff {
    const expired = switch (self.process) {
        .grace => |value| deadline.reached(now, value.cleanup_deadline),
        .reaping => |value| deadline.reached(now, value.cleanup_deadline),
        .checking_group => |value| deadline.reached(now, value.cleanup_deadline),
        .running, .gone => false,
    };
    if (self.process != .gone and !expired) return null;
    var snapshot: std.enums.EnumSet(Stream) = .empty;
    for (std.enums.values(Stream)) |stream| {
        if (self.pipes.get(stream) == .reading) snapshot.insert(stream);
    }
    return .{ .snapshot = snapshot, .unconfirmed = expired };
}

pub fn beginTail(self: *Self, stream: Stream, queued: ?u64) void {
    const pipe = self.pipes.getPtr(stream);
    std.debug.assert(pipe.* == .reading);
    if (queued) |bytes| {
        pipe.* = .{ .tail = bytes };
    } else {
        pipe.* = .{ .closed = .failed };
        self.capture_failure = .read;
    }
}

pub fn observePipe(self: *Self, stream: Stream, read: PipeRead, now: Timestamp) ?Signal {
    const pipe = self.pipes.getPtr(stream);
    switch (pipe.*) {
        .closed => unreachable,
        .reading => switch (read) {
            .empty, .bytes => {},
            .end => pipe.* = .{ .closed = .eof },
            .failed => |failure| {
                self.failPipe(pipe, failure);
                return self.requestTermination(.capture_failed, now);
            },
        },
        .tail => |owed| switch (read) {
            .empty => if (owed == 0) {
                pipe.* = .{ .closed = .incomplete };
            },
            .bytes => |bytes| if (owed == 0) {
                pipe.* = .{ .closed = .incomplete };
            } else {
                std.debug.assert(bytes != 0 and bytes <= owed);
                pipe.* = .{ .tail = owed - bytes };
            },
            .end => if (owed == 0) {
                pipe.* = .{ .closed = .eof };
            } else self.failPipe(pipe, .read),
            .failed => |failure| self.failPipe(pipe, failure),
        },
    }
    return null;
}

fn failPipe(self: *Self, pipe: *Pipe, failure: CaptureFailure) void {
    std.debug.assert(failure != .none);
    pipe.* = .{ .closed = .failed };
    self.capture_failure = failure;
}

pub fn recordSealFailure(self: *Self) void {
    self.capture_failure = .seal;
}

pub fn pipesClosed(self: *const Self) bool {
    return self.pipes.get(.stdout) == .closed and self.pipes.get(.stderr) == .closed;
}

pub fn retired(self: *const Self) bool {
    return self.process == .gone and self.pipesClosed();
}

pub fn captureIncomplete(self: *const Self) bool {
    for (self.pipes.values) |pipe| switch (pipe) {
        .closed => |reason| if (reason != .eof) return true,
        else => return true,
    };
    return false;
}

pub fn resolution(self: *const Self) Resolution {
    std.debug.assert(self.retired());
    return switch (self.stop_reason) {
        .stopped => .cancelled,
        .timed_out => .timed_out,
        .infrastructure_shutdown => .infrastructure_shutdown,
        .capture_failed => .storage_failed,
        .none => if (self.capture_failure != .none)
            .storage_failed
        else switch (self.process.gone) {
            .exited => |code| if (code == 0) .succeeded else .failed,
            else => .failed,
        },
    };
}

fn at(milliseconds: u64) Timestamp {
    return deadline.after(std.Io.Timestamp.fromNanoseconds(0).withClock(.awake), milliseconds);
}

fn retire(self: *Self, term: Term, now: Timestamp) !void {
    if (self.awaitsLeader()) _ = self.observeLeader(term, now);
    _ = self.expireGrace(deadline.after(now, termination_grace_ms));
    try self.reaped(term);
    self.groupAbsent();
    for (std.enums.values(Stream)) |stream| {
        switch (self.pipes.get(stream)) {
            .closed => {},
            .reading => _ = self.observePipe(stream, .end, now),
            .tail => |owed| {
                if (owed != 0) _ = self.observePipe(stream, .{ .bytes = owed }, now);
                _ = self.observePipe(stream, .end, now);
            },
        }
    }
}

test "natural exit terminates the original group before reaping" {
    var lifecycle = Self.start(at(0), 1_000);
    try std.testing.expect(lifecycle.awaitsLeader());
    lifecycle.pipes = .initFill(.{ .closed = .eof });
    try std.testing.expect(!lifecycle.retired());
    lifecycle.pipes = .initFill(.reading);
    try std.testing.expectEqual(Signal.terminate_group, lifecycle.observeLeader(.{ .exited = 0 }, at(10)).?);
    try std.testing.expect(!lifecycle.awaitsLeader());
    try std.testing.expectEqual(StopReason.none, lifecycle.stop_reason);
    try std.testing.expect(lifecycle.expireGrace(at(109)) == null);
    try std.testing.expectEqual(Signal.kill_group, lifecycle.expireGrace(at(110)).?);
    try lifecycle.reaped(.{ .exited = 0 });
    try std.testing.expect(!lifecycle.retired());
    lifecycle.groupAbsent();
    try std.testing.expect(!lifecycle.retired());
    try std.testing.expect(lifecycle.observePipe(.stdout, .{ .bytes = 7 }, at(111)) == null);
    try std.testing.expect(lifecycle.observePipe(.stdout, .empty, at(111)) == null);
    try std.testing.expectEqual(Pipe.reading, lifecycle.pipes.get(.stdout));
    _ = lifecycle.observePipe(.stdout, .end, at(111));
    _ = lifecycle.observePipe(.stderr, .end, at(111));
    try std.testing.expect(lifecycle.retired());
    try std.testing.expect(!lifecycle.captureIncomplete());
    try std.testing.expectEqual(Resolution.succeeded, lifecycle.resolution());
}

test "deadline expiry fixes grace from the service-time observation" {
    var lifecycle = Self.start(at(0), 100);
    try std.testing.expect(lifecycle.expireDeadline(at(99)) == null);
    try std.testing.expect(lifecycle.process == .running);
    const expiry = lifecycle.expireDeadline(at(130)).?;
    try std.testing.expectEqual(at(100).raw.nanoseconds, expiry.deadline.raw.nanoseconds);
    try std.testing.expectEqual(Signal.terminate_group, expiry.signal);
    try std.testing.expectEqual(StopReason.timed_out, lifecycle.stop_reason);
    try std.testing.expectEqual(at(230).raw.nanoseconds, lifecycle.process.grace.kill_at.raw.nanoseconds);
    try std.testing.expectEqual(at(5_130).raw.nanoseconds, lifecycle.process.grace.cleanup_deadline.raw.nanoseconds);
    try std.testing.expect(lifecycle.expireDeadline(at(131)) == null);
    try std.testing.expectEqual(Signal.kill_group_and_leader, lifecycle.expireGrace(at(230)).?);
}

test "the first termination fixes reason and deadlines" {
    var lifecycle = Self.start(at(0), 100);
    try std.testing.expectEqual(Signal.terminate_group, lifecycle.requestTermination(.infrastructure_shutdown, at(1)).?);
    const grace = lifecycle.process.grace;
    for ([_]StopReason{ .stopped, .timed_out, .capture_failed, .infrastructure_shutdown }) |reason| {
        try std.testing.expect(lifecycle.requestTermination(reason, at(50)) == null);
    }
    try std.testing.expect(lifecycle.expireDeadline(at(200)) == null);
    try std.testing.expectEqual(StopReason.infrastructure_shutdown, lifecycle.stop_reason);
    try std.testing.expectEqual(grace.kill_at.raw.nanoseconds, lifecycle.process.grace.kill_at.raw.nanoseconds);
    try std.testing.expectEqual(grace.cleanup_deadline.raw.nanoseconds, lifecycle.process.grace.cleanup_deadline.raw.nanoseconds);
    try std.testing.expect(lifecycle.observeLeader(.{ .signal = 15 }, at(60)) == null);
    try std.testing.expectEqual(Signal.kill_group, lifecycle.expireGrace(at(101)).?);
}

test "a later reap disagreeing with the observation keeps the observed status" {
    var lifecycle = Self.start(at(0), 100);
    _ = lifecycle.observeLeader(.{ .exited = 3 }, at(1));
    _ = lifecycle.expireGrace(at(101)).?;
    try std.testing.expectError(error.BashStatusChanged, lifecycle.reaped(.{ .exited = 4 }));
    try std.testing.expectEqual(Term{ .exited = 3 }, lifecycle.process.checking_group.term);

    var unobserved = Self.start(at(0), 100);
    _ = unobserved.requestTermination(.stopped, at(1));
    _ = unobserved.expireGrace(at(101)).?;
    try unobserved.reaped(.{ .signal = 9 });
    try std.testing.expectEqual(Term{ .signal = 9 }, unobserved.process.checking_group.term);
}

test "a lone observed leader ends the grace at once, and only then" {
    const Entry = enum { exit_while_running, stop_then_exit, stop_unobserved, running };
    for (std.enums.values(Entry)) |entry| {
        var lifecycle = Self.start(at(0), 1_000);
        switch (entry) {
            .exit_while_running => _ = lifecycle.observeLeader(.{ .exited = 0 }, at(10)),
            .stop_then_exit => {
                _ = lifecycle.requestTermination(.stopped, at(10));
                try std.testing.expect(lifecycle.observeLeader(.{ .signal = 15 }, at(20)) == null);
            },
            .stop_unobserved => _ = lifecycle.requestTermination(.stopped, at(10)),
            .running => {},
        }
        const lone = entry == .exit_while_running or entry == .stop_then_exit;
        try std.testing.expectEqual(lone, lifecycle.awaitsGroup());
        if (!lone) continue;
        try std.testing.expectEqual(Signal.kill_group, lifecycle.groupHoldsOnlyLeader());
        try std.testing.expect(lifecycle.process == .reaping);
        try std.testing.expect(!lifecycle.awaitsGroup());
        try std.testing.expect(lifecycle.expireGrace(at(1_000)) == null);
        try std.testing.expectEqual(at(5_010).raw.nanoseconds, lifecycle.process.reaping.cleanup_deadline.raw.nanoseconds);
    }
}

test "reaping is unconfirmed only from the cleanup watchdog" {
    var lifecycle = Self.start(at(0), 100);
    _ = lifecycle.requestTermination(.stopped, at(0));
    _ = lifecycle.expireGrace(at(100)).?;
    try lifecycle.reapPending(at(4_999));
    try std.testing.expectError(error.BashCleanupUnconfirmed, lifecycle.reapPending(at(5_000)));
}

test "capture cutoff waits for group absence or the cleanup watchdog" {
    const Phase = enum { running, grace, reaping, checking_group, gone };
    for (std.enums.values(Phase)) |phase| for ([_]u64{ 4_999, 5_000, 5_001 }) |now_ms| {
        var lifecycle = Self.start(at(0), 10_000);
        _ = lifecycle.observePipe(.stderr, .end, at(0));
        if (phase != .running) _ = lifecycle.requestTermination(.stopped, at(0));
        if (@backingInt(phase) >= @backingInt(Phase.reaping)) _ = lifecycle.expireGrace(at(100)).?;
        if (@backingInt(phase) >= @backingInt(Phase.checking_group)) try lifecycle.reaped(.{ .exited = 0 });
        if (phase == .gone) lifecycle.groupAbsent();

        const watchdog = now_ms >= 5_000 and phase != .running and phase != .gone;
        const result = lifecycle.cutoff(at(now_ms));
        if (phase == .gone or watchdog) {
            try std.testing.expectEqual(watchdog, result.?.unconfirmed);
            try std.testing.expect(result.?.snapshot.eql(.initOne(.stdout)));
            lifecycle.beginTail(.stdout, 2);
            try std.testing.expectEqual(@as(usize, 0), lifecycle.cutoff(at(now_ms)).?.snapshot.count());
        } else {
            try std.testing.expect(result == null);
        }
    };
}

test "a finite tail closes complete only on EOF after its owed bytes" {
    const Expected = union(enum) { owed: u64, closed: PipeClose };
    const cases = [_]struct { owed: u64, read: PipeRead, expected: Expected, failure: CaptureFailure = .none }{
        .{ .owed = 3, .read = .empty, .expected = .{ .owed = 3 } },
        .{ .owed = 3, .read = .{ .bytes = 2 }, .expected = .{ .owed = 1 } },
        .{ .owed = 3, .read = .{ .bytes = 3 }, .expected = .{ .owed = 0 } },
        .{ .owed = 3, .read = .end, .expected = .{ .closed = .failed }, .failure = .read },
        .{ .owed = 3, .read = .{ .failed = .exhausted }, .expected = .{ .closed = .failed }, .failure = .exhausted },
        .{ .owed = 0, .read = .empty, .expected = .{ .closed = .incomplete } },
        .{ .owed = 0, .read = .{ .bytes = 1 }, .expected = .{ .closed = .incomplete } },
        .{ .owed = 0, .read = .end, .expected = .{ .closed = .eof } },
        .{ .owed = 0, .read = .{ .failed = .read }, .expected = .{ .closed = .failed }, .failure = .read },
    };
    for (cases) |case| {
        var lifecycle = Self.start(at(0), 100);
        _ = lifecycle.observeLeader(.{ .exited = 0 }, at(0));
        _ = lifecycle.expireGrace(at(100)).?;
        try lifecycle.reaped(.{ .exited = 0 });
        lifecycle.groupAbsent();
        lifecycle.beginTail(.stdout, case.owed);
        try std.testing.expect(lifecycle.observePipe(.stdout, case.read, at(101)) == null);
        try std.testing.expectEqual(@as(Pipe, switch (case.expected) {
            .owed => |owed| .{ .tail = owed },
            .closed => |reason| .{ .closed = reason },
        }), lifecycle.pipes.get(.stdout));
        try std.testing.expectEqual(case.failure, lifecycle.capture_failure);
        try std.testing.expectEqual(StopReason.none, lifecycle.stop_reason);
    }

    var lifecycle = Self.start(at(0), 100);
    _ = lifecycle.observeLeader(.{ .exited = 0 }, at(0));
    _ = lifecycle.expireGrace(at(100)).?;
    try lifecycle.reaped(.{ .exited = 0 });
    lifecycle.groupAbsent();
    lifecycle.beginTail(.stdout, 3);
    lifecycle.beginTail(.stderr, 0);
    _ = lifecycle.observePipe(.stdout, .{ .bytes = 3 }, at(101));
    _ = lifecycle.observePipe(.stdout, .end, at(102));
    try std.testing.expect(lifecycle.captureIncomplete());
    _ = lifecycle.observePipe(.stderr, .empty, at(102));
    try std.testing.expect(lifecycle.retired());
    try std.testing.expect(lifecycle.captureIncomplete());
    try std.testing.expectEqual(Resolution.succeeded, lifecycle.resolution());
}

test "capture failure stops a running Attempt and saves storage failure" {
    for (std.enums.values(CaptureFailure)) |failure| {
        if (failure == .none or failure == .seal) continue;
        var lifecycle = Self.start(at(0), 100);
        try std.testing.expectEqual(Signal.terminate_group, lifecycle.observePipe(.stderr, .{ .failed = failure }, at(5)).?);
        try std.testing.expectEqual(StopReason.capture_failed, lifecycle.stop_reason);
        try std.testing.expectEqual(failure, lifecycle.capture_failure);
        try std.testing.expectEqual(at(105).raw.nanoseconds, lifecycle.process.grace.kill_at.raw.nanoseconds);
        try lifecycle.retire(.{ .exited = 0 }, at(6));
        try std.testing.expectEqual(Resolution.storage_failed, lifecycle.resolution());
    }

    var live = Self.start(at(0), 100);
    _ = live.observeLeader(.{ .exited = 0 }, at(1));
    try std.testing.expect(live.observePipe(.stdout, .{ .failed = .read }, at(2)) == null);
    try std.testing.expect(live.requestTermination(.stopped, at(3)) == null);
    try live.retire(.{ .exited = 0 }, at(4));
    try std.testing.expectEqual(Resolution.storage_failed, live.resolution());
}

test "finite-tail capture failure leaves the stop reason to a later request" {
    const Failure = enum { snapshot, tail_read };
    const Later = enum { none, stop, shutdown };
    for (std.enums.values(Failure)) |failure| for (std.enums.values(Later)) |later| {
        var lifecycle = Self.start(at(0), 100);
        _ = lifecycle.observeLeader(.{ .exited = 0 }, at(1));
        _ = lifecycle.expireGrace(at(101)).?;
        try lifecycle.reaped(.{ .exited = 0 });
        lifecycle.groupAbsent();
        lifecycle.beginTail(.stderr, 32 * 1024);
        switch (failure) {
            .snapshot => lifecycle.beginTail(.stdout, null),
            .tail_read => {
                lifecycle.beginTail(.stdout, 8);
                try std.testing.expect(lifecycle.observePipe(.stdout, .{ .failed = .write }, at(102)) == null);
            },
        }
        try std.testing.expectEqual(Pipe{ .closed = .failed }, lifecycle.pipes.get(.stdout));
        try std.testing.expectEqual(StopReason.none, lifecycle.stop_reason);
        switch (later) {
            .none => {},
            .stop => try std.testing.expect(lifecycle.requestTermination(.stopped, at(103)) == null),
            .shutdown => try std.testing.expect(lifecycle.requestTermination(.infrastructure_shutdown, at(103)) == null),
        }
        _ = lifecycle.observePipe(.stderr, .{ .bytes = 32 * 1024 }, at(104));
        _ = lifecycle.observePipe(.stderr, .end, at(104));
        try std.testing.expectEqual(@as(Resolution, switch (later) {
            .none => .storage_failed,
            .stop => .cancelled,
            .shutdown => .infrastructure_shutdown,
        }), lifecycle.resolution());
    };
}

test "resolution follows the first stop reason, then capture, then exit status" {
    const cases = [_]struct { reason: ?StopReason, failure: CaptureFailure, term: Term, expected: Resolution }{
        .{ .reason = null, .failure = .none, .term = .{ .exited = 0 }, .expected = .succeeded },
        .{ .reason = null, .failure = .none, .term = .{ .exited = 1 }, .expected = .failed },
        .{ .reason = null, .failure = .none, .term = .{ .signal = 9 }, .expected = .failed },
        .{ .reason = null, .failure = .none, .term = .{ .unknown = 0 }, .expected = .failed },
        .{ .reason = null, .failure = .seal, .term = .{ .exited = 0 }, .expected = .storage_failed },
        .{ .reason = .stopped, .failure = .seal, .term = .{ .exited = 0 }, .expected = .cancelled },
        .{ .reason = .timed_out, .failure = .seal, .term = .{ .exited = 0 }, .expected = .timed_out },
        .{ .reason = .infrastructure_shutdown, .failure = .none, .term = .{ .exited = 0 }, .expected = .infrastructure_shutdown },
        .{ .reason = .capture_failed, .failure = .none, .term = .{ .exited = 0 }, .expected = .storage_failed },
    };
    for (cases) |case| {
        var lifecycle = Self.start(at(0), 100);
        if (case.reason) |reason| _ = lifecycle.requestTermination(reason, at(1));
        try lifecycle.retire(case.term, at(2));
        if (case.failure == .seal) lifecycle.recordSealFailure();
        try std.testing.expectEqual(case.expected, lifecycle.resolution());
    }
}

test "signal results are independent facts" {
    var lifecycle = Self.start(at(0), 100);
    lifecycle.recordSignal(.delivered);
    try std.testing.expect(!lifecycle.signal_failure and !lifecycle.group_permission_denied);
    lifecycle.recordSignal(.group_permission_denied);
    try std.testing.expect(!lifecycle.signal_failure and lifecycle.group_permission_denied);
    lifecycle.recordSignal(.failed);
    lifecycle.recordSignal(.delivered);
    try std.testing.expect(lifecycle.signal_failure and lifecycle.group_permission_denied);
}

const Tag = std.meta.Tag(Process);
const Setup = enum { running, grace, observed_grace, reaping, observed_reaping, checking_group, gone };
const PipeSetup = enum { reading, tail, closed };
const Event = enum {
    stop,
    deadline,
    leader_exit,
    grace_reached,
    group_only_leader,
    reap_same,
    reap_other,
    group_absent,
    pipe_end,
    pipe_bytes,
    pipe_failed,
    seal_failure,
    signal_failed,
};

const Expect = struct {
    process: Tag,
    stop: StopReason,
    stdout: Pipe = .reading,
    capture: CaptureFailure = .none,
    signal: ?Signal = null,
    expired: bool = false,
    status_changed: bool = false,
    signal_failed: bool = false,
    retired: bool = false,
};

const Row = struct { from: Setup, pipe: PipeSetup = .reading, event: Event, expect: Expect };

// Every row is one (state, event) pair the public API accepts. `grace` is a lifecycle
// stopped before its leader was observed; `observed_grace` saw the leader exit and waits
// for the group; `reaping` and `observed_reaping` follow the same split. stderr is closed
// in every row, so `retired` follows stdout alone. Pairs whose call asserts a precondition
// (observeLeader off a leader-unobserved state, reaped off reaping, and so on) are not rows.
const owner_rows = [_]Row{
    .{ .from = .running, .event = .stop, .expect = .{ .process = .grace, .stop = .stopped, .signal = .terminate_group } },
    .{ .from = .grace, .event = .stop, .expect = .{ .process = .grace, .stop = .stopped } },
    .{ .from = .observed_grace, .event = .stop, .expect = .{ .process = .grace, .stop = .stopped } },
    .{ .from = .reaping, .event = .stop, .expect = .{ .process = .reaping, .stop = .stopped } },
    .{ .from = .observed_reaping, .event = .stop, .expect = .{ .process = .reaping, .stop = .stopped } },
    .{ .from = .checking_group, .event = .stop, .expect = .{ .process = .checking_group, .stop = .stopped } },
    .{ .from = .gone, .event = .stop, .expect = .{ .process = .gone, .stop = .stopped } },

    .{ .from = .running, .event = .deadline, .expect = .{ .process = .grace, .stop = .timed_out, .signal = .terminate_group, .expired = true } },
    .{ .from = .grace, .event = .deadline, .expect = .{ .process = .grace, .stop = .stopped } },
    .{ .from = .observed_grace, .event = .deadline, .expect = .{ .process = .grace, .stop = .none } },
    .{ .from = .reaping, .event = .deadline, .expect = .{ .process = .reaping, .stop = .stopped } },
    .{ .from = .observed_reaping, .event = .deadline, .expect = .{ .process = .reaping, .stop = .none } },
    .{ .from = .checking_group, .event = .deadline, .expect = .{ .process = .checking_group, .stop = .none } },
    .{ .from = .gone, .event = .deadline, .expect = .{ .process = .gone, .stop = .none } },

    .{ .from = .running, .event = .leader_exit, .expect = .{ .process = .grace, .stop = .none, .signal = .terminate_group } },
    .{ .from = .grace, .event = .leader_exit, .expect = .{ .process = .grace, .stop = .stopped } },

    .{ .from = .running, .event = .grace_reached, .expect = .{ .process = .running, .stop = .none } },
    .{ .from = .grace, .event = .grace_reached, .expect = .{ .process = .reaping, .stop = .stopped, .signal = .kill_group_and_leader } },
    .{ .from = .observed_grace, .event = .grace_reached, .expect = .{ .process = .reaping, .stop = .none, .signal = .kill_group } },
    .{ .from = .reaping, .event = .grace_reached, .expect = .{ .process = .reaping, .stop = .stopped } },
    .{ .from = .observed_reaping, .event = .grace_reached, .expect = .{ .process = .reaping, .stop = .none } },
    .{ .from = .checking_group, .event = .grace_reached, .expect = .{ .process = .checking_group, .stop = .none } },
    .{ .from = .gone, .event = .grace_reached, .expect = .{ .process = .gone, .stop = .none } },

    .{ .from = .observed_grace, .event = .group_only_leader, .expect = .{ .process = .reaping, .stop = .none, .signal = .kill_group } },

    .{ .from = .reaping, .event = .reap_same, .expect = .{ .process = .checking_group, .stop = .stopped } },
    .{ .from = .observed_reaping, .event = .reap_same, .expect = .{ .process = .checking_group, .stop = .none } },
    .{ .from = .reaping, .event = .reap_other, .expect = .{ .process = .checking_group, .stop = .stopped } },
    .{ .from = .observed_reaping, .event = .reap_other, .expect = .{ .process = .checking_group, .stop = .none, .status_changed = true } },

    .{ .from = .checking_group, .event = .group_absent, .expect = .{ .process = .gone, .stop = .none } },

    .{ .from = .running, .event = .seal_failure, .expect = .{ .process = .running, .stop = .none, .capture = .seal } },
    .{ .from = .grace, .event = .seal_failure, .expect = .{ .process = .grace, .stop = .stopped, .capture = .seal } },
    .{ .from = .observed_grace, .event = .seal_failure, .expect = .{ .process = .grace, .stop = .none, .capture = .seal } },
    .{ .from = .reaping, .event = .seal_failure, .expect = .{ .process = .reaping, .stop = .stopped, .capture = .seal } },
    .{ .from = .observed_reaping, .event = .seal_failure, .expect = .{ .process = .reaping, .stop = .none, .capture = .seal } },
    .{ .from = .checking_group, .event = .seal_failure, .expect = .{ .process = .checking_group, .stop = .none, .capture = .seal } },
    .{ .from = .gone, .event = .seal_failure, .expect = .{ .process = .gone, .stop = .none, .capture = .seal } },

    .{ .from = .running, .event = .signal_failed, .expect = .{ .process = .running, .stop = .none, .signal_failed = true } },
    .{ .from = .grace, .event = .signal_failed, .expect = .{ .process = .grace, .stop = .stopped, .signal_failed = true } },
    .{ .from = .observed_grace, .event = .signal_failed, .expect = .{ .process = .grace, .stop = .none, .signal_failed = true } },
    .{ .from = .reaping, .event = .signal_failed, .expect = .{ .process = .reaping, .stop = .stopped, .signal_failed = true } },
    .{ .from = .observed_reaping, .event = .signal_failed, .expect = .{ .process = .reaping, .stop = .none, .signal_failed = true } },
    .{ .from = .checking_group, .event = .signal_failed, .expect = .{ .process = .checking_group, .stop = .none, .signal_failed = true } },
    .{ .from = .gone, .event = .signal_failed, .expect = .{ .process = .gone, .stop = .none, .signal_failed = true, .retired = false } },

    .{ .from = .running, .event = .pipe_end, .expect = .{ .process = .running, .stop = .none, .stdout = .{ .closed = .eof } } },
    .{ .from = .grace, .event = .pipe_end, .expect = .{ .process = .grace, .stop = .stopped, .stdout = .{ .closed = .eof } } },
    .{ .from = .observed_grace, .event = .pipe_end, .expect = .{ .process = .grace, .stop = .none, .stdout = .{ .closed = .eof } } },
    .{ .from = .reaping, .event = .pipe_end, .expect = .{ .process = .reaping, .stop = .stopped, .stdout = .{ .closed = .eof } } },
    .{ .from = .observed_reaping, .event = .pipe_end, .expect = .{ .process = .reaping, .stop = .none, .stdout = .{ .closed = .eof } } },
    .{ .from = .checking_group, .event = .pipe_end, .expect = .{ .process = .checking_group, .stop = .none, .stdout = .{ .closed = .eof } } },
    .{ .from = .gone, .event = .pipe_end, .expect = .{ .process = .gone, .stop = .none, .stdout = .{ .closed = .eof }, .retired = true } },

    .{ .from = .running, .event = .pipe_failed, .expect = .{ .process = .grace, .stop = .capture_failed, .stdout = .{ .closed = .failed }, .capture = .write, .signal = .terminate_group } },
    .{ .from = .grace, .event = .pipe_failed, .expect = .{ .process = .grace, .stop = .stopped, .stdout = .{ .closed = .failed }, .capture = .write } },
    .{ .from = .observed_grace, .event = .pipe_failed, .expect = .{ .process = .grace, .stop = .capture_failed, .stdout = .{ .closed = .failed }, .capture = .write } },
    .{ .from = .reaping, .event = .pipe_failed, .expect = .{ .process = .reaping, .stop = .stopped, .stdout = .{ .closed = .failed }, .capture = .write } },
    .{ .from = .observed_reaping, .event = .pipe_failed, .expect = .{ .process = .reaping, .stop = .capture_failed, .stdout = .{ .closed = .failed }, .capture = .write } },
    .{ .from = .checking_group, .event = .pipe_failed, .expect = .{ .process = .checking_group, .stop = .capture_failed, .stdout = .{ .closed = .failed }, .capture = .write } },
    .{ .from = .gone, .event = .pipe_failed, .expect = .{ .process = .gone, .stop = .capture_failed, .stdout = .{ .closed = .failed }, .capture = .write, .retired = true } },

    .{ .from = .running, .pipe = .tail, .event = .pipe_bytes, .expect = .{ .process = .running, .stop = .none, .stdout = .{ .tail = 2 } } },
    .{ .from = .gone, .pipe = .tail, .event = .pipe_bytes, .expect = .{ .process = .gone, .stop = .none, .stdout = .{ .tail = 2 } } },
    .{ .from = .running, .pipe = .tail, .event = .pipe_end, .expect = .{ .process = .running, .stop = .none, .stdout = .{ .closed = .failed }, .capture = .read } },
    .{ .from = .gone, .pipe = .tail, .event = .pipe_end, .expect = .{ .process = .gone, .stop = .none, .stdout = .{ .closed = .failed }, .capture = .read, .retired = true } },
    .{ .from = .running, .pipe = .tail, .event = .pipe_failed, .expect = .{ .process = .running, .stop = .none, .stdout = .{ .closed = .failed }, .capture = .write } },

    .{ .from = .gone, .pipe = .closed, .event = .signal_failed, .expect = .{ .process = .gone, .stop = .none, .stdout = .{ .closed = .eof }, .signal_failed = true, .retired = true } },
};

fn setUp(setup: Setup, pipe: PipeSetup) Self {
    var lifecycle = Self.start(at(0), 100);
    switch (setup) {
        .running => {},
        .grace => _ = lifecycle.requestTermination(.stopped, at(0)),
        .observed_grace => _ = lifecycle.observeLeader(.{ .exited = 0 }, at(0)),
        .reaping => {
            _ = lifecycle.requestTermination(.stopped, at(0));
            _ = lifecycle.expireGrace(at(100));
        },
        .observed_reaping => {
            _ = lifecycle.observeLeader(.{ .exited = 0 }, at(0));
            _ = lifecycle.groupHoldsOnlyLeader();
        },
        .checking_group => {
            _ = lifecycle.observeLeader(.{ .exited = 0 }, at(0));
            _ = lifecycle.groupHoldsOnlyLeader();
            lifecycle.reaped(.{ .exited = 0 }) catch unreachable;
        },
        .gone => {
            _ = lifecycle.observeLeader(.{ .exited = 0 }, at(0));
            _ = lifecycle.groupHoldsOnlyLeader();
            lifecycle.reaped(.{ .exited = 0 }) catch unreachable;
            lifecycle.groupAbsent();
        },
    }
    switch (pipe) {
        .reading => {},
        .tail => lifecycle.beginTail(.stdout, 3),
        .closed => _ = lifecycle.observePipe(.stdout, .end, at(0)),
    }
    _ = lifecycle.observePipe(.stderr, .end, at(0));
    return lifecycle;
}

const Got = struct {
    process: Tag,
    stop: StopReason,
    stdout: Pipe,
    capture: CaptureFailure,
    signal: ?Signal,
    expired: bool,
    status_changed: bool,
    signal_failed: bool,
    retired: bool,
};

fn fire(lifecycle: *Self, event: Event) Got {
    var signal: ?Signal = null;
    var expired = false;
    var status_changed = false;
    switch (event) {
        .stop => signal = lifecycle.requestTermination(.stopped, at(10)),
        .deadline => if (lifecycle.expireDeadline(at(100))) |expiry| {
            expired = true;
            signal = expiry.signal;
        },
        .leader_exit => signal = lifecycle.observeLeader(.{ .exited = 0 }, at(10)),
        .grace_reached => signal = lifecycle.expireGrace(at(100)),
        .group_only_leader => signal = lifecycle.groupHoldsOnlyLeader(),
        .reap_same => lifecycle.reaped(.{ .exited = 0 }) catch |err| switch (err) {
            error.BashStatusChanged => status_changed = true,
        },
        .reap_other => lifecycle.reaped(.{ .exited = 4 }) catch |err| switch (err) {
            error.BashStatusChanged => status_changed = true,
        },
        .group_absent => lifecycle.groupAbsent(),
        .pipe_end => signal = lifecycle.observePipe(.stdout, .end, at(10)),
        .pipe_bytes => signal = lifecycle.observePipe(.stdout, .{ .bytes = 1 }, at(10)),
        .pipe_failed => signal = lifecycle.observePipe(.stdout, .{ .failed = .write }, at(10)),
        .seal_failure => lifecycle.recordSealFailure(),
        .signal_failed => lifecycle.recordSignal(.failed),
    }
    return .{
        .process = std.meta.activeTag(lifecycle.process),
        .stop = lifecycle.stop_reason,
        .stdout = lifecycle.pipes.get(.stdout),
        .capture = lifecycle.capture_failure,
        .signal = signal,
        .expired = expired,
        .status_changed = status_changed,
        .signal_failed = lifecycle.signalFailed(),
        .retired = lifecycle.retired(),
    };
}

test "EXR-115 every lifecycle state and event lands in its table row" {
    for (owner_rows, 0..) |row, index| {
        errdefer std.debug.print("EXR-115 row {d}: from {s}, pipe {s}, event {s}\n", .{
            index, @tagName(row.from), @tagName(row.pipe), @tagName(row.event),
        });
        var lifecycle = setUp(row.from, row.pipe);
        const got = fire(&lifecycle, row.event);
        try std.testing.expectEqual(row.expect.process, got.process);
        try std.testing.expectEqual(row.expect.stop, got.stop);
        try std.testing.expectEqual(row.expect.stdout, got.stdout);
        try std.testing.expectEqual(row.expect.capture, got.capture);
        try std.testing.expectEqual(row.expect.signal, got.signal);
        try std.testing.expectEqual(row.expect.expired, got.expired);
        try std.testing.expectEqual(row.expect.status_changed, got.status_changed);
        try std.testing.expectEqual(row.expect.signal_failed, got.signal_failed);
        try std.testing.expectEqual(row.expect.retired, got.retired);
    }
}
