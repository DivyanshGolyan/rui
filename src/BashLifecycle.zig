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

pub const Event = union(enum) {
    stop: struct { reason: StopReason, at: Timestamp },
    deadline: Timestamp,
    leader: struct { term: Term, at: Timestamp },
    grace: Timestamp,
    group_only_leader,
    signal: SignalResult,
    /// `term` is null for a poll that found the leader not yet reaped.
    reap: struct { term: ?Term, at: Timestamp },
    group_absent,
    pipe: struct { stream: Stream, read: PipeRead, at: Timestamp },
    begin_tail: struct { stream: Stream, queued: ?u64 },
    seal_failure,
};

pub const Outcome = struct {
    signal: ?Signal = null,
    expiry: ?Expiry = null,
    status_changed: bool = false,
    cleanup_unconfirmed: bool = false,
};

pub const View = struct {
    phase: std.meta.Tag(Process),
    deadline: ?Timestamp,
    gone: ?Term,
    pipes: Pipes,
    stop_reason: StopReason,
    capture_failure: CaptureFailure,
    /// Includes a denied group signal.
    signal_failed: bool,
    /// Only a failed signal delivery; a denied group signal does not count.
    signal_failure: bool,
    awaits_leader: bool,
    awaits_group: bool,
    pipes_closed: bool,
    retired: bool,
    capture_incomplete: bool,
};

const Transition = struct { state: Self, outcome: Outcome };

pub fn start(started: Timestamp, timeout_ms: u64) Self {
    return .{ .process = .{ .running = .{ .deadline = deadline.after(started, timeout_ms) } } };
}

pub fn apply(self: *Self, event: Event) Outcome {
    const transition = next(self.*, event);
    self.* = transition.state;
    return transition.outcome;
}

