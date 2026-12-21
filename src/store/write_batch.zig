const std = @import("std");

pub const Phase = enum(u8) { none, ready, first, open, saved, lost };
pub const Open = struct {
    savepoint: bool,
    outlived: bool,
};
pub const State = union(Phase) { none, ready, first, open: Open, saved, lost };
pub const Control = enum { begin, commit, rollback, savepoint, release, rollback_to };
pub const Step = struct {
    before: State,
    control: ?Control,
    then: State,
    failed: State,
    verify_identities: bool = false,
    reset_identities: bool = false,
};
pub fn outlived(s: State) bool {
    return switch (s) {
        .open => |o| o.outlived,
        else => false,
    };
}
pub fn confirmed(s: State) bool {
    return switch (s) {
        .none, .ready, .saved => true,
        .first, .open, .lost => false,
    };
}
fn opened(o: Open) State {
    return .{ .open = .{ .savepoint = false, .outlived = o.outlived } };
}
pub const StartDecision = enum { start, continue_open, assertion };
pub fn startDecision(s: State) StartDecision {
    return switch (s) {
        .none => .start,
        .open => |o| if (o.outlived and !o.savepoint) .continue_open else .assertion,
        .ready, .first, .saved, .lost => .assertion,
    };
}
pub fn start(s: State) Step {
    std.debug.assert(s == .none);
    return .{ .before = s, .control = null, .then = .ready, .failed = s };
}
pub const BeginDecision = union(enum) { step: Step, savepoint_open: Step, unreachable_phase };
pub fn beginDecision(s: State) BeginDecision {
    return switch (s) {
        .none => .{ .step = .{ .before = s, .control = .begin, .then = s, .failed = s, .verify_identities = true } },
        .ready => .{ .step = .{ .before = s, .control = .begin, .then = .first, .failed = s, .verify_identities = true } },
        .open => |o| blk: {
            const step: Step = .{ .before = s, .control = .savepoint, .then = .{ .open = .{ .savepoint = true, .outlived = o.outlived } }, .failed = s };
            break :blk if (o.savepoint) .{ .savepoint_open = step } else .{ .step = step };
        },
        .first, .saved, .lost => .unreachable_phase,
    };
}
pub fn begin(s: State) Step {
    return switch (beginDecision(s)) {
        .step => |step| step,
        .savepoint_open, .unreachable_phase => unreachable,
    };
}
pub const CommitDecision = union(enum) { step: Step, unreachable_phase };
pub fn commitNeedsTransaction(s: State) bool {
    return s == .first;
}
pub fn commitDecision(s: State, in_transaction: bool) CommitDecision {
    return switch (s) {
        .first => .{ .step = .{ .before = s, .control = null, .then = if (in_transaction) .{ .open = .{ .savepoint = false, .outlived = false } } else .saved, .failed = s } },
        .open => |o| .{ .step = .{ .before = s, .control = .release, .then = opened(o), .failed = s } },
        .none => .{ .step = .{ .before = s, .control = .commit, .then = s, .failed = s, .reset_identities = true } },
        .ready, .saved, .lost => .unreachable_phase,
    };
}
pub fn commit(s: State, in_transaction: bool) Step {
    return switch (commitDecision(s, in_transaction)) {
        .step => |step| step,
        .unreachable_phase => unreachable,
    };
}
pub const RollbackPreparation = struct { before: State, probe_transaction: bool };
pub fn prepareRollback(s: State) RollbackPreparation {
    return .{ .before = switch (s) {
        .open => |o| opened(o),
        else => s,
    }, .probe_transaction = s != .lost };
}
pub const Rollback = struct {
    before: State,
    controls: [2]?Control,
    must_leave_transaction: bool,
    reload_identities: bool,
    ok: State,
    failed: State,
    rejected: bool,
    reset_second: bool,
};
pub fn rollback(s: State, in_transaction: bool) Rollback {
    const before = prepareRollback(s).before;
    switch (s) {
        .lost => return .{ .before = before, .controls = .{ null, null }, .must_leave_transaction = false, .reload_identities = false, .ok = s, .failed = s, .rejected = true, .reset_second = false },
        .open => |o| return if (!in_transaction)
            .{ .before = before, .controls = .{ null, null }, .must_leave_transaction = false, .reload_identities = false, .ok = .lost, .failed = .lost, .rejected = true, .reset_second = false }
        else
            .{
                .before = before,
                .controls = if (o.savepoint) .{ .rollback_to, .release } else .{ null, null },
                .must_leave_transaction = false,
                .reload_identities = true,
                .ok = opened(o),
                .failed = .lost,
                .rejected = false,
                .reset_second = false,
            },
        .none, .ready, .first, .saved => return .{
            .before = s,
            .controls = .{ if (in_transaction) .rollback else null, null },
            .must_leave_transaction = in_transaction,
            .reload_identities = true,
            .ok = if (s == .first) .ready else s,
            .failed = if (s == .first) .lost else s,
            .rejected = false,
            .reset_second = true,
        },
    }
}
pub const Finish = enum { nothing, commit, hold, rollback_failed };
pub const FinishPlan = struct { before: State, result: Finish, then: State, failed: State };
pub const FinishDecision = union(enum) { result: FinishPlan, unreachable_phase };
pub fn finishDecision(s: State, offer: ?Group) FinishDecision {
    const result: Finish = switch (s) {
        .ready, .saved => .nothing,
        .open => |o| if (o.savepoint) return .unreachable_phase else if (offer != null and holds(s, offer.?)) .hold else .commit,
        .lost => .rollback_failed,
        .none, .first => return .unreachable_phase,
    };
    const after: State = if (result == .hold) .{ .open = .{ .savepoint = false, .outlived = true } } else .none;
    return .{ .result = .{ .before = s, .result = result, .then = after, .failed = after } };
}
pub fn finish(s: State, offer: ?Group) FinishPlan {
    return switch (finishDecision(s, offer)) {
        .result => |result| result,
        .unreachable_phase => unreachable,
    };
}
pub fn executeStep(host: anytype, step: Step) @TypeOf(host.control(.begin)) {
    if (step.verify_identities) host.verifyIdentities();
    host.apply(step.before);
    if (step.control) |control| host.control(control) catch |err| {
        host.apply(step.failed);
        return err;
    };
    host.apply(step.then);
    if (step.reset_identities) host.resetIdentities();
}
pub fn executeStart(host: anytype, s: State) @TypeOf(host.control(.begin)) {
    try executeStep(host, start(s));
}
pub fn executeBegin(host: anytype, s: State) @TypeOf(host.control(.begin)) {
    try executeStep(host, begin(s));
}
pub fn executeCommit(host: anytype, s: State) @TypeOf(host.control(.begin)) {
    const in_transaction = if (commitNeedsTransaction(s)) host.inTransaction() else false;
    try executeStep(host, commit(s, in_transaction));
}
pub const Undo = struct {
    plan: Rollback,
    fault: bool,
    phase: enum { first, control, reload } = .first,

    pub fn start(host: anytype, s: State, fault: bool) Undo {
        const prep = prepareRollback(s);
        host.apply(prep.before);
        const in_transaction = prep.probe_transaction and host.inTransaction();
        return .{ .plan = rollback(s, in_transaction), .fault = fault };
    }

    pub fn advance(undo: *Undo, host: anytype) error{CanonicalRollbackFailed}!bool {
        const plan = undo.plan;
        errdefer host.apply(plan.failed);
        if (plan.rejected) return error.CanonicalRollbackFailed;
        if (undo.phase == .first) {
            if (plan.controls[0]) |control| {
                if (undo.fault) return error.CanonicalRollbackFailed;
                if (host.sendRollback(control) catch return error.CanonicalRollbackFailed) {
                    undo.phase = .control;
                    return true;
                }
            }
        } else if (undo.phase == .control) host.receiveRollback(plan.controls[0].?) catch return error.CanonicalRollbackFailed;
        if (undo.phase != .reload) {
            if (plan.controls[1]) |control| host.control(control) catch return error.CanonicalRollbackFailed;
            if (plan.must_leave_transaction and host.inTransaction()) return error.CanonicalRollbackFailed;
            if (plan.reset_second) host.resetSecond();
            if (plan.reload_identities and (host.sendReload() catch return error.CanonicalRollbackFailed)) {
                undo.phase = .reload;
                return true;
            }
        }
        if (plan.reload_identities) host.receiveReload() catch return error.CanonicalRollbackFailed;
        host.apply(plan.ok);
        return false;
    }
};

