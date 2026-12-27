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

pub const GroupCheck = enum { none, owed, asked };

pub const Exit = struct {
    term: Term,
    check: GroupCheck,
};

pub const Process = union(enum) {
    running: struct {
        deadline: Timestamp,
    },
    grace: struct {
        kill_at: Timestamp,
        observed: ?Exit,
    },
    reaping: struct {
        cleanup_deadline: Timestamp,
        observed: ?Exit,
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

    pub const Ask = struct { wanted: usize, poll_first: bool };

    pub fn ask(pipe: Pipe, window: usize) Ask {
        const wanted: usize = switch (pipe) {
            .reading => window,
            .tail => |owed| @intCast(@min(owed, window)),
            .closed => unreachable,
        };
        return .{ .wanted = wanted, .poll_first = !(pipe == .tail and wanted != 0) };
    }
};

pub const Stream = enum(u1) { stdout, stderr };
pub const Pipes = std.enums.EnumArray(Stream, Pipe);

pub const PipeRead = union(enum) {
    empty,
    bytes: u64,
    end,
    failed: CaptureFailure,

    pub fn probed(count: usize, wanted: usize) PipeRead {
        if (count == 0) return .end;
        if (wanted != 0) return .{ .failed = .exhausted };
        return .{ .bytes = count };
    }
};

test "a pipe read asks for a window while reading, only what a tail owes, and polls unless a tail owes bytes" {
    const Row = struct { pipe: Pipe, wanted: usize, poll_first: bool };
    for ([_]Row{
        .{ .pipe = .reading, .wanted = 64, .poll_first = true },
        .{ .pipe = .{ .tail = 10 }, .wanted = 10, .poll_first = false },
        .{ .pipe = .{ .tail = 64 }, .wanted = 64, .poll_first = false },
        .{ .pipe = .{ .tail = 1000 }, .wanted = 64, .poll_first = false },
        .{ .pipe = .{ .tail = 0 }, .wanted = 0, .poll_first = true },
    }) |row| try std.testing.expectEqual(Pipe.Ask{ .wanted = row.wanted, .poll_first = row.poll_first }, row.pipe.ask(64));
}

test "a probe read without budget is end at zero bytes, bytes when nothing was wanted, else an exhausted budget" {
    const Row = struct { count: usize, wanted: usize, read: PipeRead };
    for ([_]Row{
        .{ .count = 0, .wanted = 0, .read = .end },
        .{ .count = 0, .wanted = 64, .read = .end },
        .{ .count = 1, .wanted = 0, .read = .{ .bytes = 1 } },
        .{ .count = 1, .wanted = 64, .read = .{ .failed = .exhausted } },
        .{ .count = 1, .wanted = 1, .read = .{ .failed = .exhausted } },
    }) |row| try std.testing.expectEqual(row.read, PipeRead.probed(row.count, row.wanted));
}

pub const Expiry = struct {
    deadline: Timestamp,
    signal: Signal,
};

pub const Cutoff = struct {
    snapshot: std.enums.EnumSet(Stream),
    unconfirmed: bool,
    reports_cleanup: bool,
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
    leader: struct { term: Term, at: Timestamp, check_group: bool = false },
    grace: Timestamp,
    group_check_asked,
    group_checked: struct { alone: bool, at: Timestamp },
    signal: SignalResult,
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
    signal_failed: bool,
    signal_failure: bool,
    awaits_leader: bool,
    group_check: GroupCheck,
    reapable: bool,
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
        .group_check = groupCheck(self.process),
        .reapable = self.process == .reaping and groupCheck(self.process) == .none,
        .pipes_closed = pipesClosed(self.pipes),
        .retired = self.process == .gone and pipesClosed(self.pipes),
        .capture_incomplete = captureIncomplete(self.pipes),
    };
}

pub fn checkingExit(self: *const Self, now: Timestamp) bool {
    return self.process == .grace and groupCheck(self.process) != .none and !deadline.reached(now, self.process.grace.kill_at);
}

test "only the outstanding exit check inside grace defers a receipt for an unconfirmed group" {
    const now = std.Io.Timestamp.fromNanoseconds(0).withClock(.awake);
    var command = start(now, 60_000);
    try std.testing.expect(!command.checkingExit(now));
    _ = command.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = now, .check_group = true } });
    try std.testing.expect(command.checkingExit(now));
    _ = command.apply(.group_check_asked);
    try std.testing.expect(command.checkingExit(now));
    try std.testing.expect(!command.checkingExit(deadline.after(now, termination_grace_ms)));
    _ = command.apply(.{ .group_checked = .{ .alone = false, .at = now } });
    try std.testing.expect(!command.checkingExit(now));
}