pub fn view(self: *const Self) View {
    return .{
        .phase = std.meta.activeTag(self.process),
        .deadline = if (self.process == .running) self.process.running.deadline else null,
        .gone = if (self.process == .gone) self.process.gone else null,
        .pipes = self.pipes,
        .stop_reason = self.stop_reason,
        .capture_failure = self.capture_failure,
        .signal_failed = self.signal_failure or self.group_permission_denied,
        .signal_failure = self.signal_failure,
        .awaits_leader = awaitsLeader(self.process),
        .awaits_group = awaitsGroup(self.process),
        .pipes_closed = pipesClosed(self.pipes),
        .retired = self.process == .gone and pipesClosed(self.pipes),
        .capture_incomplete = captureIncomplete(self.pipes),
    };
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

pub fn resolution(self: *const Self) Resolution {
    std.debug.assert(self.process == .gone and pipesClosed(self.pipes));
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

fn next(state: Self, event: Event) Transition {
    var process = state.process;
    var pipes = state.pipes;
    var stop_reason = state.stop_reason;
    var capture_failure = state.capture_failure;
    var signal_failure = state.signal_failure;
    var group_permission_denied = state.group_permission_denied;
    var outcome: Outcome = .{};
    switch (event) {
        .stop => |stop| outcome.signal = stopFor(stop.reason, stop.at, &process, &stop_reason),
        .deadline => |now| {
            if (process == .running and deadline.reached(now, process.running.deadline)) {
                const expired = process.running.deadline;
                if (stop_reason == .none) stop_reason = .timed_out;
                outcome.expiry = .{ .deadline = expired, .signal = beginGrace(&process, now).? };
            }
        },
        .leader => |leader| {
            std.debug.assert(awaitsLeader(process));
            switch (process) {
                .running => |*value| value.observed = leader.term,
                .grace => |*value| value.observed = leader.term,
                else => unreachable,
            }
            outcome.signal = beginGrace(&process, leader.at);
        },
        .grace => |now| {
            if (process == .grace and deadline.reached(now, process.grace.kill_at)) outcome.signal = endGrace(&process);
        },
        .group_only_leader => {
            std.debug.assert(awaitsGroup(process));
            outcome.signal = endGrace(&process);
        },
        .signal => |result| switch (result) {
            .delivered => {},
            .failed => signal_failure = true,
            .group_permission_denied => group_permission_denied = true,
        },
        .reap => |reap| {
            std.debug.assert(process == .reaping);
            const reaping = process.reaping;
            if (reap.term) |term| {
                process = .{ .checking_group = .{
                    .term = reaping.observed orelse term,
                    .cleanup_deadline = reaping.cleanup_deadline,
                } };
                if (reaping.observed) |observed| outcome.status_changed = !std.meta.eql(observed, term);
            } else if (deadline.reached(reap.at, reaping.cleanup_deadline)) {
                outcome.cleanup_unconfirmed = true;
            }
        },
        .group_absent => {
            std.debug.assert(process == .checking_group);
            const term = process.checking_group.term;
            process = .{ .gone = term };
        },
        .pipe => |read_event| {
            const pipe = pipes.getPtr(read_event.stream);
            switch (pipe.*) {
                .closed => unreachable,
                .reading => switch (read_event.read) {
                    .empty, .bytes => {},
                    .end => pipe.* = .{ .closed = .eof },
                    .failed => |failure| {
                        failPipe(pipe, &capture_failure, failure);
                        outcome.signal = stopFor(.capture_failed, read_event.at, &process, &stop_reason);
                    },
                },
                .tail => |owed| switch (read_event.read) {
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
                    } else failPipe(pipe, &capture_failure, .read),
                    .failed => |failure| failPipe(pipe, &capture_failure, failure),
                },
            }
        },
        .begin_tail => |tail| {
            const pipe = pipes.getPtr(tail.stream);
            std.debug.assert(pipe.* == .reading);
            if (tail.queued) |bytes| {
                pipe.* = .{ .tail = bytes };
            } else {
                pipe.* = .{ .closed = .failed };
                capture_failure = .read;
            }
        },
        .seal_failure => capture_failure = .seal,
    }
    return .{
        .state = .{
            .process = process,
            .pipes = pipes,
            .stop_reason = stop_reason,
            .capture_failure = capture_failure,
            .signal_failure = signal_failure,
            .group_permission_denied = group_permission_denied,
        },
        .outcome = outcome,
    };
}

fn stopFor(reason: StopReason, now: Timestamp, process: *Process, stop_reason: *StopReason) ?Signal {
    std.debug.assert(reason != .none);
    if (stop_reason.* == .none) stop_reason.* = reason;
    return beginGrace(process, now);
}

fn beginGrace(process: *Process, now: Timestamp) ?Signal {
    if (process.* != .running) return null;
    const observed = process.running.observed;
    process.* = .{ .grace = .{
        .kill_at = deadline.after(now, termination_grace_ms),
        .cleanup_deadline = deadline.after(now, cleanup_observation_ms),
        .observed = observed,
    } };
    return .terminate_group;
}

fn endGrace(process: *Process) Signal {
    const grace = process.grace;
    process.* = .{ .reaping = .{
        .cleanup_deadline = grace.cleanup_deadline,
        .observed = grace.observed,
    } };
    return if (grace.observed == null) .kill_group_and_leader else .kill_group;
}

fn failPipe(pipe: *Pipe, capture_failure: *CaptureFailure, failure: CaptureFailure) void {
    std.debug.assert(failure != .none);
    pipe.* = .{ .closed = .failed };
    capture_failure.* = failure;
}

fn awaitsLeader(process: Process) bool {
    return switch (process) {
        .running => |value| value.observed == null,
        .grace => |value| value.observed == null,
        .reaping, .checking_group, .gone => false,
    };
}

fn awaitsGroup(process: Process) bool {
    return process == .grace and process.grace.observed != null;
}

fn pipesClosed(pipes: Pipes) bool {
    return pipes.get(.stdout) == .closed and pipes.get(.stderr) == .closed;
}

fn captureIncomplete(pipes: Pipes) bool {
    for (pipes.values) |pipe| switch (pipe) {
        .closed => |reason| if (reason != .eof) return true,
        else => return true,
    };
    return false;
}

fn at(milliseconds: u64) Timestamp {
    return deadline.after(std.Io.Timestamp.fromNanoseconds(0).withClock(.awake), milliseconds);
}

fn retire(self: *Self, term: Term, now: Timestamp) !void {
    if (self.view().awaits_leader) _ = self.apply(.{ .leader = .{ .term = term, .at = now } });
    _ = self.apply(.{ .grace = deadline.after(now, termination_grace_ms) });
    const reaped = self.apply(.{ .reap = .{ .term = term, .at = now } });
    if (reaped.status_changed) return error.BashStatusChanged;
    _ = self.apply(.group_absent);
    for (std.enums.values(Stream)) |stream| {
        switch (self.view().pipes.get(stream)) {
            .closed => {},
            .reading => _ = self.apply(.{ .pipe = .{ .stream = stream, .read = .end, .at = now } }),
            .tail => |owed| {
                if (owed != 0) _ = self.apply(.{ .pipe = .{ .stream = stream, .read = .{ .bytes = owed }, .at = now } });
                _ = self.apply(.{ .pipe = .{ .stream = stream, .read = .end, .at = now } });
            },
        }
    }
}

test "natural exit terminates the original group before reaping" {
    var lifecycle = Self.start(at(0), 1_000);
    try std.testing.expect(lifecycle.view().awaits_leader);
    try std.testing.expectEqual(Signal.terminate_group, lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = at(10) } }).signal.?);
    try std.testing.expect(!lifecycle.view().awaits_leader);
    try std.testing.expectEqual(StopReason.none, lifecycle.view().stop_reason);
    try std.testing.expect(lifecycle.apply(.{ .grace = at(109) }).signal == null);
    try std.testing.expectEqual(Signal.kill_group, lifecycle.apply(.{ .grace = at(110) }).signal.?);
    _ = lifecycle.apply(.{ .reap = .{ .term = .{ .exited = 0 }, .at = at(110) } });
    try std.testing.expect(!lifecycle.view().retired);
    _ = lifecycle.apply(.group_absent);
    try std.testing.expect(!lifecycle.view().retired);
    try std.testing.expect(lifecycle.apply(.{ .pipe = .{ .stream = .stdout, .read = .{ .bytes = 7 }, .at = at(111) } }).signal == null);
    try std.testing.expect(lifecycle.apply(.{ .pipe = .{ .stream = .stdout, .read = .empty, .at = at(111) } }).signal == null);
    try std.testing.expectEqual(Pipe.reading, lifecycle.view().pipes.get(.stdout));
    _ = lifecycle.apply(.{ .pipe = .{ .stream = .stdout, .read = .end, .at = at(111) } });
    _ = lifecycle.apply(.{ .pipe = .{ .stream = .stderr, .read = .end, .at = at(111) } });
    try std.testing.expect(lifecycle.view().retired);
    try std.testing.expect(!lifecycle.view().capture_incomplete);
    try std.testing.expectEqual(Resolution.succeeded, lifecycle.resolution());
}