fn executeRollback(host: anytype, s: State, fault: bool) error{CanonicalRollbackFailed}!void {
    var undo = Undo.start(host, s, fault);
    while (try undo.advance(host)) host.awaitAnswer();
}
/// First half of `executeFinish`. A closing set calls it on every lane before
/// any COMMIT is sent, so the COMMITs can be waited on together.
pub fn beginFinish(host: anytype, plan: FinishPlan) void {
    if (plan.result == .hold) return;
    host.apply(plan.before);
}

/// Second half of `executeFinish`: `outcome` is what the COMMIT returned and is
/// read only for a `.commit` plan.
pub fn endFinish(host: anytype, plan: FinishPlan, outcome: anyerror!void) bool {
    if (plan.result == .hold) {
        host.apply(plan.then);
        return true;
    }
    defer host.apply(plan.then);
    switch (plan.result) {
        .nothing => {},
        .hold => unreachable,
        .commit => outcome catch |err| {
            host.finishFailure(err);
            return false;
        },
        .rollback_failed => {
            host.finishFailure(error.CanonicalRollbackFailed);
            return false;
        },
    }
    host.announce();
    return true;
}

pub fn executeFinish(host: anytype, plan: FinishPlan) bool {
    beginFinish(host, plan);
    const outcome: anyerror!void = if (plan.result == .commit) host.finishCommit() else {};
    return endFinish(host, plan, outcome);
}
pub fn closed(s: State) bool {
    return s == .saved;
}
pub fn admits(s: State) bool {
    return s != .lost;
}
pub const Group = struct {
    batches: bool,
    observed: bool,
    foreign_waiting: bool,
    fenced: bool,
    bytes: u64,
    announcements: u8,
    alone: bool = false,
};
pub const group_bytes_cap: u64 = 4 * 1024 * 1024;
pub const CommitCause = enum(u8) {
    standalone,
    unbatched,
    fenced,
    observed_write,
    waiting_writer,
    alone,
    announcement,
    byte_cap,
    queue_observation,
    settle,
    action_handoff,
    model_handoff,
    pass_idle,
    explicit_close,
    retry,
    pass_cap,
    pass_ending,
    pass_redo,
};

pub fn barrier(g: Group) ?CommitCause {
    if (!g.batches) return .unbatched;
    if (g.fenced) return .fenced;
    if (g.observed) return .observed_write;
    if (g.foreign_waiting) return .waiting_writer;
    if (g.alone) return .alone;
    if (g.announcements != 0) return .announcement;
    if (g.bytes >= group_bytes_cap) return .byte_cap;
    return null;
}
pub fn maybeCommitsWithWrites(s: State, engine_armed: bool) bool {
    return engine_armed and s == .first;
}
pub fn commitsWithWrites(s: State, engine_armed: bool, g: Group) bool {
    return maybeCommitsWithWrites(s, engine_armed) and !g.foreign_waiting and barrier(g) != null;
}
pub fn holds(s: State, g: Group) bool {
    return switch (s) {
        .open => |o| !o.savepoint and barrier(g) == null,
        else => false,
    };
}
pub fn carriesSurvey(commits: bool, batches: bool, queued: usize) bool {
    return commits or (batches and queued != 0);
}

test "a message carries the survey with its COMMIT, or after held writes on a batching engine" {
    try std.testing.expect(carriesSurvey(true, false, 0));
    try std.testing.expect(carriesSurvey(true, true, 3));
    try std.testing.expect(carriesSurvey(false, true, 1));
    try std.testing.expect(!carriesSurvey(false, true, 0));
    try std.testing.expect(!carriesSurvey(false, false, 4));
}

pub fn defersAnnouncement(s: State) bool {
    return s != .none;
}