pub fn cutoff(self: *const Self, now: Timestamp) ?Cutoff {
    const expired = switch (self.process) {
        .reaping => |value| groupCheck(self.process) == .none and deadline.reached(now, value.cleanup_deadline),
        .checking_group => |value| deadline.reached(now, value.cleanup_deadline),
        .running, .grace, .gone => false,
    };
    if (self.process != .gone and !expired) return null;
    var snapshot: std.enums.EnumSet(Stream) = .empty;
    for (std.enums.values(Stream)) |stream| {
        if (self.pipes.get(stream) == .reading) snapshot.insert(stream);
    }
    return .{
        .snapshot = snapshot,
        .unconfirmed = expired,
        .reports_cleanup = expired and (self.stop_reason == .timed_out or self.stop_reason == .stopped),
    };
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
    var self = state;
    var outcome: Outcome = .{};
    switch (event) {
        .stop, .deadline, .leader, .grace, .group_check_asked, .group_checked, .reap, .group_absent => nextProcess(&self, &outcome, event),
        .pipe, .begin_tail, .seal_failure => nextPipe(&self, &outcome, event),
        .signal => |result| switch (result) {
            .delivered => {},
            .failed => self.signal_failure = true,
            .group_permission_denied => self.group_permission_denied = true,
        },
    }
    return .{ .state = self, .outcome = outcome };
}

fn nextProcess(self: *Self, outcome: *Outcome, event: Event) void {
    switch (event) {
        .stop => |stop| outcome.signal = stopFor(stop.reason, stop.at, &self.process, &self.stop_reason),
        .deadline => |now| {
            if (self.process == .running and deadline.reached(now, self.process.running.deadline)) {
                const expired = self.process.running.deadline;
                if (self.stop_reason == .none) self.stop_reason = .timed_out;
                outcome.expiry = .{ .deadline = expired, .signal = beginGrace(&self.process, now).? };
            }
        },
        .leader => |leader| {
            std.debug.assert(awaitsLeader(self.process));
            outcome.signal = beginGrace(&self.process, leader.at);
            self.process.grace.observed = .{ .term = leader.term, .check = if (leader.check_group) .owed else .none };
        },
        .grace => |now| {
            if (self.process == .grace and deadline.reached(now, self.process.grace.kill_at)) outcome.signal = endGrace(&self.process, now);
        },
        .group_check_asked => {
            const exit = observedExit(&self.process);
            std.debug.assert(exit.check == .owed);
            exit.check = .asked;
        },
        .group_checked => |checked| {
            const exit = observedExit(&self.process);
            std.debug.assert(exit.check != .none);
            exit.check = .none;
            if (checked.alone and self.process == .grace) outcome.signal = endGrace(&self.process, checked.at);
        },
        .reap => |reap| {
            std.debug.assert(self.process == .reaping and groupCheck(self.process) == .none);
            const reaping = self.process.reaping;
            if (reap.term) |term| {
                self.process = .{ .checking_group = .{
                    .term = if (reaping.observed) |observed| observed.term else term,
                    .cleanup_deadline = deadline.after(reap.at, cleanup_observation_ms),
                } };
                if (reaping.observed) |observed| outcome.status_changed = !std.meta.eql(observed.term, term);
            } else if (deadline.reached(reap.at, reaping.cleanup_deadline)) {
                outcome.cleanup_unconfirmed = true;
            }
        },
        .group_absent => {
            std.debug.assert(self.process == .checking_group);
            const term = self.process.checking_group.term;
            self.process = .{ .gone = term };
        },
        else => unreachable,
    }
}

fn nextPipe(self: *Self, outcome: *Outcome, event: Event) void {
    switch (event) {
        .seal_failure => self.capture_failure = .seal,
        .pipe => |read_event| {
            const pipe = self.pipes.getPtr(read_event.stream);
            switch (pipe.*) {
                .closed => unreachable,
                .reading => switch (read_event.read) {
                    .empty, .bytes => {},
                    .end => pipe.* = .{ .closed = .eof },
                    .failed => |failure| {
                        failPipe(pipe, &self.capture_failure, failure);
                        outcome.signal = stopFor(.capture_failed, read_event.at, &self.process, &self.stop_reason);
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
                    } else failPipe(pipe, &self.capture_failure, .read),
                    .failed => |failure| failPipe(pipe, &self.capture_failure, failure),
                },
            }
        },
        .begin_tail => |tail| {
            const pipe = self.pipes.getPtr(tail.stream);
            std.debug.assert(pipe.* == .reading);
            if (tail.queued) |bytes| {
                pipe.* = .{ .tail = bytes };
            } else {
                pipe.* = .{ .closed = .failed };
                self.capture_failure = .read;
            }
        },
        else => unreachable,
    }
}

fn stopFor(reason: StopReason, now: Timestamp, process: *Process, stop_reason: *StopReason) ?Signal {
    std.debug.assert(reason != .none);
    if (stop_reason.* == .none) stop_reason.* = reason;
    return beginGrace(process, now);
}

fn beginGrace(process: *Process, now: Timestamp) ?Signal {
    if (process.* != .running) return null;
    process.* = .{ .grace = .{
        .kill_at = deadline.after(now, termination_grace_ms),
        .observed = null,
    } };
    return .terminate_group;
}