test "deadline expiry fixes grace from the service-time observation" {
    var lifecycle = Self.start(at(0), 100);
    try std.testing.expect(lifecycle.apply(.{ .deadline = at(99) }).expiry == null);
    try std.testing.expectEqual(Tag.running, lifecycle.view().phase);
    const expiry = lifecycle.apply(.{ .deadline = at(130) }).expiry.?;
    try std.testing.expectEqual(at(100).raw.nanoseconds, expiry.deadline.raw.nanoseconds);
    try std.testing.expectEqual(Signal.terminate_group, expiry.signal);
    try std.testing.expectEqual(StopReason.timed_out, lifecycle.view().stop_reason);
    try std.testing.expectEqual(at(230).raw.nanoseconds, lifecycle.process.grace.kill_at.raw.nanoseconds);
    try std.testing.expectEqual(at(5_130).raw.nanoseconds, lifecycle.process.grace.cleanup_deadline.raw.nanoseconds);
    try std.testing.expect(lifecycle.apply(.{ .deadline = at(131) }).expiry == null);
    try std.testing.expectEqual(Signal.kill_group_and_leader, lifecycle.apply(.{ .grace = at(230) }).signal.?);
}

test "the first termination fixes reason and deadlines" {
    var lifecycle = Self.start(at(0), 100);
    try std.testing.expectEqual(Signal.terminate_group, lifecycle.apply(.{ .stop = .{ .reason = .infrastructure_shutdown, .at = at(1) } }).signal.?);
    const grace = lifecycle.process.grace;
    for ([_]StopReason{ .stopped, .timed_out, .capture_failed, .infrastructure_shutdown }) |reason| {
        try std.testing.expect(lifecycle.apply(.{ .stop = .{ .reason = reason, .at = at(50) } }).signal == null);
    }
    try std.testing.expect(lifecycle.apply(.{ .deadline = at(200) }).expiry == null);
    try std.testing.expectEqual(StopReason.infrastructure_shutdown, lifecycle.view().stop_reason);
    try std.testing.expectEqual(grace.kill_at.raw.nanoseconds, lifecycle.process.grace.kill_at.raw.nanoseconds);
    try std.testing.expectEqual(grace.cleanup_deadline.raw.nanoseconds, lifecycle.process.grace.cleanup_deadline.raw.nanoseconds);
    try std.testing.expect(lifecycle.apply(.{ .leader = .{ .term = .{ .signal = 15 }, .at = at(60) } }).signal == null);
    try std.testing.expectEqual(Signal.kill_group, lifecycle.apply(.{ .grace = at(101) }).signal.?);
}