const TestFailure = enum { none, injected, control1, control2, postcheck, reload };
const TestEvent = enum { apply, verify, control, probe, reset_second, reset_identities, reload, finish_failure, announce };
const TestHost = struct {
    state: State,
    events: [16]?TestEvent = @splat(null),
    event_count: usize = 0,
    before: ?State = null,
    controls: [2]?Control = .{ null, null },
    control_states: [2]?State = .{ null, null },
    probe_states: [2]?State = .{ null, null },
    control_count: usize = 0,
    reload_called: bool = false,
    reload_state: ?State = null,
    resets_at_reload: usize = 0,
    failure: TestFailure = .none,
    transaction: bool = false,
    probes: usize = 0,
    resets: usize = 0,
    announcements: usize = 0,
    finish_failures: usize = 0,
    announce_state: ?State = null,
    failure_state: ?State = null,
    announce_changes_to: ?State = null,
    failure_changes_to: ?State = null,
    verified: usize = 0,
    identities_reset: usize = 0,
    fn note(self: *@This(), event: TestEvent) void {
        self.events[self.event_count] = event;
        self.event_count += 1;
    }
    fn apply(self: *@This(), state: State) void {
        self.note(.apply);
        self.state = state;
        if (self.before == null) self.before = self.state;
    }
    fn control(self: *@This(), value: Control) error{Injected}!void {
        self.note(.control);
        self.controls[self.control_count] = value;
        self.control_states[self.control_count] = self.state;
        self.control_count += 1;
        if ((self.control_count == 1 and self.failure == .control1) or (self.control_count == 2 and self.failure == .control2)) return error.Injected;
    }
    fn inTransaction(self: *@This()) bool {
        self.note(.probe);
        self.probe_states[self.probes] = self.state;
        self.probes += 1;
        return if (self.probes == 1) self.transaction else self.failure == .postcheck;
    }
    fn verifyIdentities(self: *@This()) void {
        self.note(.verify);
        std.debug.assert(self.before == null);
        self.verified += 1;
    }
    fn resetIdentities(self: *@This()) void {
        self.note(.reset_identities);
        std.debug.assert(self.before != null);
        self.identities_reset += 1;
    }
    fn resetSecond(self: *@This()) void {
        self.note(.reset_second);
        self.resets += 1;
    }
    fn sendRollback(self: *@This(), value: Control) error{Injected}!bool {
        try self.control(value);
        return true;
    }
    fn receiveRollback(_: *@This(), _: Control) error{Injected}!void {}
    fn awaitAnswer(_: *@This()) void {}
    fn sendReload(_: *@This()) error{Injected}!bool {
        return true;
    }
    fn receiveReload(self: *@This()) error{Injected}!void {
        self.note(.reload);
        self.reload_called = true;
        self.reload_state = self.state;
        self.resets_at_reload = self.resets;
        if (self.failure == .reload) return error.Injected;
    }
    fn finishCommit(self: *@This()) error{Injected}!void {
        try self.control(.commit);
    }
    fn finishFailure(self: *@This(), _: anyerror) void {
        self.note(.finish_failure);
        self.finish_failures += 1;
        self.failure_state = self.state;
        if (self.failure_changes_to) |state| self.state = state;
    }
    fn announce(self: *@This()) void {
        self.note(.announce);
        self.announcements += 1;
        self.announce_state = self.state;
        if (self.announce_changes_to) |state| self.state = state;
    }
};
const all_states = [_]State{
    .none,
    .ready,
    .first,
    .{ .open = .{ .savepoint = false, .outlived = false } },
    .{ .open = .{ .savepoint = true, .outlived = false } },
    .{ .open = .{ .savepoint = false, .outlived = true } },
    .{ .open = .{ .savepoint = true, .outlived = true } },
    .saved,
    .lost,
};
fn savepointOf(s: State) bool {
    return switch (s) {
        .open => |o| o.savepoint,
        else => false,
    };
}