fn endGrace(process: *Process, now: Timestamp) Signal {
    const grace = process.grace;
    process.* = .{ .reaping = .{
        .cleanup_deadline = deadline.after(now, cleanup_observation_ms),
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
        .running => true,
        .grace => |value| value.observed == null,
        .reaping, .checking_group, .gone => false,
    };
}

fn groupCheck(process: Process) GroupCheck {
    const observed = switch (process) {
        .grace => |value| value.observed,
        .reaping => |value| value.observed,
        .running, .checking_group, .gone => null,
    };
    return if (observed) |exit| exit.check else .none;
}

fn observedExit(process: *Process) *Exit {
    return switch (process.*) {
        .grace => |*value| &value.observed.?,
        .reaping => |*value| &value.observed.?,
        .running, .checking_group, .gone => unreachable,
    };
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
    try std.testing.expect(lifecycle.apply(.{ .deadline = at(131) }).expiry == null);
    try std.testing.expectEqual(Signal.kill_group_and_leader, lifecycle.apply(.{ .grace = at(230) }).signal.?);
    try std.testing.expectEqual(at(5_230).raw.nanoseconds, lifecycle.process.reaping.cleanup_deadline.raw.nanoseconds);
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
    try std.testing.expect(lifecycle.apply(.{ .leader = .{ .term = .{ .signal = 15 }, .at = at(60) } }).signal == null);
    try std.testing.expectEqual(Signal.kill_group, lifecycle.apply(.{ .grace = at(101) }).signal.?);
}

test "capture cutoff waits for group absence or the watchdog of the step under way" {
    const Phase = enum { running, grace, reaping, checking_group, gone };
    const began = std.enums.EnumArray(Phase, u64).init(.{ .running = 0, .grace = 1_000, .reaping = 20_000, .checking_group = 40_000, .gone = 60_000 });
    for (std.enums.values(Phase)) |phase| for ([_]u64{ 4_999, 5_000, 5_001, 60_000 }) |elapsed_ms| {
        var lifecycle = Self.start(at(0), 100_000);
        _ = lifecycle.apply(.{ .pipe = .{ .stream = .stderr, .read = .end, .at = at(0) } });
        if (phase != .running) _ = lifecycle.apply(.{ .stop = .{ .reason = .stopped, .at = at(began.get(.grace)) } });
        if (@backingInt(phase) >= @backingInt(Phase.reaping)) _ = lifecycle.apply(.{ .grace = at(began.get(.reaping)) });
        if (@backingInt(phase) >= @backingInt(Phase.checking_group)) _ = lifecycle.apply(.{ .reap = .{ .term = .{ .exited = 0 }, .at = at(began.get(.checking_group)) } });
        if (phase == .gone) _ = lifecycle.apply(.group_absent);

        const now = at(began.get(phase) + elapsed_ms);
        const watchdog = elapsed_ms >= 5_000 and (phase == .reaping or phase == .checking_group);
        if (phase == .reaping) {
            var reaping = lifecycle;
            try std.testing.expectEqual(watchdog, reaping.apply(.{ .reap = .{ .term = null, .at = now } }).cleanup_unconfirmed);
        }
        const result = lifecycle.cutoff(now);
        if (phase == .gone or watchdog) {
            try std.testing.expectEqual(watchdog, result.?.unconfirmed);
            try std.testing.expect(result.?.snapshot.eql(.initOne(.stdout)));
            _ = lifecycle.apply(.{ .begin_tail = .{ .stream = .stdout, .queued = 2 } });
            try std.testing.expectEqual(@as(usize, 0), lifecycle.cutoff(now).?.snapshot.count());
        } else {
            try std.testing.expect(result == null);
        }
    };
}

test "a group check still unanswered holds the reap watchdog, and its answer lets the reap be judged" {
    for ([_]Setup{ .owed_reaping, .asked_reaping }) |setup| {
        var lifecycle = setUp(setup, .reading);
        try std.testing.expect(lifecycle.cutoff(at(60_000)) == null);
        _ = lifecycle.apply(.{ .group_checked = .{ .alone = true, .at = at(60_000) } });
        try std.testing.expect(lifecycle.cutoff(at(60_000)).?.unconfirmed);
    }
}

test "an unconfirmed cutoff reports its cleanup only for a timeout or a stop" {
    for (std.enums.values(StopReason)) |reason| for ([_]bool{ false, true }) |expired| {
        var lifecycle = Self.start(at(0), 100);
        if (reason == .none) {
            _ = lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = at(0) } });
        } else {
            _ = lifecycle.apply(.{ .stop = .{ .reason = reason, .at = at(0) } });
        }
        _ = lifecycle.apply(.{ .grace = at(termination_grace_ms) });
        const cutoff_at = at(termination_grace_ms + if (expired) cleanup_observation_ms else 0);
        const result = lifecycle.cutoff(cutoff_at);
        if (!expired) {
            try std.testing.expect(result == null);
            continue;
        }
        try std.testing.expect(result.?.unconfirmed);
        try std.testing.expectEqual(reason == .timed_out or reason == .stopped, result.?.reports_cleanup);
    };
    var gone = Self.start(at(0), 100);
    try gone.retire(.{ .exited = 0 }, at(0));
    _ = gone.apply(.{ .stop = .{ .reason = .stopped, .at = at(1) } });
    try std.testing.expect(!gone.cutoff(at(cleanup_observation_ms)).?.reports_cleanup);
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