test "a later reap disagreeing with the observation keeps the observed status" {
    var lifecycle = Self.start(at(0), 100);
    _ = lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 3 }, .at = at(1) } });
    _ = lifecycle.apply(.{ .grace = at(101) });
    try std.testing.expect(lifecycle.apply(.{ .reap = .{ .term = .{ .exited = 4 }, .at = at(101) } }).status_changed);
    try std.testing.expectEqual(Term{ .exited = 3 }, lifecycle.process.checking_group.term);

    var unobserved = Self.start(at(0), 100);
    _ = unobserved.apply(.{ .stop = .{ .reason = .stopped, .at = at(1) } });
    _ = unobserved.apply(.{ .grace = at(101) });
    try std.testing.expect(!unobserved.apply(.{ .reap = .{ .term = .{ .signal = 9 }, .at = at(101) } }).status_changed);
    try std.testing.expectEqual(Term{ .signal = 9 }, unobserved.process.checking_group.term);
}

test "a lone observed leader ends the grace at once, and only then" {
    const Entry = enum { exit_while_running, stop_then_exit, stop_unobserved, running };
    for (std.enums.values(Entry)) |entry| {
        var lifecycle = Self.start(at(0), 1_000);
        switch (entry) {
            .exit_while_running => _ = lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = at(10) } }),
            .stop_then_exit => {
                _ = lifecycle.apply(.{ .stop = .{ .reason = .stopped, .at = at(10) } });
                try std.testing.expect(lifecycle.apply(.{ .leader = .{ .term = .{ .signal = 15 }, .at = at(20) } }).signal == null);
            },
            .stop_unobserved => _ = lifecycle.apply(.{ .stop = .{ .reason = .stopped, .at = at(10) } }),
            .running => {},
        }
        const lone = entry == .exit_while_running or entry == .stop_then_exit;
        try std.testing.expectEqual(lone, lifecycle.view().awaits_group);
        if (!lone) continue;
        try std.testing.expectEqual(Signal.kill_group, lifecycle.apply(.group_only_leader).signal.?);
        try std.testing.expectEqual(Tag.reaping, lifecycle.view().phase);
        try std.testing.expect(!lifecycle.view().awaits_group);
        try std.testing.expect(lifecycle.apply(.{ .grace = at(1_000) }).signal == null);
        try std.testing.expectEqual(at(5_010).raw.nanoseconds, lifecycle.process.reaping.cleanup_deadline.raw.nanoseconds);
    }
}