test "SH-93 a batch's writes share one transaction and a lost rollback loses the batch" {
    const Event = enum { start, begin, commit, rollback, finish };
    const Failure = TestFailure;
    const Outcome = enum { ok, failed, excluded };
    const Trace = struct {
        outcome: Outcome = .ok,
        before: State,
        controls: [2]?Control = .{ null, null },
        reload: bool = false,
        after: State,
    };
    const After = enum { same, ready, first, open_fresh, saved, open_clear, open_set, lost, none };
    const Pattern = struct {
        phases: u8 = 63,
        sp: ?bool = null,
        tx: ?bool = null,
        outlived: ?bool = null,
        event: Event,
        failures: u8 = 63,
        outcome: Outcome = .ok,
        before_clear: bool = false,
        controls: [2]?Control = .{ null, null },
        reload: bool = false,
        after: After = .same,
    };
    const admitted = [_]Pattern{
        .{ .phases = 1, .event = .start, .after = .ready },
        .{ .phases = 8, .sp = false, .outlived = true, .event = .start },
        .{ .phases = 1, .event = .begin, .failures = 59, .controls = .{ .begin, null } },
        .{ .phases = 1, .event = .begin, .failures = 4, .outcome = .failed, .controls = .{ .begin, null } },
        .{ .phases = 2, .event = .begin, .failures = 59, .controls = .{ .begin, null }, .after = .first },
        .{ .phases = 2, .event = .begin, .failures = 4, .outcome = .failed, .controls = .{ .begin, null } },
        .{ .phases = 8, .sp = false, .event = .begin, .failures = 59, .controls = .{ .savepoint, null }, .after = .open_set },
        .{ .phases = 8, .sp = false, .event = .begin, .failures = 4, .outcome = .failed, .controls = .{ .savepoint, null } },
        .{ .phases = 1, .event = .commit, .failures = 59, .controls = .{ .commit, null } },
        .{ .phases = 1, .event = .commit, .failures = 4, .outcome = .failed, .controls = .{ .commit, null } },
        .{ .phases = 4, .tx = true, .event = .commit, .after = .open_fresh },
        .{ .phases = 4, .tx = false, .event = .commit, .after = .saved },
        .{ .phases = 8, .event = .commit, .failures = 59, .controls = .{ .release, null }, .after = .open_clear },
        .{ .phases = 8, .event = .commit, .failures = 4, .outcome = .failed, .controls = .{ .release, null } },
        .{ .phases = 19, .tx = false, .event = .rollback, .failures = 31, .reload = true },
        .{ .phases = 19, .tx = false, .event = .rollback, .failures = 32, .outcome = .failed, .reload = true },
        .{ .phases = 19, .tx = true, .event = .rollback, .failures = 9, .controls = .{ .rollback, null }, .reload = true },
        .{ .phases = 19, .tx = true, .event = .rollback, .failures = 2, .outcome = .failed },
        .{ .phases = 19, .tx = true, .event = .rollback, .failures = 20, .outcome = .failed, .controls = .{ .rollback, null } },
        .{ .phases = 19, .tx = true, .event = .rollback, .failures = 32, .outcome = .failed, .controls = .{ .rollback, null }, .reload = true },
        .{ .phases = 4, .tx = false, .event = .rollback, .failures = 31, .reload = true, .after = .ready },
        .{ .phases = 4, .tx = false, .event = .rollback, .failures = 32, .outcome = .failed, .reload = true, .after = .lost },
        .{ .phases = 4, .tx = true, .event = .rollback, .failures = 9, .controls = .{ .rollback, null }, .reload = true, .after = .ready },
        .{ .phases = 4, .tx = true, .event = .rollback, .failures = 2, .outcome = .failed, .after = .lost },
        .{ .phases = 4, .tx = true, .event = .rollback, .failures = 20, .outcome = .failed, .controls = .{ .rollback, null }, .after = .lost },
        .{ .phases = 4, .tx = true, .event = .rollback, .failures = 32, .outcome = .failed, .controls = .{ .rollback, null }, .reload = true, .after = .lost },
        .{ .phases = 8, .tx = false, .event = .rollback, .outcome = .failed, .before_clear = true, .after = .lost },
        .{ .phases = 8, .sp = false, .tx = true, .event = .rollback, .failures = 31, .before_clear = true, .reload = true, .after = .open_clear },
        .{ .phases = 8, .sp = false, .tx = true, .event = .rollback, .failures = 32, .outcome = .failed, .before_clear = true, .reload = true, .after = .lost },
        .{ .phases = 8, .sp = true, .tx = true, .event = .rollback, .failures = 17, .before_clear = true, .controls = .{ .rollback_to, .release }, .reload = true, .after = .open_clear },
        .{ .phases = 8, .sp = true, .tx = true, .event = .rollback, .failures = 2, .outcome = .failed, .before_clear = true, .after = .lost },
        .{ .phases = 8, .sp = true, .tx = true, .event = .rollback, .failures = 4, .outcome = .failed, .before_clear = true, .controls = .{ .rollback_to, null }, .after = .lost },
        .{ .phases = 8, .sp = true, .tx = true, .event = .rollback, .failures = 8, .outcome = .failed, .before_clear = true, .controls = .{ .rollback_to, .release }, .after = .lost },
        .{ .phases = 8, .sp = true, .tx = true, .event = .rollback, .failures = 32, .outcome = .failed, .before_clear = true, .controls = .{ .rollback_to, .release }, .reload = true, .after = .lost },
        .{ .phases = 32, .event = .rollback, .outcome = .failed },
        .{ .phases = 18, .event = .finish, .after = .none },
        .{ .phases = 8, .sp = false, .event = .finish, .failures = 59, .controls = .{ .commit, null }, .after = .none },
        .{ .phases = 8, .sp = false, .event = .finish, .failures = 4, .outcome = .failed, .controls = .{ .commit, null }, .after = .none },
        .{ .phases = 32, .event = .finish, .outcome = .failed, .after = .none },
    };
    const Excluded = struct { pattern: Pattern, function: []const u8 };
    const excluded = [_]Excluded{
        .{ .pattern = .{ .phases = 54, .event = .start }, .function = "startBatch" },
        .{ .pattern = .{ .phases = 8, .outlived = false, .event = .start }, .function = "startBatch" },
        .{ .pattern = .{ .phases = 8, .sp = true, .outlived = true, .event = .start }, .function = "startBatch" },
        .{ .pattern = .{ .phases = 52, .event = .begin }, .function = "begin" },
        .{ .pattern = .{ .phases = 8, .sp = true, .event = .begin }, .function = "begin" },
        .{ .pattern = .{ .phases = 50, .event = .commit }, .function = "commit" },
        .{ .pattern = .{ .phases = 8, .sp = true, .event = .finish }, .function = "finishBatch" },
        .{ .pattern = .{ .phases = 5, .event = .finish }, .function = "commitBatch" },
    };
    const Match = struct {
        fn matches(p: Pattern, state: State, tx: bool, event: Event, failure: Failure) bool {
            return p.phases & (@as(u8, 1) << @intCast(@backingInt(std.meta.activeTag(state)))) != 0 and
                (p.sp == null or p.sp.? == savepointOf(state)) and (p.tx == null or p.tx.? == tx) and
                (p.outlived == null or p.outlived.? == outlived(state)) and
                p.event == event and p.failures & (@as(u8, 1) << @intCast(@backingInt(failure))) != 0;
        }
        fn afterState(spec: After, input: State) State {
            return switch (spec) {
                .same => input,
                .ready => .ready,
                .first => .first,
                .open_fresh => .{ .open = .{ .savepoint = false, .outlived = false } },
                .saved => .saved,
                .open_clear => .{ .open = .{ .savepoint = false, .outlived = outlived(input) } },
                .open_set => .{ .open = .{ .savepoint = true, .outlived = outlived(input) } },
                .lost => .lost,
                .none => .none,
            };
        }
    };
    for (all_states) |input| for ([_]bool{ false, true }) |tx| for (std.meta.tags(Event)) |event| for (std.meta.tags(Failure)) |failure| {
        const phase = std.meta.activeTag(input);
        var count: usize = 0;
        var expected: Trace = undefined;
        for (admitted) |pattern| if (Match.matches(pattern, input, tx, event, failure)) {
            count += 1;
            const before: State = if (pattern.before_clear) .{ .open = .{ .savepoint = false, .outlived = outlived(input) } } else input;
            expected = .{ .outcome = pattern.outcome, .before = before, .controls = pattern.controls, .reload = pattern.reload, .after = Match.afterState(pattern.after, input) };
        };
        for (excluded) |entry| if (Match.matches(entry.pattern, input, tx, event, failure)) {
            count += 1;
            try std.testing.expect(entry.function.len != 0);
            expected = .{ .outcome = .excluded, .before = input, .after = input };
        };
        std.testing.expectEqual(@as(usize, 1), count) catch |err| {
            std.debug.print("SH-93 coverage state={any} tx={} event={any} failure={any} matches={}\n", .{ input, tx, event, failure, count });
            return err;
        };
        var got: Trace = .{ .before = input, .after = input };
        var host: TestHost = .{ .state = input, .failure = failure, .transaction = tx };
        switch (event) {
            .start => switch (startDecision(input)) {
                .assertion => got.outcome = .excluded,
                .continue_open => {},
                .start => executeStart(&host, input) catch {
                    got.outcome = .failed;
                },
            },
            .begin => switch (beginDecision(input)) {
                .unreachable_phase, .savepoint_open => got.outcome = .excluded,
                .step => executeBegin(&host, input) catch {
                    got.outcome = .failed;
                },
            },
            .commit => switch (commitDecision(input, tx)) {
                .unreachable_phase => got.outcome = .excluded,
                .step => executeCommit(&host, input) catch {
                    got.outcome = .failed;
                },
            },
            .rollback => executeRollback(&host, input, failure == .injected) catch {
                got.outcome = .failed;
            },
            .finish => switch (finishDecision(input, null)) {
                .unreachable_phase => got.outcome = .excluded,
                .result => |plan| if (!executeFinish(&host, plan)) {
                    got.outcome = .failed;
                },
            },
        }
        got.before = host.before orelse input;
        got.after = host.state;
        got.controls = host.controls;
        got.reload = host.reload_called;
        for (host.control_states[0..host.control_count]) |state_at_control| {
            try std.testing.expectEqualDeep(expected.before, state_at_control.?);
        }
        for (host.probe_states[0..host.probes]) |state_at_probe| {
            try std.testing.expectEqualDeep(expected.before, state_at_probe.?);
        }
        if (host.reload_state) |state_at_reload| {
            try std.testing.expectEqualDeep(expected.before, state_at_reload);
            try std.testing.expectEqual(host.resets, host.resets_at_reload);
        }
        if (event == .commit and got.outcome != .excluded) {
            try std.testing.expectEqual(@as(usize, if (phase == .first) 1 else 0), host.probes);
        }
        if (event == .rollback) {
            const postcheck_reached = phase != .lost and phase != .open and tx and failure != .injected and failure != .control1;
            const probes: usize = if (phase == .lost) 0 else if (postcheck_reached) 2 else 1;
            try std.testing.expectEqual(probes, host.probes);
            const reset = phase != .lost and phase != .open and (!tx or (failure != .injected and failure != .control1 and failure != .postcheck));
            try std.testing.expectEqual(@as(usize, if (reset) 1 else 0), host.resets);
        }
        if (event == .finish and got.outcome != .excluded) {
            if (host.announce_state) |state| try std.testing.expectEqualDeep(expected.before, state);
            if (host.failure_state) |state| try std.testing.expectEqualDeep(expected.before, state);
            try std.testing.expectEqual(@as(usize, if (got.outcome == .ok) 1 else 0), host.announcements);
            try std.testing.expectEqual(@as(usize, if (got.outcome == .failed) 1 else 0), host.finish_failures);
        }
        std.testing.expectEqualDeep(expected, got) catch |err| {
            std.debug.print("SH-93 state={any} tx={} event={any} failure={any}\n", .{ input, tx, event, failure });
            return err;
        };
    };
}