const Tag = std.meta.Tag(Process);
const Setup = enum { running, grace, observed_grace, owed_grace, asked_grace, reaping, observed_reaping, owed_reaping, asked_reaping, checking_group, gone };
const PipeSetup = enum { reading, tail, tail_empty, closed_eof, closed_incomplete, closed_failed };
const PipeKind = enum { empty, bytes, end, failed, begin_tail };

const Step = union(enum) {
    stop: struct { reason: StopReason, at: u64 },
    deadline: u64,
    leader: struct { term: Term, at: u64 },
    grace: u64,
    group_check_asked,
    group_checked: bool,
    signal: SignalResult,
    reap: struct { term: ?Term, at: u64 },
    group_absent,
    pipe: struct { stream: Stream, read: PipeRead, at: u64 },
    begin_tail: struct { stream: Stream, queued: ?u64 },
    seal_failure,
};
const Kind = std.meta.Tag(Step);

const ExpiryMs = struct { deadline: u64, signal: Signal };

const ProcessRow = struct {
    from: Setup,
    event: Step,
    phase: Tag,
    signal: ?Signal = null,
    expiry: ?ExpiryMs = null,
    stop_reason: StopReason = .none,
    status_changed: bool = false,
    cleanup_unconfirmed: bool = false,
    capture: CaptureFailure = .none,
    stdout: Pipe = .reading,
    gone: ?Term = null,
    check: GroupCheck = .none,
};

const PipeRow = struct { from: PipeSetup, event: Step, stdout: Pipe, capture: CaptureFailure = .none };

const FlagRow = struct {
    event: Step,
    signal_failure: bool = false,
    group_permission_denied: bool = false,
    capture: CaptureFailure = .none,
};

const exited0: Term = .{ .exited = 0 };
const signal9: Term = .{ .signal = 9 };
const failed_pipe: Pipe = .{ .closed = .failed };
const failed_read: Step = stdoutRead(.{ .failed = .read });

fn stdoutRead(read: PipeRead) Step {
    return .{ .pipe = .{ .stream = .stdout, .read = read, .at = 0 } };
}

fn beginTail(queued: ?u64) Step {
    return .{ .begin_tail = .{ .stream = .stdout, .queued = queued } };
}