test "reaping is unconfirmed only from the cleanup watchdog" {
    var early = setUp(.reaping, .reading);
    try std.testing.expect(!early.apply(.{ .reap = .{ .term = null, .at = at(4_999) } }).cleanup_unconfirmed);
    var late = setUp(.reaping, .reading);
    try std.testing.expect(late.apply(.{ .reap = .{ .term = null, .at = at(5_000) } }).cleanup_unconfirmed);
    try std.testing.expectEqual(Tag.reaping, late.view().phase);
}

test "capture cutoff waits for group absence or the cleanup watchdog" {
    const Phase = enum { running, grace, reaping, checking_group, gone };
    for (std.enums.values(Phase)) |phase| for ([_]u64{ 4_999, 5_000, 5_001 }) |now_ms| {
        var lifecycle = Self.start(at(0), 10_000);
        _ = lifecycle.apply(.{ .pipe = .{ .stream = .stderr, .read = .end, .at = at(0) } });
        if (phase != .running) _ = lifecycle.apply(.{ .stop = .{ .reason = .stopped, .at = at(0) } });
        if (@backingInt(phase) >= @backingInt(Phase.reaping)) _ = lifecycle.apply(.{ .grace = at(100) });
        if (@backingInt(phase) >= @backingInt(Phase.checking_group)) _ = lifecycle.apply(.{ .reap = .{ .term = .{ .exited = 0 }, .at = at(100) } });
        if (phase == .gone) _ = lifecycle.apply(.group_absent);

        const watchdog = now_ms >= 5_000 and phase != .running and phase != .gone;
        const result = lifecycle.cutoff(at(now_ms));
        if (phase == .gone or watchdog) {
            try std.testing.expectEqual(watchdog, result.?.unconfirmed);
            try std.testing.expect(result.?.snapshot.eql(.initOne(.stdout)));
            _ = lifecycle.apply(.{ .begin_tail = .{ .stream = .stdout, .queued = 2 } });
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
        var lifecycle = setUp(.gone, .reading);
        _ = lifecycle.apply(.{ .begin_tail = .{ .stream = .stdout, .queued = case.owed } });
        try std.testing.expect(lifecycle.apply(.{ .pipe = .{ .stream = .stdout, .read = case.read, .at = at(101) } }).signal == null);
        try std.testing.expectEqual(@as(Pipe, switch (case.expected) {
            .owed => |owed| .{ .tail = owed },
            .closed => |reason| .{ .closed = reason },
        }), lifecycle.view().pipes.get(.stdout));
        try std.testing.expectEqual(case.failure, lifecycle.view().capture_failure);
        try std.testing.expectEqual(StopReason.none, lifecycle.view().stop_reason);
    }

    var lifecycle = Self.start(at(0), 100);
    _ = lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = at(0) } });
    _ = lifecycle.apply(.{ .grace = at(100) });
    _ = lifecycle.apply(.{ .reap = .{ .term = .{ .exited = 0 }, .at = at(100) } });
    _ = lifecycle.apply(.group_absent);
    _ = lifecycle.apply(.{ .begin_tail = .{ .stream = .stdout, .queued = 3 } });
    _ = lifecycle.apply(.{ .begin_tail = .{ .stream = .stderr, .queued = 0 } });
    _ = lifecycle.apply(.{ .pipe = .{ .stream = .stdout, .read = .{ .bytes = 3 }, .at = at(101) } });
    _ = lifecycle.apply(.{ .pipe = .{ .stream = .stdout, .read = .end, .at = at(102) } });
    try std.testing.expect(lifecycle.view().capture_incomplete);
    _ = lifecycle.apply(.{ .pipe = .{ .stream = .stderr, .read = .empty, .at = at(102) } });
    try std.testing.expect(lifecycle.view().retired);
    try std.testing.expect(lifecycle.view().capture_incomplete);
    try std.testing.expectEqual(Resolution.succeeded, lifecycle.resolution());
}