const open_fresh: State = .{ .open = .{ .savepoint = false, .outlived = false } };
const open_savepoint: State = .{ .open = .{ .savepoint = true, .outlived = false } };
fn fresh(phase: Phase) State {
    return switch (phase) {
        .open => open_fresh,
        inline else => |tag| tag,
    };
}

test "SH-93 multi-write control traces" {
    const Kind = enum { commit, rollback, fail_first, fail_second, fail_reload };
    const Fragment = struct { controls: []const Control, phase: Phase };
    const first_in = [_]Fragment{
        .{ .controls = &.{.begin}, .phase = .open },
        .{ .controls = &.{ .begin, .rollback }, .phase = .ready },
        .{ .controls = &.{ .begin, .rollback }, .phase = .lost },
        .{ .controls = &.{ .begin, .rollback }, .phase = .ready },
        .{ .controls = &.{ .begin, .rollback }, .phase = .lost },
    };
    const first_out = [_]Fragment{
        .{ .controls = &.{.begin}, .phase = .saved },
        .{ .controls = &.{ .begin, .rollback }, .phase = .ready },
        .{ .controls = &.{ .begin, .rollback }, .phase = .lost },
        .{ .controls = &.{ .begin, .rollback }, .phase = .ready },
        .{ .controls = &.{ .begin, .rollback }, .phase = .lost },
    };
    const later = [_]Fragment{
        .{ .controls = &.{ .savepoint, .release }, .phase = .open },
        .{ .controls = &.{ .savepoint, .rollback_to, .release }, .phase = .open },
        .{ .controls = &.{ .savepoint, .rollback_to }, .phase = .lost },
        .{ .controls = &.{ .savepoint, .rollback_to, .release }, .phase = .lost },
        .{ .controls = &.{ .savepoint, .rollback_to, .release }, .phase = .lost },
    };
    for ([_]bool{ false, true }) |first_tx| {
        var length: usize = 1;
        while (length <= 5) : (length += 1) {
            var count: usize = 1;
            for (0..length) |_| count *= 5;
            for (0..count) |encoded| {
                var choices = encoded;
                var state: State = .ready;
                var expected_phase: Phase = .ready;
                var actual: [16]?Control = @splat(null);
                var expected: [16]?Control = @splat(null);
                var actual_len: usize = 0;
                var expected_len: usize = 0;
                var actual_states: [5]?State = @splat(null);
                var expected_states: [5]?State = @splat(null);
                for (0..length) |write_index| {
                    if (state == .saved or state == .lost) break;
                    const kind: Kind = @fromBackingInt(@intCast(choices % 5));
                    choices /= 5;
                    const first = state == .ready;
                    const fragment = if (expected_phase == .ready)
                        (if (first_tx) first_in[@backingInt(kind)] else first_out[@backingInt(kind)])
                    else
                        later[@backingInt(kind)];
                    for (fragment.controls) |control| {
                        expected[expected_len] = control;
                        expected_len += 1;
                    }
                    expected_phase = fragment.phase;
                    var host: TestHost = .{ .state = state };
                    try executeBegin(&host, state);
                    for (host.controls[0..host.control_count]) |control| {
                        actual[actual_len] = control;
                        actual_len += 1;
                    }
                    state = host.state;
                    host = .{ .state = state, .transaction = true, .failure = switch (kind) {
                        .fail_first => .control1,
                        .fail_second => .control2,
                        .fail_reload => .reload,
                        else => .none,
                    } };
                    if (kind == .commit) {
                        host.transaction = if (first) first_tx else true;
                        try executeCommit(&host, state);
                    } else {
                        executeRollback(&host, state, false) catch {};
                    }
                    for (host.controls[0..host.control_count]) |control| {
                        actual[actual_len] = control;
                        actual_len += 1;
                    }
                    state = host.state;
                    expected_states[write_index] = fresh(expected_phase);
                    actual_states[write_index] = state;
                }
                if (expected_phase == .open) {
                    expected[expected_len] = .commit;
                    expected_len += 1;
                }
                const final_phase = std.meta.activeTag(state);
                var finish_host: TestHost = .{ .state = state };
                _ = executeFinish(&finish_host, finish(state, null));
                for (finish_host.controls[0..finish_host.control_count]) |control| {
                    actual[actual_len] = control;
                    actual_len += 1;
                }
                if (expected_phase != final_phase or expected_len != actual_len) {
                    std.debug.print("SH-93 sequence first_tx={} length={} encoded={} expected_phase={any} actual_phase={any}\n", .{ first_tx, length, encoded, expected_phase, final_phase });
                    return error.TestUnexpectedResult;
                }
                std.testing.expectEqualDeep(expected_states, actual_states) catch |err| {
                    std.debug.print("SH-93 sequence states first_tx={} length={} encoded={}\n", .{ first_tx, length, encoded });
                    return err;
                };
                std.testing.expectEqualDeep(expected, actual) catch |err| {
                    std.debug.print("SH-93 sequence first_tx={} length={} encoded={}\n", .{ first_tx, length, encoded });
                    return err;
                };
            }
        }
    }
}