const process_rows = [_]ProcessRow{
    .{ .from = .running, .event = .{ .stop = .{ .reason = .stopped, .at = 0 } }, .phase = .grace, .signal = .terminate_group, .stop_reason = .stopped },
    .{ .from = .grace, .event = .{ .stop = .{ .reason = .infrastructure_shutdown, .at = 0 } }, .phase = .grace, .stop_reason = .stopped },
    .{ .from = .observed_grace, .event = .{ .stop = .{ .reason = .stopped, .at = 0 } }, .phase = .grace, .stop_reason = .stopped },
    .{ .from = .reaping, .event = .{ .stop = .{ .reason = .infrastructure_shutdown, .at = 0 } }, .phase = .reaping, .stop_reason = .stopped },
    .{ .from = .observed_reaping, .event = .{ .stop = .{ .reason = .infrastructure_shutdown, .at = 0 } }, .phase = .reaping, .stop_reason = .infrastructure_shutdown },
    .{ .from = .checking_group, .event = .{ .stop = .{ .reason = .capture_failed, .at = 0 } }, .phase = .checking_group, .stop_reason = .capture_failed, .gone = exited0 },
    .{ .from = .gone, .event = .{ .stop = .{ .reason = .stopped, .at = 0 } }, .phase = .gone, .stop_reason = .stopped, .gone = exited0 },
    .{ .from = .running, .event = .{ .deadline = 99 }, .phase = .running },
    .{ .from = .running, .event = .{ .deadline = 100 }, .phase = .grace, .expiry = .{ .deadline = 100, .signal = .terminate_group }, .stop_reason = .timed_out },
    .{ .from = .grace, .event = .{ .deadline = 100 }, .phase = .grace, .stop_reason = .stopped },
    .{ .from = .observed_grace, .event = .{ .deadline = 100 }, .phase = .grace },
    .{ .from = .reaping, .event = .{ .deadline = 100 }, .phase = .reaping, .stop_reason = .stopped },
    .{ .from = .observed_reaping, .event = .{ .deadline = 100 }, .phase = .reaping },
    .{ .from = .checking_group, .event = .{ .deadline = 100 }, .phase = .checking_group, .gone = exited0 },
    .{ .from = .gone, .event = .{ .deadline = 100 }, .phase = .gone, .gone = exited0 },
    .{ .from = .running, .event = .{ .leader = .{ .term = exited0, .at = 0 } }, .phase = .grace, .signal = .terminate_group },
    .{ .from = .grace, .event = .{ .leader = .{ .term = signal9, .at = 0 } }, .phase = .grace, .stop_reason = .stopped },
    .{ .from = .grace, .event = .{ .grace = 99 }, .phase = .grace, .stop_reason = .stopped },
    .{ .from = .grace, .event = .{ .grace = 100 }, .phase = .reaping, .signal = .kill_group_and_leader, .stop_reason = .stopped },
    .{ .from = .observed_grace, .event = .{ .grace = 100 }, .phase = .reaping, .signal = .kill_group },
    .{ .from = .running, .event = .{ .grace = 100 }, .phase = .running },
    .{ .from = .reaping, .event = .{ .grace = 100 }, .phase = .reaping, .stop_reason = .stopped },
    .{ .from = .observed_reaping, .event = .{ .grace = 100 }, .phase = .reaping },
    .{ .from = .checking_group, .event = .{ .grace = 100 }, .phase = .checking_group, .gone = exited0 },
    .{ .from = .gone, .event = .{ .grace = 100 }, .phase = .gone, .gone = exited0 },
    .{ .from = .owed_grace, .event = .{ .stop = .{ .reason = .stopped, .at = 0 } }, .phase = .grace, .stop_reason = .stopped, .check = .owed },
    .{ .from = .owed_grace, .event = .{ .deadline = 100 }, .phase = .grace, .check = .owed },
    .{ .from = .owed_grace, .event = .{ .grace = 100 }, .phase = .reaping, .signal = .kill_group, .check = .owed },
    .{ .from = .owed_grace, .event = .group_check_asked, .phase = .grace, .check = .asked },
    .{ .from = .owed_grace, .event = .{ .group_checked = true }, .phase = .reaping, .signal = .kill_group },
    .{ .from = .owed_grace, .event = .{ .group_checked = false }, .phase = .grace },
    .{ .from = .asked_grace, .event = .{ .stop = .{ .reason = .stopped, .at = 0 } }, .phase = .grace, .stop_reason = .stopped, .check = .asked },
    .{ .from = .asked_grace, .event = .{ .deadline = 100 }, .phase = .grace, .check = .asked },
    .{ .from = .asked_grace, .event = .{ .grace = 100 }, .phase = .reaping, .signal = .kill_group, .check = .asked },
    .{ .from = .asked_grace, .event = .{ .group_checked = true }, .phase = .reaping, .signal = .kill_group },
    .{ .from = .asked_grace, .event = .{ .group_checked = false }, .phase = .grace },
    .{ .from = .owed_reaping, .event = .{ .stop = .{ .reason = .infrastructure_shutdown, .at = 0 } }, .phase = .reaping, .stop_reason = .infrastructure_shutdown, .check = .owed },
    .{ .from = .owed_reaping, .event = .{ .deadline = 100 }, .phase = .reaping, .check = .owed },
    .{ .from = .owed_reaping, .event = .{ .grace = 100 }, .phase = .reaping, .check = .owed },
    .{ .from = .owed_reaping, .event = .group_check_asked, .phase = .reaping, .check = .asked },
    .{ .from = .owed_reaping, .event = .{ .group_checked = true }, .phase = .reaping },
    .{ .from = .owed_reaping, .event = .{ .group_checked = false }, .phase = .reaping },
    .{ .from = .asked_reaping, .event = .{ .stop = .{ .reason = .infrastructure_shutdown, .at = 0 } }, .phase = .reaping, .stop_reason = .infrastructure_shutdown, .check = .asked },
    .{ .from = .asked_reaping, .event = .{ .deadline = 100 }, .phase = .reaping, .check = .asked },
    .{ .from = .asked_reaping, .event = .{ .grace = 100 }, .phase = .reaping, .check = .asked },
    .{ .from = .asked_reaping, .event = .{ .group_checked = true }, .phase = .reaping },
    .{ .from = .asked_reaping, .event = .{ .group_checked = false }, .phase = .reaping },
    .{ .from = .reaping, .event = .{ .reap = .{ .term = null, .at = 5099 } }, .phase = .reaping, .stop_reason = .stopped },
    .{ .from = .reaping, .event = .{ .reap = .{ .term = null, .at = 5100 } }, .phase = .reaping, .stop_reason = .stopped, .cleanup_unconfirmed = true },
    .{ .from = .reaping, .event = .{ .reap = .{ .term = exited0, .at = 0 } }, .phase = .checking_group, .stop_reason = .stopped, .gone = exited0 },
    .{ .from = .observed_reaping, .event = .{ .reap = .{ .term = exited0, .at = 0 } }, .phase = .checking_group, .gone = exited0 },
    .{ .from = .observed_reaping, .event = .{ .reap = .{ .term = signal9, .at = 0 } }, .phase = .checking_group, .status_changed = true, .gone = exited0 },
    .{ .from = .observed_reaping, .event = .{ .reap = .{ .term = null, .at = 4999 } }, .phase = .reaping },
    .{ .from = .observed_reaping, .event = .{ .reap = .{ .term = null, .at = 5000 } }, .phase = .reaping, .cleanup_unconfirmed = true },
    .{ .from = .checking_group, .event = .group_absent, .phase = .gone, .gone = exited0 },
};