test "capture failure stops a running Attempt and saves storage failure" {
    for (std.enums.values(CaptureFailure)) |failure| {
        if (failure == .none or failure == .seal) continue;
        var lifecycle = Self.start(at(0), 100);
        try std.testing.expectEqual(Signal.terminate_group, lifecycle.apply(.{ .pipe = .{ .stream = .stderr, .read = .{ .failed = failure }, .at = at(5) } }).signal.?);
        try std.testing.expectEqual(StopReason.capture_failed, lifecycle.view().stop_reason);
        try std.testing.expectEqual(failure, lifecycle.view().capture_failure);
        try std.testing.expectEqual(at(105).raw.nanoseconds, lifecycle.process.grace.kill_at.raw.nanoseconds);
        try lifecycle.retire(.{ .exited = 0 }, at(6));
        try std.testing.expectEqual(Resolution.storage_failed, lifecycle.resolution());
    }

    var live = Self.start(at(0), 100);
    _ = live.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = at(1) } });
    try std.testing.expect(live.apply(.{ .pipe = .{ .stream = .stdout, .read = .{ .failed = .read }, .at = at(2) } }).signal == null);
    try std.testing.expect(live.apply(.{ .stop = .{ .reason = .stopped, .at = at(3) } }).signal == null);
    try live.retire(.{ .exited = 0 }, at(4));
    try std.testing.expectEqual(Resolution.storage_failed, live.resolution());
}

test "finite-tail capture failure leaves the stop reason to a later request" {
    const Failure = enum { snapshot, tail_read };
    const Later = enum { none, stop, shutdown };
    for (std.enums.values(Failure)) |failure| for (std.enums.values(Later)) |later| {
        var lifecycle = Self.start(at(0), 100);
        _ = lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = at(1) } });
        _ = lifecycle.apply(.{ .grace = at(101) });
        _ = lifecycle.apply(.{ .reap = .{ .term = .{ .exited = 0 }, .at = at(101) } });
        _ = lifecycle.apply(.group_absent);
        _ = lifecycle.apply(.{ .begin_tail = .{ .stream = .stderr, .queued = 32 * 1024 } });
        switch (failure) {
            .snapshot => _ = lifecycle.apply(.{ .begin_tail = .{ .stream = .stdout, .queued = null } }),
            .tail_read => {
                _ = lifecycle.apply(.{ .begin_tail = .{ .stream = .stdout, .queued = 8 } });
                try std.testing.expect(lifecycle.apply(.{ .pipe = .{ .stream = .stdout, .read = .{ .failed = .write }, .at = at(102) } }).signal == null);
            },
        }
        try std.testing.expectEqual(Pipe{ .closed = .failed }, lifecycle.view().pipes.get(.stdout));
        try std.testing.expectEqual(StopReason.none, lifecycle.view().stop_reason);
        switch (later) {
            .none => {},
            .stop => try std.testing.expect(lifecycle.apply(.{ .stop = .{ .reason = .stopped, .at = at(103) } }).signal == null),
            .shutdown => try std.testing.expect(lifecycle.apply(.{ .stop = .{ .reason = .infrastructure_shutdown, .at = at(103) } }).signal == null),
        }
        _ = lifecycle.apply(.{ .pipe = .{ .stream = .stderr, .read = .{ .bytes = 32 * 1024 }, .at = at(104) } });
        _ = lifecycle.apply(.{ .pipe = .{ .stream = .stderr, .read = .end, .at = at(104) } });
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
        if (case.reason) |reason| _ = lifecycle.apply(.{ .stop = .{ .reason = reason, .at = at(1) } });
        try lifecycle.retire(case.term, at(2));
        if (case.failure == .seal) _ = lifecycle.apply(.seal_failure);
        try std.testing.expectEqual(case.expected, lifecycle.resolution());
    }
}

test "signal results are independent facts" {
    var lifecycle = Self.start(at(0), 100);
    _ = lifecycle.apply(.{ .signal = .delivered });
    try std.testing.expect(!lifecycle.signal_failure and !lifecycle.group_permission_denied);
    _ = lifecycle.apply(.{ .signal = .group_permission_denied });
    try std.testing.expect(!lifecycle.signal_failure and lifecycle.group_permission_denied);
    _ = lifecycle.apply(.{ .signal = .failed });
    _ = lifecycle.apply(.{ .signal = .delivered });
    try std.testing.expect(lifecycle.signal_failure and lifecycle.group_permission_denied);
}