test "SH-93 executor effect order" {
    const Event = enum { begin, commit, rollback, finish };
    const Row = struct { event: Event, state: State, tx: bool = false, failure: TestFailure = .none, events: []const TestEvent };
    const rows = [_]Row{
        .{ .event = .begin, .state = .ready, .events = &.{ .verify, .apply, .control, .apply } },
        .{ .event = .commit, .state = .first, .tx = true, .events = &.{ .probe, .apply, .apply } },
        .{ .event = .commit, .state = .none, .events = &.{ .apply, .control, .apply, .reset_identities } },
        .{ .event = .rollback, .state = open_savepoint, .tx = true, .events = &.{ .apply, .probe, .control, .control, .reload, .apply } },
        .{ .event = .rollback, .state = open_savepoint, .tx = true, .failure = .control1, .events = &.{ .apply, .probe, .control, .apply } },
        .{ .event = .rollback, .state = open_savepoint, .tx = true, .failure = .control2, .events = &.{ .apply, .probe, .control, .control, .apply } },
        .{ .event = .rollback, .state = .lost, .events = &.{ .apply, .apply } },
        .{ .event = .rollback, .state = .first, .tx = true, .events = &.{ .apply, .probe, .control, .probe, .reset_second, .reload, .apply } },
        .{ .event = .rollback, .state = .first, .tx = true, .failure = .postcheck, .events = &.{ .apply, .probe, .control, .probe, .apply } },
        .{ .event = .rollback, .state = .first, .tx = true, .failure = .reload, .events = &.{ .apply, .probe, .control, .probe, .reset_second, .reload, .apply } },
        .{ .event = .rollback, .state = .none, .events = &.{ .apply, .probe, .reset_second, .reload, .apply } },
        .{ .event = .finish, .state = open_fresh, .events = &.{ .apply, .control, .announce, .apply } },
        .{ .event = .finish, .state = open_fresh, .failure = .control1, .events = &.{ .apply, .control, .finish_failure, .apply } },
    };
    for (rows) |row| {
        var host: TestHost = .{ .state = row.state, .transaction = row.tx, .failure = row.failure };
        switch (row.event) {
            .begin => try executeBegin(&host, row.state),
            .commit => try executeCommit(&host, row.state),
            .rollback => executeRollback(&host, row.state, false) catch {},
            .finish => _ = executeFinish(&host, finish(row.state, null)),
        }
        var events: [16]TestEvent = undefined;
        for (host.events[0..host.event_count], 0..) |event, i| events[i] = event.?;
        try std.testing.expectEqualSlices(TestEvent, row.events, events[0..host.event_count]);
    }
}

test "SH-93 executor probe reset and finish effects" {
    var callback_host: TestHost = .{ .state = open_fresh, .announce_changes_to = .first };
    try std.testing.expect(executeFinish(&callback_host, finish(callback_host.state, null)));
    try std.testing.expectEqualDeep(State.none, callback_host.state);
    var failure_host: TestHost = .{ .state = open_fresh, .failure = .control1, .failure_changes_to = .first };
    try std.testing.expect(!executeFinish(&failure_host, finish(failure_host.state, null)));
    try std.testing.expectEqualDeep(State.none, failure_host.state);
    var begin_host: TestHost = .{ .state = .ready };
    try executeBegin(&begin_host, begin_host.state);
    try std.testing.expectEqual(@as(usize, 1), begin_host.verified);
    try std.testing.expectEqual(@as(usize, 0), begin_host.identities_reset);
    var commit_host: TestHost = .{ .state = .none };
    try executeCommit(&commit_host, commit_host.state);
    try std.testing.expectEqual(@as(usize, 1), commit_host.identities_reset);
    var commit_error: TestHost = .{ .state = .none, .failure = .control1 };
    try std.testing.expectError(error.Injected, executeCommit(&commit_error, commit_error.state));
    try std.testing.expectEqual(@as(usize, 0), commit_error.identities_reset);
    var lost: TestHost = .{ .state = .lost, .transaction = true };
    try std.testing.expectError(error.CanonicalRollbackFailed, executeRollback(&lost, lost.state, false));
    try std.testing.expectEqual(@as(usize, 0), lost.probes);
    try std.testing.expectEqualDeep(State.lost, lost.state);
    var rejected: TestHost = .{ .state = open_savepoint };
    try std.testing.expectError(error.CanonicalRollbackFailed, executeRollback(&rejected, rejected.state, false));
    try std.testing.expectEqual(@as(usize, 1), rejected.probes);
    try std.testing.expectEqualDeep(open_fresh, rejected.before.?);
    try std.testing.expectEqualDeep(State.lost, rejected.state);
    var restored: TestHost = .{ .state = .first, .transaction = true };
    var undo = Undo.start(&restored, restored.state, false);
    try std.testing.expect(try undo.advance(&restored));
    try std.testing.expectEqual(@as(usize, 0), restored.resets);
    try std.testing.expect(try undo.advance(&restored));
    try std.testing.expect(!restored.reload_called);
    try std.testing.expect(!try undo.advance(&restored));
    try std.testing.expectEqual(@as(usize, 2), restored.probes);
    try std.testing.expectEqual(@as(usize, 1), restored.resets);
    try std.testing.expect(restored.reload_called);
    var failed: TestHost = .{ .state = .first, .transaction = true, .failure = .postcheck };
    try std.testing.expectError(error.CanonicalRollbackFailed, executeRollback(&failed, failed.state, false));
    try std.testing.expectEqual(@as(usize, 0), failed.resets);
    try std.testing.expect(!failed.reload_called);
    var done: TestHost = .{ .state = open_fresh };
    try std.testing.expect(executeFinish(&done, finish(done.state, null)));
    try std.testing.expectEqual(@as(usize, 1), done.announcements);
    try std.testing.expectEqualDeep(State.none, done.state);
    var commit_failed: TestHost = .{ .state = open_fresh, .failure = .control1 };
    try std.testing.expect(!executeFinish(&commit_failed, finish(commit_failed.state, null)));
    try std.testing.expectEqual(@as(usize, 1), commit_failed.finish_failures);
    try std.testing.expectEqual(@as(usize, 0), commit_failed.announcements);
    try std.testing.expectEqualDeep(State.none, commit_failed.state);
}