const cross_rows = [_]ProcessRow{
    .{ .from = .running, .event = failed_read, .phase = .grace, .signal = .terminate_group, .stop_reason = .capture_failed, .capture = .read, .stdout = failed_pipe },
    .{ .from = .grace, .event = failed_read, .phase = .grace, .stop_reason = .stopped, .capture = .read, .stdout = failed_pipe },
    .{ .from = .observed_grace, .event = failed_read, .phase = .grace, .stop_reason = .capture_failed, .capture = .read, .stdout = failed_pipe },
    .{ .from = .owed_grace, .event = failed_read, .phase = .grace, .stop_reason = .capture_failed, .capture = .read, .stdout = failed_pipe, .check = .owed },
    .{ .from = .asked_grace, .event = failed_read, .phase = .grace, .stop_reason = .capture_failed, .capture = .read, .stdout = failed_pipe, .check = .asked },
    .{ .from = .owed_reaping, .event = failed_read, .phase = .reaping, .stop_reason = .capture_failed, .capture = .read, .stdout = failed_pipe, .check = .owed },
    .{ .from = .asked_reaping, .event = failed_read, .phase = .reaping, .stop_reason = .capture_failed, .capture = .read, .stdout = failed_pipe, .check = .asked },
    .{ .from = .reaping, .event = failed_read, .phase = .reaping, .stop_reason = .stopped, .capture = .read, .stdout = failed_pipe },
    .{ .from = .observed_reaping, .event = failed_read, .phase = .reaping, .stop_reason = .capture_failed, .capture = .read, .stdout = failed_pipe },
    .{ .from = .checking_group, .event = failed_read, .phase = .checking_group, .stop_reason = .capture_failed, .capture = .read, .stdout = failed_pipe, .gone = exited0 },
    .{ .from = .gone, .event = failed_read, .phase = .gone, .stop_reason = .capture_failed, .capture = .read, .stdout = failed_pipe, .gone = exited0 },
};

const pipe_rows = [_]PipeRow{
    .{ .from = .reading, .event = stdoutRead(.empty), .stdout = .reading },
    .{ .from = .reading, .event = stdoutRead(.{ .bytes = 2 }), .stdout = .reading },
    .{ .from = .reading, .event = stdoutRead(.end), .stdout = .{ .closed = .eof } },
    .{ .from = .reading, .event = beginTail(3), .stdout = .{ .tail = 3 } },
    .{ .from = .reading, .event = beginTail(null), .stdout = failed_pipe, .capture = .read },
    .{ .from = .tail, .event = stdoutRead(.empty), .stdout = .{ .tail = 3 } },
    .{ .from = .tail, .event = stdoutRead(.{ .bytes = 1 }), .stdout = .{ .tail = 2 } },
    .{ .from = .tail, .event = stdoutRead(.{ .bytes = 3 }), .stdout = .{ .tail = 0 } },
    .{ .from = .tail, .event = stdoutRead(.end), .stdout = failed_pipe, .capture = .read },
    .{ .from = .tail, .event = stdoutRead(.{ .failed = .write }), .stdout = failed_pipe, .capture = .write },
    .{ .from = .tail_empty, .event = stdoutRead(.empty), .stdout = .{ .closed = .incomplete } },
    .{ .from = .tail_empty, .event = stdoutRead(.{ .bytes = 1 }), .stdout = .{ .closed = .incomplete } },
    .{ .from = .tail_empty, .event = stdoutRead(.end), .stdout = .{ .closed = .eof } },
    .{ .from = .tail_empty, .event = stdoutRead(.{ .failed = .read }), .stdout = failed_pipe, .capture = .read },
};

const flag_rows = [_]FlagRow{
    .{ .event = .{ .signal = .delivered } },
    .{ .event = .{ .signal = .failed }, .signal_failure = true },
    .{ .event = .{ .signal = .group_permission_denied }, .group_permission_denied = true },
    .{ .event = .seal_failure, .capture = .seal },
};

const process_exclusions = [_]struct { kind: Kind, from: []const Setup }{
    .{ .kind = .leader, .from = &.{ .observed_grace, .owed_grace, .asked_grace, .reaping, .observed_reaping, .owed_reaping, .asked_reaping, .checking_group, .gone } },
    .{ .kind = .group_check_asked, .from = &.{ .running, .grace, .observed_grace, .asked_grace, .reaping, .observed_reaping, .asked_reaping, .checking_group, .gone } },
    .{ .kind = .group_checked, .from = &.{ .running, .grace, .observed_grace, .reaping, .observed_reaping, .checking_group, .gone } },
    .{ .kind = .reap, .from = &.{ .running, .grace, .observed_grace, .owed_grace, .asked_grace, .owed_reaping, .asked_reaping, .checking_group, .gone } },
    .{ .kind = .group_absent, .from = &.{ .running, .grace, .observed_grace, .owed_grace, .asked_grace, .reaping, .observed_reaping, .owed_reaping, .asked_reaping, .gone } },
};

const pipe_exclusions = [_]struct { kind: PipeKind, from: []const PipeSetup }{
    .{ .kind = .empty, .from = &.{ .closed_eof, .closed_incomplete, .closed_failed } },
    .{ .kind = .bytes, .from = &.{ .closed_eof, .closed_incomplete, .closed_failed } },
    .{ .kind = .end, .from = &.{ .closed_eof, .closed_incomplete, .closed_failed } },
    .{ .kind = .failed, .from = &.{ .closed_eof, .closed_incomplete, .closed_failed } },
    .{ .kind = .begin_tail, .from = &.{ .tail, .tail_empty, .closed_eof, .closed_incomplete, .closed_failed } },
};