const Tag = std.meta.Tag(Process);
const Setup = enum { running, grace, observed_grace, reaping, observed_reaping, checking_group, gone };
const PipeSetup = enum { reading, tail, closed };
const Step = enum {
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

const Row = struct { from: Setup, pipe: PipeSetup = .reading, event: Step, expect: Expect };

// Every row is one (state, event) pair the public API accepts. `grace` is a lifecycle
// stopped before its leader was observed; `observed_grace` saw the leader exit and waits
// for the group; `reaping` and `observed_reaping` follow the same split. stderr is closed
// in every row, so `retired` follows stdout alone. Pairs that `next` asserts against (a
// second leader observation, a reap outside `reaping`, and so on) are not rows.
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
        .grace => _ = lifecycle.apply(.{ .stop = .{ .reason = .stopped, .at = at(0) } }),
        .observed_grace => _ = lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = at(0) } }),
        .reaping => {
            _ = lifecycle.apply(.{ .stop = .{ .reason = .stopped, .at = at(0) } });
            _ = lifecycle.apply(.{ .grace = at(100) });
        },
        .observed_reaping => {
            _ = lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = at(0) } });
            _ = lifecycle.apply(.group_only_leader);
        },
        .checking_group => {
            _ = lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = at(0) } });
            _ = lifecycle.apply(.group_only_leader);
            _ = lifecycle.apply(.{ .reap = .{ .term = .{ .exited = 0 }, .at = at(0) } });
        },
        .gone => {
            _ = lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = at(0) } });
            _ = lifecycle.apply(.group_only_leader);
            _ = lifecycle.apply(.{ .reap = .{ .term = .{ .exited = 0 }, .at = at(0) } });
            _ = lifecycle.apply(.group_absent);
        },
    }
    switch (pipe) {
        .reading => {},
        .tail => _ = lifecycle.apply(.{ .begin_tail = .{ .stream = .stdout, .queued = 3 } }),
        .closed => _ = lifecycle.apply(.{ .pipe = .{ .stream = .stdout, .read = .end, .at = at(0) } }),
    }
    _ = lifecycle.apply(.{ .pipe = .{ .stream = .stderr, .read = .end, .at = at(0) } });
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

fn fire(lifecycle: *Self, step: Step) Got {
    const outcome: Outcome = switch (step) {
        .stop => lifecycle.apply(.{ .stop = .{ .reason = .stopped, .at = at(10) } }),
        .deadline => lifecycle.apply(.{ .deadline = at(100) }),
        .leader_exit => lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = at(10) } }),
        .grace_reached => lifecycle.apply(.{ .grace = at(100) }),
        .group_only_leader => lifecycle.apply(.group_only_leader),
        .reap_same => lifecycle.apply(.{ .reap = .{ .term = .{ .exited = 0 }, .at = at(10) } }),
        .reap_other => lifecycle.apply(.{ .reap = .{ .term = .{ .exited = 4 }, .at = at(10) } }),
        .group_absent => lifecycle.apply(.group_absent),
        .pipe_end => lifecycle.apply(.{ .pipe = .{ .stream = .stdout, .read = .end, .at = at(10) } }),
        .pipe_bytes => lifecycle.apply(.{ .pipe = .{ .stream = .stdout, .read = .{ .bytes = 1 }, .at = at(10) } }),
        .pipe_failed => lifecycle.apply(.{ .pipe = .{ .stream = .stdout, .read = .{ .failed = .write }, .at = at(10) } }),
        .seal_failure => lifecycle.apply(.seal_failure),
        .signal_failed => lifecycle.apply(.{ .signal = .failed }),
    };
    const seen = lifecycle.view();
    return .{
        .process = seen.phase,
        .stop = seen.stop_reason,
        .stdout = seen.pipes.get(.stdout),
        .capture = seen.capture_failure,
        .signal = if (outcome.expiry) |expiry| expiry.signal else outcome.signal,
        .expired = outcome.expiry != null,
        .status_changed = outcome.status_changed,
        .signal_failed = seen.signal_failed,
        .retired = seen.retired,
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