test "SH-93 plan outputs and probe decisions" {
    for (all_states) |s| for ([_]bool{ false, true }) |tx| {
        const phase = std.meta.activeTag(s);
        const sp = savepointOf(s);
        const was_outlived = outlived(s);
        const cleared: State = .{ .open = .{ .savepoint = false, .outlived = was_outlived } };
        try std.testing.expectEqual(phase == .first, commitNeedsTransaction(s));
        const before: State = if (phase == .open) cleared else s;
        try std.testing.expectEqualDeep(RollbackPreparation{ .before = before, .probe_transaction = phase != .lost }, prepareRollback(s));
        const rejected = phase == .lost or (phase == .open and !tx);
        const expected: Rollback = if (rejected) .{
            .before = before,
            .controls = .{ null, null },
            .must_leave_transaction = false,
            .reload_identities = false,
            .ok = .lost,
            .failed = .lost,
            .rejected = true,
            .reset_second = false,
        } else if (phase == .open) .{
            .before = before,
            .controls = if (sp) .{ .rollback_to, .release } else .{ null, null },
            .must_leave_transaction = false,
            .reload_identities = true,
            .ok = cleared,
            .failed = .lost,
            .rejected = false,
            .reset_second = false,
        } else .{
            .before = s,
            .controls = .{ if (tx) .rollback else null, null },
            .must_leave_transaction = tx,
            .reload_identities = true,
            .ok = if (phase == .first) .ready else s,
            .failed = if (phase == .first) .lost else s,
            .rejected = false,
            .reset_second = true,
        };
        try std.testing.expectEqualDeep(expected, rollback(s, tx));
        switch (beginDecision(s)) {
            .step, .savepoint_open => |step| {
                const next: State = switch (phase) {
                    .none => s,
                    .ready => .first,
                    .open => .{ .open = .{ .savepoint = true, .outlived = was_outlived } },
                    else => unreachable,
                };
                try std.testing.expectEqualDeep(Step{ .before = s, .control = if (phase == .open) .savepoint else .begin, .then = next, .failed = s, .verify_identities = phase == .none or phase == .ready }, step);
            },
            .unreachable_phase => try std.testing.expect(phase == .first or phase == .saved or phase == .lost),
        }
        switch (commitDecision(s, tx)) {
            .step => |step| {
                const next: State = switch (phase) {
                    .none => s,
                    .first => if (tx) open_fresh else .saved,
                    .open => cleared,
                    else => unreachable,
                };
                const control: ?Control = switch (phase) {
                    .none => .commit,
                    .first => null,
                    .open => .release,
                    else => unreachable,
                };
                try std.testing.expectEqualDeep(Step{ .before = s, .control = control, .then = next, .failed = s, .reset_identities = phase == .none }, step);
            },
            .unreachable_phase => try std.testing.expect(phase == .ready or phase == .saved or phase == .lost),
        }
        switch (finishDecision(s, null)) {
            .result => |plan| {
                const result: Finish = switch (phase) {
                    .ready, .saved => .nothing,
                    .open => .commit,
                    .lost => .rollback_failed,
                    else => unreachable,
                };
                try std.testing.expectEqualDeep(FinishPlan{ .before = s, .result = result, .then = .none, .failed = .none }, plan);
            },
            .unreachable_phase => try std.testing.expect(phase == .none or phase == .first or sp),
        }
        switch (startDecision(s)) {
            .start => {
                try std.testing.expect(phase == .none);
                try std.testing.expectEqualDeep(Step{ .before = s, .control = null, .then = .ready, .failed = s }, start(s));
            },
            .continue_open => try std.testing.expect(was_outlived and !sp),
            .assertion => try std.testing.expect(phase != .none and !(was_outlived and !sp)),
        }
    };
}

test "SH-94 a lone write commits with its message and a batch announces after its commit" {
    const cases = [_]struct { state: State, closed: bool, admits: bool, defer_announcement: bool, commits_armed: bool, outlived: bool = false }{
        .{ .state = .none, .closed = false, .admits = true, .defer_announcement = false, .commits_armed = false },
        .{ .state = .ready, .closed = false, .admits = true, .defer_announcement = true, .commits_armed = false },
        .{ .state = .first, .closed = false, .admits = true, .defer_announcement = true, .commits_armed = true },
        .{ .state = open_fresh, .closed = false, .admits = true, .defer_announcement = true, .commits_armed = false },
        .{ .state = .{ .open = .{ .savepoint = true, .outlived = true } }, .closed = false, .admits = true, .defer_announcement = true, .commits_armed = false, .outlived = true },
        .{ .state = .saved, .closed = true, .admits = true, .defer_announcement = true, .commits_armed = false },
        .{ .state = .lost, .closed = false, .admits = false, .defer_announcement = true, .commits_armed = false },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.closed, closed(case.state));
        try std.testing.expectEqual(case.admits, admits(case.state));
        try std.testing.expectEqual(case.defer_announcement, defersAnnouncement(case.state));
        try std.testing.expectEqual(case.outlived, outlived(case.state));
        for ([_]bool{ false, true }) |armed| {
            try std.testing.expectEqual(case.commits_armed and armed, maybeCommitsWithWrites(case.state, armed));
        }
    }
}