fn processAllowed(seen: View, kind: Kind) bool {
    return switch (kind) {
        .stop, .deadline, .grace => true,
        .leader => seen.awaits_leader,
        .group_check_asked => seen.group_check == .owed,
        .group_checked => seen.group_check != .none,
        .reap => seen.reapable,
        .group_absent => seen.phase == .checking_group,
        .pipe, .begin_tail, .signal, .seal_failure => unreachable,
    };
}

fn pipeAllowed(pipe: Pipe, kind: PipeKind) bool {
    return switch (kind) {
        .begin_tail => std.meta.activeTag(pipe) == .reading,
        .empty, .bytes, .end, .failed => std.meta.activeTag(pipe) != .closed,
    };
}

fn pipeKind(step: Step) PipeKind {
    return switch (step) {
        .pipe => |p| switch (p.read) {
            .empty => .empty,
            .bytes => .bytes,
            .end => .end,
            .failed => .failed,
        },
        .begin_tail => .begin_tail,
        else => unreachable,
    };
}

fn hasProcessRow(setup: Setup, kind: Kind) bool {
    for (process_rows) |row| if (row.from == setup and std.meta.activeTag(row.event) == kind) return true;
    return false;
}

fn hasCrossRow(setup: Setup) bool {
    for (cross_rows) |row| if (row.from == setup) return true;
    return false;
}

fn crossCoversEverySetup() bool {
    for (std.meta.tags(Setup)) |setup| if (!hasCrossRow(setup)) return false;
    return true;
}

fn hasPipeRow(from: PipeSetup, kind: PipeKind) bool {
    for (pipe_rows) |row| if (row.from == from and pipeKind(row.event) == kind) return true;
    return false;
}

fn hasFlagRow(event: Step) bool {
    for (flag_rows) |row| if (std.meta.eql(row.event, event)) return true;
    return false;
}

fn processExcluded(setup: Setup, kind: Kind) bool {
    for (process_exclusions) |entry| {
        if (entry.kind == kind and std.mem.indexOfScalar(Setup, entry.from, setup) != null) return true;
    }
    return false;
}

fn pipeExcluded(from: PipeSetup, kind: PipeKind) bool {
    for (pipe_exclusions) |entry| {
        if (entry.kind == kind and std.mem.indexOfScalar(PipeSetup, entry.from, from) != null) return true;
    }
    return false;
}

fn toEvent(step: Step) Event {
    return switch (step) {
        .stop => |s| .{ .stop = .{ .reason = s.reason, .at = at(s.at) } },
        .deadline => |ms| .{ .deadline = at(ms) },
        .leader => |l| .{ .leader = .{ .term = l.term, .at = at(l.at) } },
        .grace => |ms| .{ .grace = at(ms) },
        .group_check_asked => .group_check_asked,
        .group_checked => |alone| .{ .group_checked = .{ .alone = alone, .at = at(0) } },
        .signal => |result| .{ .signal = result },
        .reap => |r| .{ .reap = .{ .term = r.term, .at = at(r.at) } },
        .group_absent => .group_absent,
        .pipe => |p| .{ .pipe = .{ .stream = p.stream, .read = p.read, .at = at(p.at) } },
        .begin_tail => |b| .{ .begin_tail = .{ .stream = b.stream, .queued = b.queued } },
        .seal_failure => .seal_failure,
    };
}

fn setUp(setup: Setup, pipe: PipeSetup) Self {
    var lifecycle = Self.start(at(0), 100);
    switch (setup) {
        .running => {},
        .grace => _ = lifecycle.apply(.{ .stop = .{ .reason = .stopped, .at = at(0) } }),
        .observed_grace => _ = lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = at(0) } }),
        .owed_grace => _ = lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = at(0), .check_group = true } }),
        .asked_grace => {
            _ = lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = at(0), .check_group = true } });
            _ = lifecycle.apply(.group_check_asked);
        },
        .reaping => {
            _ = lifecycle.apply(.{ .stop = .{ .reason = .stopped, .at = at(0) } });
            _ = lifecycle.apply(.{ .grace = at(100) });
        },
        .observed_reaping => onlyLeader(&lifecycle),
        .owed_reaping => {
            _ = lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = at(0), .check_group = true } });
            _ = lifecycle.apply(.{ .grace = at(100) });
        },
        .asked_reaping => {
            _ = lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = at(0), .check_group = true } });
            _ = lifecycle.apply(.group_check_asked);
            _ = lifecycle.apply(.{ .grace = at(100) });
        },
        .checking_group => {
            onlyLeader(&lifecycle);
            _ = lifecycle.apply(.{ .reap = .{ .term = .{ .exited = 0 }, .at = at(0) } });
        },
        .gone => {
            onlyLeader(&lifecycle);
            _ = lifecycle.apply(.{ .reap = .{ .term = .{ .exited = 0 }, .at = at(0) } });
            _ = lifecycle.apply(.group_absent);
        },
    }
    switch (pipe) {
        .reading => {},
        .tail => _ = lifecycle.apply(toEvent(beginTail(3))),
        .tail_empty => _ = lifecycle.apply(toEvent(beginTail(0))),
        .closed_eof => _ = lifecycle.apply(toEvent(stdoutRead(.end))),
        .closed_incomplete => {
            _ = lifecycle.apply(toEvent(beginTail(0)));
            _ = lifecycle.apply(toEvent(stdoutRead(.empty)));
        },
        .closed_failed => _ = lifecycle.apply(toEvent(beginTail(null))),
    }
    _ = lifecycle.apply(.{ .pipe = .{ .stream = .stderr, .read = .end, .at = at(0) } });
    return lifecycle;
}

fn onlyLeader(lifecycle: *Self) void {
    _ = lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = at(0), .check_group = true } });
    _ = lifecycle.apply(.{ .group_checked = .{ .alone = true, .at = at(0) } });
}

fn checkProcess(row: ProcessRow) !void {
    var lifecycle = setUp(row.from, .reading);
    const outcome = lifecycle.apply(toEvent(row.event));
    const seen = lifecycle.view();
    try std.testing.expectEqual(row.phase, seen.phase);
    try std.testing.expectEqual(row.stop_reason, seen.stop_reason);
    try std.testing.expectEqual(row.capture, seen.capture_failure);
    try std.testing.expect(std.meta.eql(row.stdout, seen.pipes.get(.stdout)));
    try std.testing.expect(std.meta.eql(row.signal, outcome.signal));
    try std.testing.expectEqual(row.status_changed, outcome.status_changed);
    try std.testing.expectEqual(row.cleanup_unconfirmed, outcome.cleanup_unconfirmed);
    try std.testing.expectEqual(row.check, seen.group_check);
    try std.testing.expectEqual(seen.phase == .reaping and row.check == .none, seen.reapable);
    if (row.expiry) |want| {
        const got = outcome.expiry orelse return error.ExpectedExpiry;
        try std.testing.expect(std.meta.eql(got.deadline, at(want.deadline)));
        try std.testing.expectEqual(want.signal, got.signal);
    } else {
        try std.testing.expect(outcome.expiry == null);
    }
    if (seen.phase == .checking_group) _ = lifecycle.apply(.group_absent);
    try std.testing.expect(std.meta.eql(row.gone, lifecycle.view().gone));
}

fn checkPipe(row: PipeRow) !void {
    var lifecycle = setUp(.running, row.from);
    const outcome = lifecycle.apply(toEvent(row.event));
    const seen = lifecycle.view();
    try std.testing.expect(std.meta.eql(row.stdout, seen.pipes.get(.stdout)));
    try std.testing.expectEqual(row.capture, seen.capture_failure);
    try std.testing.expectEqual(Tag.running, seen.phase);
    try std.testing.expectEqual(StopReason.none, seen.stop_reason);
    try std.testing.expect(outcome.signal == null);
}

fn checkFlag(row: FlagRow) !void {
    var lifecycle = setUp(.running, .reading);
    _ = lifecycle.apply(toEvent(row.event));
    const seen = lifecycle.view();
    try std.testing.expectEqual(row.signal_failure, seen.signal_failure);
    try std.testing.expectEqual(row.signal_failure or row.group_permission_denied, seen.signal_failed);
    try std.testing.expectEqual(row.capture, seen.capture_failure);
}

test "EXR-115 process rows: each process state takes each process event to its row" {
    for (process_rows) |row| try checkProcess(row);
}

test "EXR-115 cross rows: a failed read on a reading pipe stops every process state" {
    for (cross_rows) |row| try checkProcess(row);
}

test "EXR-115 pipe rows: each pipe state takes each read and begin_tail to its row" {
    for (pipe_rows) |row| try checkPipe(row);
}

test "EXR-115 flag rows: each signal result and seal failure sets its flag" {
    for (flag_rows) |row| try checkFlag(row);
}

test "EXR-115 coverage: every state and event pair is a row or a listed precondition" {
    for (std.meta.tags(Setup)) |setup| for (std.meta.tags(Kind)) |kind| switch (kind) {
        .stop, .deadline, .leader, .grace, .group_check_asked, .group_checked, .reap, .group_absent => {
            var lifecycle = setUp(setup, .reading);
            const allowed = processAllowed(lifecycle.view(), kind);
            try std.testing.expectEqual(allowed, hasProcessRow(setup, kind));
            try std.testing.expectEqual(!allowed, processExcluded(setup, kind));
        },
        .pipe, .begin_tail, .signal, .seal_failure => {},
    };
    for (std.meta.tags(PipeSetup)) |from| for (std.meta.tags(PipeKind)) |kind| {
        var lifecycle = setUp(.running, from);
        const allowed = pipeAllowed(lifecycle.view().pipes.get(.stdout), kind);
        const covered = if (from == .reading and kind == .failed) crossCoversEverySetup() else hasPipeRow(from, kind);
        try std.testing.expectEqual(allowed, covered);
        try std.testing.expectEqual(!allowed, pipeExcluded(from, kind));
    };
    for (std.meta.tags(SignalResult)) |result| try std.testing.expect(hasFlagRow(.{ .signal = result }));
    try std.testing.expect(hasFlagRow(.seal_failure));
}