test "SH-199 one transaction stays open past an Access and past a drain only while nothing waits on its commit" {
    const byte_counts = [_]u64{ 0, 1, group_bytes_cap - 1, group_bytes_cap, group_bytes_cap + 1 };
    var held: usize = 0;
    var inline_commits: usize = 0;
    for (all_states) |s| for ([_]bool{ false, true }) |batches|
        for ([_]bool{ false, true }) |observed| for ([_]bool{ false, true }) |foreign| for ([_]bool{ false, true }) |fenced|
            for (byte_counts) |bytes| for ([_]u8{ 0, 1, 64 }) |announcements| for ([_]bool{ false, true }) |armed| for ([_]bool{ false, true }) |alone| {
                const g: Group = .{ .batches = batches, .observed = observed, .foreign_waiting = foreign, .fenced = fenced, .bytes = bytes, .announcements = announcements, .alone = alone };
                const wants_open = batches and !observed and !foreign and !fenced and !alone and
                    announcements == 0 and bytes < group_bytes_cap;
                const cause: ?CommitCause = if (!batches) .unbatched else if (fenced) .fenced else if (observed) .observed_write else if (foreign) .waiting_writer else if (alone) .alone else if (announcements > 0) .announcement else if (bytes >= group_bytes_cap) .byte_cap else null;
                try std.testing.expectEqual(cause, barrier(g));
                const want_hold = s == .open and !savepointOf(s) and wants_open;
                const want_inline = armed and s == .first and !foreign and !wants_open;
                std.testing.expectEqual(want_hold, holds(s, g)) catch |err| {
                    std.debug.print("SH-199 hold state={any} group={any}\n", .{ s, g });
                    return err;
                };
                std.testing.expectEqual(want_inline, commitsWithWrites(s, armed, g)) catch |err| {
                    std.debug.print("SH-199 inline state={any} armed={} group={any}\n", .{ s, armed, g });
                    return err;
                };
                if (want_hold) held += 1;
                if (want_inline) inline_commits += 1;
            };
    try std.testing.expect(held != 0 and inline_commits != 0);
    try std.testing.expect(!holds(open_fresh, groupFactsForTesting(.{ .batches = false })));
    try std.testing.expect(commitsWithWrites(.first, true, groupFactsForTesting(.{ .batches = false })));
    try std.testing.expect(!commitsWithWrites(.first, true, groupFactsForTesting(.{ .batches = true })));
    try std.testing.expect(holds(open_fresh, groupFactsForTesting(.{ .batches = true })));
    try std.testing.expect(!holds(open_fresh, groupFactsForTesting(.{ .batches = true, .bytes = group_bytes_cap })));
    try std.testing.expect(commitsWithWrites(.first, true, groupFactsForTesting(.{ .batches = true, .bytes = group_bytes_cap })));
    var alone = groupFactsForTesting(.{ .batches = true });
    alone.alone = true;
    try std.testing.expect(commitsWithWrites(.first, true, alone));
    try std.testing.expect(!holds(open_fresh, alone));
}

fn groupFactsForTesting(overrides: struct { batches: bool, bytes: u64 = 0 }) Group {
    comptime std.debug.assert(@import("builtin").is_test);
    return .{
        .batches = overrides.batches,
        .observed = false,
        .foreign_waiting = false,
        .fenced = false,
        .bytes = overrides.bytes,
        .announcements = 0,
    };
}

test "SH-199 a held batch commits nothing, announces nothing and stays open as outlived" {
    const groups_now = groupFactsForTesting(.{ .batches = true });
    const refuses = groupFactsForTesting(.{ .batches = false });
    for (all_states) |s| for ([_]?Group{ null, refuses, groups_now }) |offer| {
        const phase = std.meta.activeTag(s);
        switch (finishDecision(s, offer)) {
            .unreachable_phase => try std.testing.expect(phase == .none or phase == .first or savepointOf(s)),
            .result => |plan| {
                const result: Finish = switch (phase) {
                    .ready, .saved => .nothing,
                    .open => if (offer != null and offer.?.batches) .hold else .commit,
                    .lost => .rollback_failed,
                    .none, .first => unreachable,
                };
                const after: State = if (result == .hold) .{ .open = .{ .savepoint = false, .outlived = true } } else .none;
                try std.testing.expectEqualDeep(FinishPlan{ .before = s, .result = result, .then = after, .failed = after }, plan);
                try std.testing.expectEqual(result == .hold, outlived(plan.then));
                var host: TestHost = .{ .state = s };
                try std.testing.expectEqual(result != .rollback_failed, executeFinish(&host, plan));
                if (result != .hold) continue;
                try std.testing.expectEqualDeep(after, host.state);
                try std.testing.expectEqual(@as(usize, 0), host.control_count);
                try std.testing.expectEqual(@as(usize, 0), host.announcements);
                try std.testing.expectEqual(@as(usize, 1), host.event_count);
                try std.testing.expectEqual(TestEvent.apply, host.events[0].?);
            },
        }
    };
}

test "D5a split finish: beginFinish then endFinish equals executeFinish for every plan" {
    const groups_now = groupFactsForTesting(.{ .batches = true });
    const refuses = groupFactsForTesting(.{ .batches = false });
    for (all_states) |s| for ([_]?Group{ null, refuses, groups_now }) |offer| {
        const plan = switch (finishDecision(s, offer)) {
            .result => |p| p,
            .unreachable_phase => continue,
        };
        for ([_]TestFailure{ .none, .control1 }) |failure| {
            var whole: TestHost = .{ .state = s, .failure = failure };
            const whole_ok = executeFinish(&whole, plan);
            var split: TestHost = .{ .state = s, .failure = failure };
            beginFinish(&split, plan);
            const outcome: anyerror!void = if (plan.result == .commit) split.finishCommit() else {};
            const split_ok = endFinish(&split, plan, outcome);
            try std.testing.expectEqual(whole_ok, split_ok);
            try std.testing.expectEqualDeep(whole.state, split.state);
            try std.testing.expectEqual(whole.control_count, split.control_count);
            try std.testing.expectEqual(whole.announcements, split.announcements);
            try std.testing.expectEqual(whole.finish_failures, split.finish_failures);
            try std.testing.expectEqual(whole.event_count, split.event_count);
            try std.testing.expectEqualSlices(?TestEvent, &whole.events, &split.events);
        }
    };
}

test "SH-199 every step inside a drain keeps whether its open transaction outlived an earlier drain" {
    for (all_states) |s| for ([_]bool{ false, true }) |tx| {
        if (s != .open) continue;
        const was = outlived(s);
        if (beginDecision(s) == .step) try std.testing.expectEqual(was, outlived(begin(s).then));
        try std.testing.expectEqual(was, outlived(commit(s, tx).then));
        const plan = rollback(s, tx);
        try std.testing.expectEqual(was, outlived(plan.before));
        if (!plan.rejected) try std.testing.expectEqual(was, outlived(plan.ok));
        try std.testing.expect(!outlived(plan.failed));
    };
}
