const std = @import("std");
pub const DispatchCapacity = @import("execution.zig").DispatchCapacity;

pub const retained_cleanup_retry_ms = 100;
pub const retry_poll_interval_ns: u64 = std.time.ns_per_s;

pub const Admission = enum { no_work, retry_later, progress, admitted };
pub const DeadlineRead = struct { generation: u64, next: ?u64 };
pub const PendingModelAdmission = enum { message, tool_continuation };
pub const Kind = enum { bash, retry, message, tool_continuation };

pub const Allowance = struct {
    bytes: usize,
    items: usize,
};

pub const Wait = enum { transport, bash, idle };

pub const Outcome = union(enum) {
    continue_immediately,
    wait: Wait,
    terminate,
};

const AdmissionKey = struct { generation: u64, staged: u64, pacing: u64, slot_changes: u64, ready_corrections: u64, paused: bool, capacity: DispatchCapacity };

pub const Work = struct {
    core: bool = true,
    mcp: bool = true,
    bash: bool = true,
    message: bool = true,
    tool_continuation: bool = true,
    retry: bool = true,
    retry_waiting: bool = false,
};

const WorkKey = struct { generation: u64, staged: u64, pacing: u64, ready_corrections: u64, paused: bool, capacity: DispatchCapacity };

const RetryKey = struct { generation: u64, staged: u64, pacing: u64 = 0, slot_changes: u64 };

pub const ScheduledRetry = union(enum) {
    unknown,
    none,
    at_unix_ms: u64,
};

const initial_preference = [4]Kind{ .bash, .retry, .message, .tool_continuation };

fn served(preference: *[4]Kind, index: usize) void {
    const kind = preference[index];
    std.mem.copyForwards(Kind, preference[index .. preference.len - 1], preference[index + 1 ..]);
    preference[preference.len - 1] = kind;
}

pub const HomeTurns = struct {
    pub const Class = enum { client, completion, preparation, recovery, survey, message_read, continuation_read, admission, core, mcp, task_discovery, relist, local };
    const classes = std.enums.values(Class);
    first: usize = 0,
    preference: [4]Kind = initial_preference,

    pub fn start(turns: *HomeTurns, home: anytype, native: anytype, now: ?u64) !bool {
        for (0..classes.len) |offset| {
            const index = (turns.first + offset) % classes.len;
            const class = classes[index];
            const started = if (class == .admission) try turns.admit(home, native, now) else try home.startClass(native, class);
            if (started) {
                turns.first = (index + 1) % classes.len;
                return true;
            }
        }
        return false;
    }

    fn admit(turns: *HomeTurns, home: anytype, native: anytype, now: ?u64) !bool {
        for (turns.preference, 0..) |kind, index| {
            if (!try home.startAdmission(native, kind, now)) continue;
            served(&turns.preference, index);
            return true;
        }
        return false;
    }
};

test "home turns service sparse maintenance between continuous Message and Bash admissions" {
    const Fixture = struct {
        turns: HomeTurns = .{},
        picked: ?HomeTurns.Class = null,

        pub fn startClass(self: *@This(), sparse: ?HomeTurns.Class, class: HomeTurns.Class) !bool {
            if (class != sparse) return false;
            self.picked = class;
            return true;
        }

        pub fn startAdmission(_: *@This(), _: ?HomeTurns.Class, kind: Kind, _: ?u64) !bool {
            return kind == .bash or kind == .message;
        }
    };
    var home: Fixture = .{};
    for (HomeTurns.classes) |class| {
        if (class == .admission) continue;
        try std.testing.expect(try home.turns.start(&home, @as(?HomeTurns.Class, null), 0));
        try std.testing.expect(try home.turns.start(&home, @as(?HomeTurns.Class, class), 0));
        try std.testing.expect(home.picked == class);
    }
}

test "home turns keep admission preference across completion and survey with one credit" {
    const Fixture = struct {
        turns: HomeTurns = .{},
        credit: bool = true,
        stale: bool = false,
        last: ?Kind = null,
        pub fn startClass(self: *@This(), _: ?Kind, class: HomeTurns.Class) !bool {
            if (class == .completion and !self.credit) {
                self.credit = true;
                self.stale = true;
                return true;
            }
            if (class != .survey or !self.stale) return false;
            self.stale = false;
            return true;
        }
        pub fn startAdmission(self: *@This(), sparse: ?Kind, kind: Kind, _: ?u64) !bool {
            if (!self.credit or self.stale or (kind != .message and kind != sparse)) return false;
            self.credit = false;
            self.last = kind;
            return true;
        }
    };
    for ([_]Kind{ .retry, .tool_continuation, .bash }) |sparse| {
        var home: Fixture = .{};
        for (0..8) |cycle| {
            const eligible: ?Kind = if (cycle % 2 == 1) sparse else null;
            home.last = null;
            for (0..3) |_| {
                try std.testing.expect(try home.turns.start(&home, eligible, 7));
                if (home.last != null) break;
            }
            try std.testing.expectEqual(eligible orelse Kind.message, home.last.?);
        }
    }
}

pub const HomeDeadline = struct {
    observed: ?u64,
    due: ?u64 = null,

    pub fn consider(self: *HomeDeadline, unit: anytype) void {
        const selected_at = self.observed orelse return;
        if (unit.retryDeadline(selected_at)) |due| self.include(due);
    }

    pub fn include(self: *HomeDeadline, due: u64) void {
        self.due = @min(self.due orelse due, due);
    }

    pub fn wait(self: HomeDeadline, now: ?u64) struct { ms: u64 = std.math.maxInt(u64), outlook: @import("host_drain.zig").RetryOutlook } {
        if (self.observed == null or now == null) return .{ .outlook = .unknown };
        const due = self.due orelse return .{ .outlook = .none };
        const ms = due -| now.?;
        return .{ .ms = ms, .outlook = .{ .in_ns = ms *| std.time.ns_per_ms } };
    }
};

test "home turns keep a retry crossing the sleep boundary visible to drain" {
    const drain = @import("host_drain.zig");
    const Sparse = struct {
        pub fn retryDeadline(_: @This(), selected_at: u64) ?u64 {
            return if (selected_at < 100) 100 else null;
        }
    };
    var deadline: HomeDeadline = .{ .observed = 99 };
    deadline.consider(Sparse{});
    deadline.include(300);
    for ([_]u64{ 99, 100, 101 }, [_]u64{ 1, 0, 0 }) |now, expected| {
        const wait = deadline.wait(now);
        try std.testing.expectEqual(expected, wait.ms);
        var watch: drain.Watch = .{ .quiet_since_ns = 0 };
        const decision = watch.observe(.{ .now_ns = drain.settle_ns, .until_ns = 2 * drain.settle_ns, .idle = true, .running = 0, .retry = wait.outlook });
        try std.testing.expect(decision == .wait_at_most_ns);
    }
}

pub const State = struct {
    preference: [4]Kind = initial_preference,
    retry_admission_due: bool = true,
    last_retry_poll: ?std.Io.Clock.Timestamp = null,
    idle_exhausted: ?RetryKey = null,
    idle_retry: ?RetryKey = null,
    next_retry_unix_ms: ?u64 = null,
    reconciled_controls: u64 = 0,
    uncertain_action_scan_exhausted: bool = false,
    idle_admission: ?AdmissionKey = null,
    idle_core: ?WorkKey = null,
    work: ?struct { key: WorkKey, found: Work } = null,
    retained_cleanup_at: ?std.Io.Clock.Timestamp = null,
    capacity_was_full: bool = false,
    retry_deadlines: ?struct { through: u64, generation: u64, next: ?u64 } = null,
    app_waits: u64 = 0,
    app_due: ?u64 = null,
    app_closes: u64 = 0,

    pub fn retryOutlook(self: *const State, now_unix_ms: ?u64) @import("host_drain.zig").RetryOutlook {
        if (self.work) |work| if (!work.found.retry) return .none;
        if (self.idle_retry == null) return .unknown;
        const due = self.next_retry_unix_ms orelse return .none;
        const now_ms = now_unix_ms orelse return .unknown;
        return .{ .in_ns = (due -| now_ms) *| 1_000_000 };
    }
};

test "a retry outlook is none without retry work, unknown until a pass read it, and otherwise the time left" {
    const RetryOutlook = @import("host_drain.zig").RetryOutlook;
    const key: RetryKey = .{ .generation = 1, .staged = 0, .slot_changes = 0 };
    const at_ms: u64 = 50_000;
    const Case = struct { work: ?bool, read: bool, due: ?u64, now: ?u64, want: RetryOutlook };
    const cases = [_]Case{
        .{ .work = null, .read = false, .due = null, .now = at_ms, .want = .unknown },
        .{ .work = false, .read = false, .due = null, .now = at_ms, .want = .none },
        .{ .work = false, .read = true, .due = at_ms + 1, .now = at_ms, .want = .none },
        .{ .work = true, .read = false, .due = null, .now = at_ms, .want = .unknown },
        .{ .work = true, .read = true, .due = null, .now = at_ms, .want = .none },
        .{ .work = true, .read = true, .due = at_ms + 2, .now = null, .want = .unknown },
        .{ .work = true, .read = true, .due = at_ms - 1, .now = at_ms, .want = .{ .in_ns = 0 } },
        .{ .work = true, .read = true, .due = at_ms + 2, .now = at_ms, .want = .{ .in_ns = 2 * std.time.ns_per_ms } },
    };
    for (cases) |case| {
        var state: State = .{};
        if (case.work) |retry| state.work = .{ .key = .{ .generation = 1, .staged = 0, .pacing = 0, .ready_corrections = 0, .paused = false, .capacity = undefined }, .found = .{ .retry = retry } };
        if (case.read) state.idle_retry = key;
        state.next_retry_unix_ms = case.due;
        try std.testing.expectEqual(case.want, state.retryOutlook(case.now));
    }
}

pub fn serviceLifecycle(state: *State, context: anytype) bool {
    context.noteLifecycleOpportunity();
    const now = context.now();
    const hint = context.consumeControlHint();
    var made_progress = false;
    const controls = context.controlGeneration();
    if (hint or state.reconciled_controls != controls) {
        context.reconcileControls();
        state.reconciled_controls = controls;
        made_progress = hint;
    }
    if (context.advanceDurableLaunches()) made_progress = true;
    if (context.advanceBashPreparation()) made_progress = true;
    if (context.advanceLiveBash()) made_progress = true;
    if (state.retained_cleanup_at == null) state.retained_cleanup_at = now;
    if (context.advanceRetainedCleanup(now, &state.retained_cleanup_at.?)) made_progress = true;
    return made_progress;
}

fn stagedWrites(context: anytype) u64 {
    const T = @typeInfo(@TypeOf(context)).pointer.child;
    return if (comptime @hasDecl(T, "stagedWrites")) context.stagedWrites() else 0;
}

fn readyCorrections(context: anytype) u64 {
    const T = @typeInfo(@TypeOf(context)).pointer.child;
    return if (comptime @hasDecl(T, "readyCorrections")) context.readyCorrections() else 0;
}

noinline fn admitWork(state: *State, context: anytype, now: std.Io.Clock.Timestamp) error{Fence}!bool {
    var made_progress = try context.pollMail();
    const capacity_released = state.capacity_was_full and context.freeSlots() != 0;
    const retry_poll_due = if (state.last_retry_poll) |last|
        last.durationTo(now).raw.nanoseconds >= retry_poll_interval_ns
    else
        true;
    if (!state.uncertain_action_scan_exhausted) {
        if (try context.recoverUncertainAction()) made_progress = true else state.uncertain_action_scan_exhausted = true;
    }
    const admission_key: AdmissionKey = .{
        .generation = context.commitGeneration(),
        .staged = stagedWrites(context),
        .pacing = context.releasePauses(),
        .slot_changes = context.slotChanges(),
        .ready_corrections = readyCorrections(context),
        .paused = context.turnsPaused(),
        .capacity = context.dispatchCapacity(),
    };
    const retry_key: RetryKey = .{ .generation = admission_key.generation, .staged = admission_key.staged, .pacing = admission_key.pacing, .slot_changes = admission_key.slot_changes };
    const scanned = if (state.idle_admission) |previous| std.meta.eql(previous, admission_key) else false;
    const work_key: WorkKey = .{ .generation = admission_key.generation, .staged = admission_key.staged, .pacing = admission_key.pacing, .ready_corrections = admission_key.ready_corrections, .paused = admission_key.paused, .capacity = admission_key.capacity.workInput() };
    const core_due = if (state.idle_core) |kept| !std.meta.eql(kept, work_key) else true;
    const work_stands = if (state.work) |kept| std.meta.eql(kept.key, work_key) else false;
    if (!work_stands and (core_due or !scanned)) {
        state.work = null;
        state.work = .{ .key = work_key, .found = try context.scanWork(admission_key.paused, admission_key.capacity) };
    }
    const work: Work = if (state.work) |kept| kept.found else .{};
    if (!work.retry_waiting) {
        state.retry_deadlines = null;
    } else if (context.unixMilliseconds()) |now_ms| {
        const previous = state.retry_deadlines;
        if (previous == null or previous.?.generation != admission_key.generation or now_ms < previous.?.through or
            (previous.?.next != null and now_ms >= previous.?.next.?))
        {
            const read = try context.publishRetryCrossings(if (previous) |p| p.through else 0, now_ms);
            state.retry_deadlines = .{ .through = now_ms, .generation = read.generation, .next = read.next };
        }
    }
    if (try expireAppCalls(state, context)) return true;
    if (try cutOffClosedLines(state, context)) return true;
    const pending_model = context.pendingModelAdmission();
    const retries_absent = !work.retry and std.meta.eql(state.work.?.key, work_key);
    const retries_idle = keyIs(state.idle_exhausted, retry_key) and keyIs(state.idle_retry, retry_key);
    const maintain_retries = context.providerConfigured() and !retries_absent and
        (capacity_released or (retry_poll_due and (!retries_idle or retryFellDue(state.next_retry_unix_ms, context))));
    if (maintain_retries) {
        state.retry_admission_due = true;
        if (try context.recoverExhaustedRetry()) {
            made_progress = true;
            state.last_retry_poll = null;
            state.idle_exhausted = null;
        } else {
            state.last_retry_poll = now;
            state.idle_exhausted = retry_key;
        }
    }
    var found_nothing = true;
    if (core_due) {
        if (!work.core and !work.mcp) {
            state.idle_core = work_key;
        } else switch (context.runCoreAction()) {
            .admitted => {
                state.idle_core = null;
                state.idle_admission = null;
                return true;
            },
            .retry_later => state.idle_core = null,
            .progress => {
                state.idle_core = null;
                return true;
            },
            .no_work => state.idle_core = work_key,
        }
    }
    for (state.preference, 0..) |kind, index| {
        if (context.dispatchFenced() or context.freeSlots() == 0) {
            found_nothing = false;
            break;
        }
        const pending_kind = switch (kind) {
            .message => pending_model == .message,
            .tool_continuation => pending_model == .tool_continuation,
            .bash, .retry => false,
        };
        if (scanned and kind != .retry and !pending_kind) continue;
        switch (kind) {
            .bash => if (!work.bash) continue,
            .message => if (!work.message and !pending_kind) continue,
            .tool_continuation => if (!work.tool_continuation and !pending_kind) continue,
            .retry => {},
        }
        const admission = switch (kind) {
            .bash => if (context.bashPreparationOpen()) context.admitBash() else continue,
            .retry, .message, .tool_continuation => blk: {
                if (!context.providerConfigured() or !context.modelPreparationOpen()) continue;
                break :blk switch (kind) {
                    .retry => if (state.retry_admission_due and !retries_absent) context.admitRetry() else continue,
                    .message => context.admitNewModel(admission_key.paused),
                    .tool_continuation => context.admitToolContinuation(),
                    .bash => unreachable,
                };
            },
        };
        if (kind == .retry) {
            state.retry_admission_due = admission != .no_work;
            state.idle_retry = null;
            if (admission == .no_work) switch (context.scheduledRetry()) {
                .unknown => {},
                .none => {
                    state.idle_retry = retry_key;
                    state.next_retry_unix_ms = null;
                },
                .at_unix_ms => |due| {
                    state.idle_retry = retry_key;
                    state.next_retry_unix_ms = due;
                },
            };
        }
        if (kind != .retry and admission != .no_work) found_nothing = false;
        if (admission == .progress) {
            state.idle_admission = null;
            return true;
        }
        if (admission == .admitted) {
            served(&state.preference, index);
            state.idle_admission = null;
            return true;
        }
    }
    state.idle_admission = if (found_nothing) admission_key else null;
    return made_progress or readyCorrections(context) != admission_key.ready_corrections;
}

fn expireAppCalls(state: *State, context: anytype) error{Fence}!bool {
    const waits = context.appCallWaits();
    if (waits != state.app_waits) {
        state.app_due = try context.nextAppCallDue();
        state.app_waits = waits;
    }
    const due = state.app_due orelse return false;
    const now_ms = context.unixMilliseconds() orelse return false;
    if (now_ms < due) return false;
    return context.expireAppCall(now_ms);
}

fn cutOffClosedLines(state: *State, context: anytype) error{Fence}!bool {
    const closes = context.appLineCloses();
    if (closes == state.app_closes) return false;
    if (try context.cutOffAppCall()) return true;
    state.app_closes = closes;
    return false;
}

fn retryFellDue(due_unix_ms: ?u64, context: anytype) bool {
    const due = due_unix_ms orelse return false;
    const now = context.unixMilliseconds() orelse return true;
    return now >= due;
}

fn keyIs(kept: ?RetryKey, key: RetryKey) bool {
    return if (kept) |previous| std.meta.eql(previous, key) else false;
}

pub const Group = @import("pass_end.zig").Group;

pub fn run(state: *State, context: anytype) Outcome {
    if (context.redoPending() and !context.redoLostPass()) return .terminate;
    const group = context.responseGroup();
    const before = group.used;
    const outcome = pass(state, context);
    if (group.used == before) group.used += 1;
    const end = groupEnd(.{
        .progressed = outcome == .continue_immediately,
        .redo_pending = context.redoPending(),
        .ending = context.executionEnding(),
        .full = group.remaining() == 0,
    });
    if (end == null) return outcome;
    if (!group.close(context, end.?) or context.executionEnding()) return .terminate;
    if (outcome != .terminate and context.redoPending()) return .continue_immediately;
    return outcome;
}

pub fn finish(context: anytype) void {
    while (!context.redoPending() and !context.storeFenced()) {
        if (!context.settleResponses()) break;
        if (!context.responseGroup().close(context, .ending)) break;
    }
}

pub const GroupFacts = struct {
    progressed: bool,
    redo_pending: bool,
    ending: bool,
    full: bool,
};

pub const PassEnd = @import("pass_end.zig").Reason;

pub fn groupEnd(facts: GroupFacts) ?PassEnd {
    if (facts.redo_pending) return .redo;
    if (facts.ending) return .ending;
    if (!facts.progressed) return .idle;
    return if (facts.full) .cap else null;
}

test "a group spans passes while each makes progress, up to the cap, and closes before the loop waits, ends or redoes" {
    for ([_]bool{ false, true }) |redo| for ([_]bool{ false, true }) |ending| for ([_]bool{ false, true }) |progressed| {
        for ([_]bool{ false, true }) |full| {
            const got = groupEnd(.{ .progressed = progressed, .redo_pending = redo, .ending = ending, .full = full });
            const expected: ?PassEnd = if (redo) .redo else if (ending) .ending else if (!progressed) .idle else if (full) .cap else null;
            try std.testing.expectEqual(expected, got);
        }
    };
}

fn pass(state: *State, context: anytype) Outcome {
    var made_progress = serviceLifecycle(state, context);
    if (context.advanceModelAdmission()) made_progress = true;
    if (context.redoPending() or context.executionEnding()) return .continue_immediately;
    const now = context.now();
    if (!context.dispatchFenced()) {
        const admitted = admitWork(state, context, now) catch return if (context.redoPending()) .continue_immediately else .terminate;
        if (admitted) made_progress = true;
    }
    if (serviceLifecycle(state, context)) made_progress = true;
    state.capacity_was_full = context.freeSlots() == 0;
    if (context.hasTransport()) {
        context.driveTransport() catch return .terminate;
    }
    if (context.serviceCompletions()) made_progress = true;
    if (serviceLifecycle(state, context)) made_progress = true;
    const allowance = context.modelPreparationAllowance();
    if (context.advanceModelPreparation(allowance.bytes, allowance.items)) made_progress = true;
    if (made_progress) return .continue_immediately;
    if (context.hasTransport()) return .{ .wait = .transport };
    if (context.hasBash()) return .{ .wait = .bash };
    return .{ .wait = .idle };
}

const Phase = enum {
    preflight,
    close,
    lifecycle,
    deliver_peer,
    recover_action,
    run_core,
    admit_bash,
    recover_retry,
    admit_retry,
    admit_new,
    admit_continuation,
    drive,
    completion,
    bash_preparation,
    live_bash,
    retained_cleanup,
    reconcile,
    model_preparation,
};

fn timestamp(ns: i96) std.Io.Clock.Timestamp {
    return std.Io.Timestamp.fromNanoseconds(ns).withClock(.awake);
}

const SlotFacts = struct { free: usize, bash_open: bool, model_open: bool };

const Recording = struct {
    group: Group = .{},
    lose_at: ?Phase = null,
    stop_on_loss: bool = false,
    redo_pending: bool = false,
    redo_fence: bool = false,
    close_fence: bool = false,
    ending: bool = false,
    redos: usize = 0,
    closes: usize = 0,
    now_ns: i96 = 0,
    auto_advance: i96 = 1,
    hint: bool = false,
    generation: u64 = 0,
    generation_advance: u64 = 1,
    staged: u64 = 0,
    ready_corrections: u64 = 0,
    core_leaves_out: u64 = 0,
    pacing: u64 = 0,
    fenced: bool = false,
    provider: bool = true,
    free: usize = 1,
    custody_free: ?usize = null,
    mcp_open: bool = true,
    bash_prep_open: bool = true,
    model_prep_open: bool = true,
    slot_changes: u64 = 0,
    paused: bool = false,
    flip_pause_after_read: bool = false,
    admitted_paused: ?bool = null,
    observed_slots: ?SlotFacts = null,
    transport: bool = false,
    bash: bool = false,
    mcp_available: bool = false,
    mcp_runs: usize = 0,
    mcp_completion: bool = false,
    mcp_completions: usize = 0,
    recover_action: bool = false,
    peer_mail: usize = 0,
    deliver_peer_fence: bool = false,
    recover_retry: bool = false,
    recover_action_fence: bool = false,
    recover_retry_fence: bool = false,
    drive_fence: bool = false,
    bash_admission: Admission = .no_work,
    core_admission: Admission = .no_work,
    retry_admission: Admission = .no_work,
    scheduled_retry: ScheduledRetry = .none,
    deadline_next: ?u64 = null,
    deadline_reads: usize = 0,
    app_expiries: usize = 0,
    line_closes: u64 = 0,
    closed_claims: usize = 0,
    close_during_sweep: ?usize = null,
    cut_off_sweeps: usize = 0,
    cut_offs: usize = 0,
    app_waits: u64 = 1,
    app_due_reads: usize = 0,
    app_dues: []const u64 = &.{},
    unix_ms: ?u64 = 1_000_000,
    work: Work = .{},
    work_fence: bool = false,
    work_scans: usize = 0,
    work_paused: ?bool = null,
    capacity_work: bool = false,
    release_during_scan: bool = false,
    released_credits: usize = 1,
    pending_model_admission: ?PendingModelAdmission = null,
    admission_read_progress: bool = false,
    admission_read_steps: usize = 0,
    new_admission: Admission = .no_work,
    continuation_admission: Admission = .no_work,
    completions_available: usize = 0,
    completions_consumed: usize = 0,
    model_advances: usize = 0,
    model_prep_progress: bool = false,
    bash_prep_advance: i96 = 0,
    last_allowance: Allowance = .{ .bytes = 0, .items = 0 },
    configured_allowance: Allowance = .{ .bytes = 16 * 1024, .items = 64 },
    lifecycle_count: usize = 0,
    reconcile_count: usize = 0,
    controls: u64 = 0,
    live_bash_count: usize = 0,
    bash_prep_count: usize = 0,
    retained_cleanup_count: usize = 0,
    drive_count: usize = 0,
    now_samples: [128]i96 = undefined,
    now_count: usize = 0,
    order: [512]Phase = undefined,
    order_len: usize = 0,
    lifecycle_now: [64]i96 = undefined,
    live_bash_now: [64]i96 = undefined,

    fn loseStore(self: *Recording, phase: Phase) void {
        if (self.lose_at != phase) return;
        self.redo_pending = true;
        self.ending = self.stop_on_loss;
    }

    fn record(self: *Recording, phase: Phase) void {
        self.loseStore(phase);
        self.order[self.order_len] = phase;
        self.order_len += 1;
    }

    fn now(self: *Recording) std.Io.Clock.Timestamp {
        const sample = self.now_ns;
        self.now_samples[self.now_count] = sample;
        self.now_count += 1;
        self.now_ns += self.auto_advance;
        return timestamp(sample);
    }

    fn noteLifecycleOpportunity(self: *Recording) void {
        self.lifecycle_now[self.lifecycle_count] = self.now_ns;
        self.lifecycle_count += 1;
        self.record(.lifecycle);
    }

    fn consumeControlHint(self: *Recording) bool {
        const value = self.hint;
        self.hint = false;
        return value;
    }

    fn releasePauses(self: *Recording) u64 {
        return self.pacing;
    }

    pub fn stagedWrites(self: *const Recording) u64 {
        return self.staged;
    }

    pub fn readyCorrections(self: *const Recording) u64 {
        return self.ready_corrections;
    }

    fn commitGeneration(self: *Recording) u64 {
        self.generation += self.generation_advance;
        return self.generation;
    }

    fn controlGeneration(self: *Recording) u64 {
        return self.controls;
    }

    fn reconcileControls(self: *Recording) void {
        self.record(.reconcile);
        self.reconcile_count += 1;
    }

    fn advanceDurableLaunches(_: *Recording) bool {
        return false;
    }

    fn advanceBashPreparation(self: *Recording) bool {
        self.record(.bash_preparation);
        self.bash_prep_count += 1;
        self.now_ns += self.bash_prep_advance;
        return false;
    }

    fn advanceLiveBash(self: *Recording) bool {
        self.record(.live_bash);
        self.live_bash_now[self.live_bash_count] = self.now_ns;
        self.live_bash_count += 1;
        if (self.mcp_completion) {
            self.mcp_completion = false;
            self.mcp_completions += 1;
            return true;
        }
        return false;
    }

    fn advanceRetainedCleanup(self: *Recording, observed: std.Io.Clock.Timestamp, retry_at: *std.Io.Clock.Timestamp) bool {
        _ = observed;
        _ = retry_at;
        self.record(.retained_cleanup);
        self.retained_cleanup_count += 1;
        return false;
    }

    fn dispatchFenced(self: *const Recording) bool {
        return self.fenced;
    }

    fn redoPending(self: *const Recording) bool {
        return self.redo_pending;
    }

    fn redoLostPass(self: *Recording) bool {
        self.redos += 1;
        self.redo_pending = false;
        return !self.redo_fence;
    }

    fn executionEnding(self: *const Recording) bool {
        return self.ending;
    }

    pub fn closePass(self: *Recording, _: PassEnd) bool {
        self.loseStore(.close);
        self.closes += 1;
        return !self.close_fence;
    }

    fn appCallWaits(self: *const Recording) u64 {
        return self.app_waits;
    }

    fn nextAppCallDue(self: *Recording) error{Fence}!?u64 {
        self.app_due_reads += 1;
        return if (self.app_dues.len == 0) null else self.app_dues[0];
    }

    fn appLineCloses(self: *const Recording) u64 {
        return self.line_closes;
    }

    fn cutOffAppCall(self: *Recording) error{Fence}!bool {
        self.cut_off_sweeps += 1;
        defer if (self.close_during_sweep) |at| if (self.cut_off_sweeps == at) {
            self.line_closes += 1;
            self.closed_claims += 1;
        };
        if (self.closed_claims == 0) return false;
        self.closed_claims -= 1;
        self.cut_offs += 1;
        self.generation += 1;
        return true;
    }

    fn expireAppCall(self: *Recording, now_ms: u64) error{Fence}!bool {
        if (self.app_dues.len == 0 or now_ms < self.app_dues[0]) return false;
        self.app_expiries += 1;
        self.app_dues = self.app_dues[1..];
        self.app_waits += 1;
        self.generation += 1;
        return true;
    }

    fn publishRetryCrossings(self: *Recording, _: u64, now_ms: u64) error{Fence}!DeadlineRead {
        self.deadline_reads += 1;
        if (self.deadline_next) |due| if (now_ms >= due) {
            self.generation += 1;
            self.deadline_next = null;
        };
        return .{ .generation = self.generation, .next = self.deadline_next };
    }

    fn providerConfigured(self: *const Recording) bool {
        return self.provider;
    }

    fn slotChanges(self: *Recording) u64 {
        const facts: SlotFacts = .{ .free = self.free, .bash_open = self.bash_prep_open, .model_open = self.model_prep_open };
        if (self.observed_slots) |observed| {
            if (!std.meta.eql(facts, observed)) self.slot_changes += 1;
        }
        self.observed_slots = facts;
        return self.slot_changes;
    }

    fn dispatchCapacity(self: *const Recording) DispatchCapacity {
        var capacity: DispatchCapacity = .fromFree(self.custody_free orelse self.free, self.mcp_open);
        capacity.bash_open = self.bash_prep_open and self.free != 0;
        return capacity;
    }

    fn freeSlots(self: *const Recording) usize {
        return @min(self.free, self.custody_free orelse self.free);
    }

    fn bashPreparationOpen(self: *const Recording) bool {
        return self.bash_prep_open;
    }

    fn modelPreparationOpen(self: *const Recording) bool {
        return self.model_prep_open;
    }

    fn hasTransport(self: *const Recording) bool {
        return self.transport;
    }

    fn hasBash(self: *const Recording) bool {
        return self.bash;
    }

    fn pollMail(self: *Recording) error{Fence}!bool {
        self.record(.deliver_peer);
        if (self.deliver_peer_fence) return error.Fence;
        if (self.peer_mail == 0) return false;
        self.peer_mail -|= 16;
        return true;
    }

    fn recoverUncertainAction(self: *Recording) error{Fence}!bool {
        self.record(.recover_action);
        if (self.recover_action_fence) return error.Fence;
        return self.recover_action;
    }

    fn recoverExhaustedRetry(self: *Recording) error{Fence}!bool {
        self.record(.recover_retry);
        if (self.recover_retry_fence) return error.Fence;
        return self.recover_retry;
    }

    fn runCoreAction(self: *Recording) Admission {
        if (self.mcp_available and self.dispatchCapacity().includesMcp()) {
            self.mcp_available = false;
            self.mcp_runs += 1;
            return .admitted;
        }
        self.record(.run_core);
        self.ready_corrections += self.core_leaves_out;
        if (self.core_leaves_out != 0) self.work = .{ .core = false, .mcp = false, .message = false, .tool_continuation = false, .retry = false };
        self.core_leaves_out = 0;
        return self.core_admission;
    }

    fn admitBash(self: *Recording) Admission {
        self.record(.admit_bash);
        return self.bash_admission;
    }

    fn admitRetry(self: *Recording) Admission {
        self.record(.admit_retry);
        return self.retry_admission;
    }

    fn scanWork(self: *Recording, paused: bool, capacity: DispatchCapacity) error{Fence}!Work {
        self.work_scans += 1;
        self.work_paused = paused;
        if (self.work_fence) return error.Fence;
        var found = self.work;
        found.mcp = found.mcp and capacity.hasCredit() and capacity.mcp_open;
        if (self.capacity_work) {
            const eligible = capacity.hasCredit();
            found.mcp = found.mcp and eligible;
            found.bash = found.bash and eligible;
        }
        if (self.release_during_scan) {
            self.custody_free = self.released_credits;
            self.release_during_scan = false;
        }
        return found;
    }

    fn scheduledRetry(self: *const Recording) ScheduledRetry {
        return self.scheduled_retry;
    }

    fn unixMilliseconds(self: *const Recording) ?u64 {
        return self.unix_ms;
    }

    fn turnsPaused(self: *Recording) bool {
        const paused = self.paused;
        if (self.flip_pause_after_read) self.paused = !paused;
        return paused;
    }

    fn pendingModelAdmission(self: *const Recording) ?PendingModelAdmission {
        return self.pending_model_admission;
    }

    fn advanceModelAdmission(self: *Recording) bool {
        self.loseStore(.preflight);
        if (self.pending_model_admission == null) return false;
        self.admission_read_steps += 1;
        return self.admission_read_progress;
    }

    fn admitNewModel(self: *Recording, paused: bool) Admission {
        self.record(.admit_new);
        self.admitted_paused = paused;
        return self.new_admission;
    }

    fn admitToolContinuation(self: *Recording) Admission {
        self.record(.admit_continuation);
        return self.continuation_admission;
    }

    fn driveTransport(self: *Recording) error{Fence}!void {
        self.record(.drive);
        self.drive_count += 1;
        if (self.drive_fence) return error.Fence;
    }

    fn responseGroup(self: *Recording) *Group {
        return &self.group;
    }

    fn storeFenced(self: *const Recording) bool {
        return self.fenced;
    }

    const settleResponses = serviceCompletions;

    fn serviceCompletions(self: *Recording) bool {
        self.record(.completion);
        const before = self.completions_available;
        while (self.group.remaining() != 0 and self.completions_available != 0) {
            self.completions_available -= 1;
            self.completions_consumed += 1;
            self.group.settledResponse();
        }
        return before != self.completions_available;
    }

    fn modelPreparationAllowance(self: *const Recording) Allowance {
        return self.configured_allowance;
    }

    fn advanceModelPreparation(self: *Recording, bytes: usize, items: usize) bool {
        self.record(.model_preparation);
        self.last_allowance = .{ .bytes = bytes, .items = items };
        self.model_advances += 1;
        return self.model_prep_progress;
    }

    fn count(self: *const Recording, phase: Phase) usize {
        var total: usize = 0;
        for (self.order[0..self.order_len]) |entry| {
            if (entry == phase) total += 1;
        }
        return total;
    }

    fn indexOf(self: *const Recording, phase: Phase, occurrence: usize) usize {
        var seen: usize = 0;
        for (self.order[0..self.order_len], 0..) |entry, index| {
            if (entry != phase) continue;
            if (seen == occurrence) return index;
            seen += 1;
        }
        unreachable;
    }
};

fn idle() Recording {
    return .{
        .provider = false,
        .free = 1,
        .bash_prep_open = false,
        .model_prep_open = true,
    };
}

test "a pass redoes a lost connection's work first, closes its group last, and stops when either fences" {
    const Case = struct { redo: bool, redo_fence: bool, close_fence: bool, redos: usize, outcome: std.meta.Tag(Outcome), lifecycle: bool };
    const cases = [_]Case{
        .{ .redo = false, .redo_fence = false, .close_fence = false, .redos = 0, .outcome = .wait, .lifecycle = true },
        .{ .redo = true, .redo_fence = false, .close_fence = false, .redos = 1, .outcome = .wait, .lifecycle = true },
        .{ .redo = true, .redo_fence = true, .close_fence = false, .redos = 1, .outcome = .terminate, .lifecycle = false },
        .{ .redo = false, .redo_fence = false, .close_fence = true, .redos = 0, .outcome = .terminate, .lifecycle = true },
    };
    for (cases) |case| {
        var context = idle();
        context.redo_pending = case.redo;
        context.redo_fence = case.redo_fence;
        context.close_fence = case.close_fence;
        var state: State = .{};
        try std.testing.expectEqual(case.outcome, std.meta.activeTag(run(&state, &context)));
        try std.testing.expectEqual(case.redos, context.redos);
        try std.testing.expectEqual(case.lifecycle, context.lifecycle_count != 0);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.lifecycle)), context.closes);
    }
}

test "finish closes each ready response group until empty, fenced or awaiting redo" {
    const Case = struct {
        ready: usize = 17,
        fenced: bool = false,
        redo: bool = false,
        lose_on_close: bool = false,
        close_fence: bool = false,
        left: usize,
        closes: usize,
    };
    for ([_]Case{
        .{ .ready = 0, .left = 0, .closes = 0 },
        .{ .left = 0, .closes = 2 },
        .{ .fenced = true, .left = 17, .closes = 0 },
        .{ .redo = true, .left = 17, .closes = 0 },
        .{ .lose_on_close = true, .left = 1, .closes = 1 },
        .{ .close_fence = true, .left = 1, .closes = 1 },
    }) |case| {
        var context = idle();
        context.completions_available = case.ready;
        context.fenced = case.fenced;
        context.redo_pending = case.redo;
        context.lose_at = if (case.lose_on_close) .close else null;
        context.close_fence = case.close_fence;
        finish(&context);
        try std.testing.expectEqual(case.left, context.completions_available);
        try std.testing.expectEqual(case.closes, context.closes);
    }
}

test "busy passes without responses share one group up to the cap, and the first idle or ending pass closes it" {
    var context = idle();
    context.model_prep_progress = true;
    var state: State = .{};
    for (1..Group.limit) |_| try std.testing.expectEqual(Outcome.continue_immediately, run(&state, &context));
    try std.testing.expectEqual(@as(usize, 0), context.closes);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.closes);
    _ = run(&state, &context);
    context.ending = true;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.closes);
    context.ending = false;
    _ = run(&state, &context);
    context.model_prep_progress = false;
    try std.testing.expect(run(&state, &context) != .continue_immediately);
    try std.testing.expectEqual(@as(usize, 3), context.closes);
    try std.testing.expectEqual(@as(u8, 0), context.group.used);
}

test "a group budgets responses across passes and services lifecycle between full batches" {
    var context = idle();
    var state: State = .{};
    const Step = struct { ready: usize, consumed: usize, closes: usize };
    for ([_]Step{
        .{ .ready = 6, .consumed = 6, .closes = 0 },
        .{ .ready = 9, .consumed = 15, .closes = 0 },
        .{ .ready = 18, .consumed = 16, .closes = 1 },
        .{ .ready = 0, .consumed = 32, .closes = 2 },
        .{ .ready = 0, .consumed = 33, .closes = 2 },
    }) |step| {
        context.completions_available += step.ready;
        const lifecycle_before = context.lifecycle_count;
        try std.testing.expectEqual(Outcome.continue_immediately, run(&state, &context));
        try std.testing.expectEqual(step.consumed, context.completions_consumed);
        try std.testing.expectEqual(step.closes, context.closes);
        try std.testing.expectEqual(lifecycle_before + 3, context.lifecycle_count);
    }
}

test "one production turn advances model preparation once with the configured allowance" {
    var context = idle();
    context.model_prep_open = false;
    context.configured_allowance = .{ .bytes = 32, .items = 4 };
    var state: State = .{};
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.model_advances);
    try std.testing.expectEqual(@as(usize, 32), context.last_allowance.bytes);
    try std.testing.expectEqual(@as(usize, 4), context.last_allowance.items);
}

test "large preparation requires a later turn rather than draining inside one turn" {
    var context = idle();
    context.model_prep_open = false;
    var state: State = .{};
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.model_advances);
    try std.testing.expectEqual(@as(usize, 6), context.lifecycle_count);
}

test "lifecycle service still runs when admission, completion, and preparation all make progress" {
    var context = Recording{
        .provider = true,
        .free = 1,
        .completions_available = 2,
        .new_admission = .admitted,
        .configured_allowance = .{ .bytes = 8, .items = 1 },
    };
    var state: State = .{};
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 3), context.lifecycle_count);
    try std.testing.expect(context.indexOf(.lifecycle, 0) < context.indexOf(.admit_new, 0));
    try std.testing.expect(context.indexOf(.lifecycle, 1) < context.indexOf(.completion, 0));
    try std.testing.expect(context.indexOf(.lifecycle, 2) < context.indexOf(.model_preparation, 0));
    try std.testing.expectEqual(@as(usize, 1), context.count(.completion));
    try std.testing.expectEqual(@as(usize, 1), context.count(.model_preparation));
}

test "progress from an earlier phase cannot skip a later lifecycle service" {
    var context = Recording{
        .provider = true,
        .free = 1,
        .new_admission = .admitted,
        .completions_available = 1,
    };
    var state: State = .{};
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_new));
    try std.testing.expectEqual(@as(usize, 3), context.count(.live_bash));
    try std.testing.expectEqual(@as(usize, 3), context.count(.retained_cleanup));
}

test "immediate runnable work selects continuation rather than an idle wait" {
    var context = idle();
    context.completions_available = 1;
    var state: State = .{};
    try std.testing.expectEqual(Outcome.continue_immediately, run(&state, &context));

    context = idle();
    context.model_prep_open = false;
    context.model_prep_progress = true;
    try std.testing.expectEqual(Outcome.continue_immediately, run(&state, &context));
}

test "true idle work selects a wait rather than spinning" {
    var context = idle();
    var state: State = .{};
    try std.testing.expectEqual(Outcome{ .wait = .idle }, run(&state, &context));
    context.bash = true;
    try std.testing.expectEqual(Outcome{ .wait = .bash }, run(&state, &context));
    context.transport = true;
    try std.testing.expectEqual(Outcome{ .wait = .transport }, run(&state, &context));
}

test "controls reconcile on a hint or a moved control generation only" {
    var context = idle();
    var state: State = .{};
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 0), context.reconcile_count);
    context.generation += 5;
    context.now_ns += std.time.ns_per_s;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 0), context.reconcile_count);
    context.hint = true;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.reconcile_count);
    context.controls += 1;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.reconcile_count);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.reconcile_count);
}

test "uncertain Action recovery scans until one scan finds none" {
    var context = idle();
    context.recover_action = true;
    var state: State = .{};
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.count(.recover_action));
    context.recover_action = false;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 3), context.count(.recover_action));
    context.free = 2;
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 3), context.count(.recover_action));
}

test "live Bash observes a later clock than Bash preparation in the same lifecycle service" {
    var context = idle();
    context.now_ns = 100;
    context.auto_advance = 0;
    context.bash_prep_advance = 5;
    var state: State = .{};
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(i96, 105), context.live_bash_now[0]);
    try std.testing.expectEqual(@as(i96, 110), context.live_bash_now[1]);
    try std.testing.expectEqual(@as(i96, 115), context.live_bash_now[2]);
}

test "each lifecycle service observes a later clock than earlier bounded work" {
    var context = Recording{
        .now_ns = 99,
        .auto_advance = 2,
        .provider = true,
        .free = 1,
        .new_admission = .admitted,
        .completions_available = 1,
    };
    var state: State = .{};
    _ = run(&state, &context);
    try std.testing.expect(context.lifecycle_now[1] > context.lifecycle_now[0]);
    try std.testing.expect(context.lifecycle_now[2] > context.lifecycle_now[1]);
    try std.testing.expect(context.indexOf(.live_bash, 1) > context.indexOf(.admit_new, 0));
    try std.testing.expect(context.indexOf(.live_bash, 2) > context.indexOf(.completion, 0));
}

test "sustained messages cannot starve a tool continuation after preparation reopens" {
    var state: State = .{};
    var first = Recording{ .new_admission = .admitted, .continuation_admission = .admitted };
    _ = run(&state, &first);
    try std.testing.expectEqual(@as(usize, 1), first.count(.admit_new));

    var closed = Recording{ .model_prep_open = false, .bash_admission = .admitted };
    _ = run(&state, &closed);
    var reopened = Recording{ .new_admission = .admitted, .continuation_admission = .admitted };
    _ = run(&state, &reopened);
    try std.testing.expectEqual(@as(usize, 1), reopened.count(.admit_continuation));
    try std.testing.expectEqual(@as(usize, 0), reopened.count(.admit_new));
}

test "rolled back retry admission does not suppress other kinds or lose preference" {
    var context = Recording{
        .provider = true,
        .free = 1,
        .retry_admission = .retry_later,
        .new_admission = .admitted,
    };
    var state: State = .{};
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.count(.recover_retry));
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_retry));
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_new));

    context.retry_admission = .admitted;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.count(.admit_retry));
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_new));
}

fn discoveryCapacity() !void {
    var context = Recording{
        .now_ns = std.time.ns_per_s,
        .provider = true,
        .free = 0,
        .retry_admission = .admitted,
        .new_admission = .admitted,
    };
    var state: State = .{ .capacity_was_full = false, .last_retry_poll = timestamp(0) };
    _ = run(&state, &context);
    try std.testing.expect(state.capacity_was_full);
    try std.testing.expectEqual(@as(usize, 0), context.count(.admit_retry));

    context.free = 1;
    context.order_len = 0;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_retry));
    try std.testing.expectEqual(@as(usize, 0), context.count(.admit_new));
}

test "occupied model preparation skips retry and new-model admission" {
    var context = Recording{
        .provider = true,
        .free = 1,
        .model_prep_open = false,
        .retry_admission = .admitted,
        .new_admission = .admitted,
    };
    var state: State = .{};
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 0), context.count(.admit_retry));
    try std.testing.expectEqual(@as(usize, 0), context.count(.admit_new));
}

test "Bash admission uses a free slot without sharing the model-preparation quota" {
    var context = Recording{
        .provider = true,
        .free = 1,
        .model_prep_open = false,
        .bash_admission = .admitted,
        .new_admission = .admitted,
    };
    var state: State = .{};
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_bash));
    try std.testing.expectEqual(@as(usize, 3), context.count(.bash_preparation));
    try std.testing.expectEqual(@as(usize, 1), context.count(.model_preparation));
}

test "peer delivery drains up to 16 messages before recovery and admission and a fence ends the pass" {
    for ([_]usize{ 0, 1, 2, 15, 16, 17, 34 }) |queued| {
        var context = Recording{ .new_admission = .admitted, .peer_mail = queued };
        var state: State = .{};
        try std.testing.expectEqual(Outcome.continue_immediately, run(&state, &context));
        const probes = 1;
        try std.testing.expectEqual(probes, context.count(.deliver_peer));
        const last = context.indexOf(.deliver_peer, probes - 1);
        try std.testing.expect(last < context.indexOf(.recover_action, 0));
        try std.testing.expect(last < context.indexOf(.run_core, 0));
        try std.testing.expect(last < context.indexOf(.admit_bash, 0));
        try std.testing.expect(last < context.indexOf(.admit_new, 0));
        try std.testing.expectEqual(queued -| 16, context.peer_mail);
    }
    var draining = idle();
    draining.peer_mail = 34;
    var state: State = .{};
    for ([_]usize{ 18, 2, 0 }) |remaining| {
        try std.testing.expectEqual(Outcome.continue_immediately, run(&state, &draining));
        try std.testing.expectEqual(remaining, draining.peer_mail);
    }
    try std.testing.expect(run(&state, &draining) == .wait);
    var fenced = Recording{ .free = 1, .core_admission = .admitted, .deliver_peer_fence = true };
    var fresh: State = .{};
    try std.testing.expectEqual(Outcome.terminate, run(&fresh, &fenced));
    try std.testing.expectEqual(@as(usize, 0), fenced.count(.recover_action));
    try std.testing.expectEqual(@as(usize, 0), fenced.count(.run_core));
}

test "a core tool call runs with no free slot, and its scan waits for a commit" {
    var context = Recording{ .free = 0, .core_admission = .admitted, .generation_advance = 0 };
    var state: State = .{};
    try std.testing.expectEqual(Outcome.continue_immediately, run(&state, &context));
    try std.testing.expectEqual(@as(usize, 1), context.count(.run_core));
    try std.testing.expectEqual(@as(usize, 0), context.count(.admit_bash));
    context.core_admission = .no_work;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.count(.run_core));
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.count(.run_core));
}

test "a fenced recover does not launch later work in the same turn" {
    var context = Recording{
        .provider = true,
        .free = 1,
        .recover_action_fence = true,
        .new_admission = .admitted,
        .completions_available = 2,
        .transport = true,
    };
    var state: State = .{};
    try std.testing.expectEqual(Outcome.terminate, run(&state, &context));
    try std.testing.expectEqual(@as(usize, 0), context.count(.admit_new));
    try std.testing.expectEqual(@as(usize, 0), context.count(.completion));
    try std.testing.expectEqual(@as(usize, 0), context.drive_count);
    try std.testing.expectEqual(@as(usize, 1), context.lifecycle_count);
}

test "admission scans rerun only after a commit, a released slot or a reopened preparation" {
    var context = Recording{ .provider = true, .free = 1, .generation_advance = 0 };
    var state: State = .{};
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_bash));
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_new));
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_continuation));
    context.generation += 1;
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.count(.admit_new));
    context.free = 2;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 3), context.count(.admit_new));
    context.model_prep_open = false;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 4), context.count(.admit_bash));
    try std.testing.expectEqual(@as(usize, 3), context.count(.admit_new));
    context.model_prep_open = true;
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 4), context.count(.admit_new));
    try std.testing.expectEqual(@as(usize, 4), context.count(.admit_continuation));
    try std.testing.expectEqual(@as(usize, 5), context.count(.admit_bash));
    context.bash_prep_open = false;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 5), context.count(.admit_new));
    context.bash_prep_open = true;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 6), context.count(.admit_bash));
}

fn discoveryChanges() !void {
    var context = Recording{ .provider = true, .free = 1, .generation_advance = 0 };
    var state: State = .{};
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_new));
    context.slot_changes += 1;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.count(.admit_bash));
    try std.testing.expectEqual(@as(usize, 2), context.count(.admit_new));
    try std.testing.expectEqual(@as(usize, 2), context.count(.admit_continuation));
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.count(.admit_new));
    context.generation += 1;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 3), context.count(.admit_bash));
    try std.testing.expectEqual(@as(usize, 3), context.count(.admit_new));
    try std.testing.expectEqual(@as(usize, 3), context.count(.admit_continuation));
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 3), context.count(.admit_new));
}

test "L1 S4b a staged write reruns the work read with no commit" {
    var context = Recording{ .provider = true, .free = 1, .generation_advance = 0 };
    var state: State = .{};
    _ = run(&state, &context);
    _ = run(&state, &context);
    const scans = context.work_scans;
    const messages = context.count(.admit_new);
    _ = run(&state, &context);
    try std.testing.expectEqual(scans, context.work_scans);
    try std.testing.expectEqual(messages, context.count(.admit_new));
    context.staged += 1;
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expect(context.work_scans > scans);
}

test "a chat left out during a core call pick reruns the work read, and the next call starts with no commit" {
    for ([_][2]Kind{ .{ .bash, .message }, .{ .message, .bash } }) |order| {
        var context: Recording = .{ .provider = true, .free = 1, .generation_advance = 0, .core_leaves_out = 1, .work = .{ .bash = false, .mcp = false, .message = false, .tool_continuation = false, .retry = false } };
        var state: State = .{};
        for (order, 0..) |kind, at| {
            const held = std.mem.indexOfScalar(Kind, &state.preference, kind).?;
            std.mem.swap(Kind, &state.preference[at], &state.preference[held]);
        }
        try std.testing.expectEqual(Outcome.continue_immediately, run(&state, &context));
        context.bash_admission = .admitted;
        _ = run(&state, &context);
        try std.testing.expectEqual(@as(usize, 2), context.work_scans);
        try std.testing.expectEqual(1, context.count(.admit_bash));
    }
}

test "a pause or resume reruns the message scan with no commit" {
    var context = Recording{ .provider = true, .free = 1, .generation_advance = 0 };
    var state: State = .{};
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_new));
    context.paused = true;
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.count(.admit_new));
    context.paused = false;
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 3), context.count(.admit_new));
}

test "a rate-limit pause that starts, lifts or ends reruns the work read and every model scan with no commit" {
    var context = Recording{ .provider = true, .free = 1, .generation_advance = 0 };
    var state: State = .{};
    _ = run(&state, &context);
    _ = run(&state, &context);
    const scans = context.work_scans;
    const messages = context.count(.admit_new);
    const continuations = context.count(.admit_continuation);
    for (0..3) |change| {
        context.pacing += 1;
        _ = run(&state, &context);
        _ = run(&state, &context);
        try std.testing.expectEqual(scans + change + 1, context.work_scans);
        try std.testing.expectEqual(messages + change + 1, context.count(.admit_new));
        try std.testing.expectEqual(continuations + change + 1, context.count(.admit_continuation));
    }
}

test "the message scan and its cache key use one pause snapshot" {
    var context = Recording{ .provider = true, .free = 1, .generation_advance = 0, .flip_pause_after_read = true };
    var state: State = .{};
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(?bool, false), context.admitted_paused);
    try std.testing.expect(context.paused);
}

test "an admission that must retry later keeps scanning without a commit" {
    var context = Recording{ .provider = true, .free = 1, .generation_advance = 0, .continuation_admission = .retry_later };
    var state: State = .{};
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.count(.admit_continuation));
    try std.testing.expectEqual(@as(usize, 2), context.count(.admit_new));
    context.continuation_admission = .no_work;
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 3), context.count(.admit_continuation));
}

fn discoveryAbsent() !void {
    var context = Recording{ .provider = true, .free = 1, .generation_advance = 0, .auto_advance = 0, .work = .{ .retry = false } };
    var state: State = .{};
    _ = run(&state, &context);
    context.generation += 1;
    context.slot_changes += 1;
    context.now_ns += 10 * retry_poll_interval_ns;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 0), context.count(.recover_retry));
    try std.testing.expectEqual(@as(usize, 0), context.count(.admit_retry));
    context.work.retry = true;
    context.generation += 1;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.count(.recover_retry));
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_retry));
}

fn discoveryRetry() !void {
    var context = Recording{ .provider = true, .free = 1, .generation_advance = 0, .auto_advance = 0 };
    var state: State = .{};
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.count(.recover_retry));
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_retry));
    context.now_ns += 10 * retry_poll_interval_ns;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.count(.recover_retry));
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_retry));
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_new));
    context.generation += 1;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.count(.recover_retry));
    try std.testing.expectEqual(@as(usize, 2), context.count(.admit_retry));
    context.slot_changes += 1;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.count(.recover_retry));
    context.now_ns += retry_poll_interval_ns;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 3), context.count(.recover_retry));
    try std.testing.expectEqual(@as(usize, 3), context.count(.admit_retry));
    context.scheduled_retry = .{ .at_unix_ms = context.unix_ms.? + 5_000 };
    context.generation += 1;
    context.now_ns += retry_poll_interval_ns;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 4), context.count(.admit_retry));
    context.now_ns += 10 * retry_poll_interval_ns;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 4), context.count(.admit_retry));
    context.unix_ms.? -= 60_000;
    context.now_ns += retry_poll_interval_ns;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 4), context.count(.admit_retry));
    context.unix_ms.? += 65_000;
    context.now_ns += retry_poll_interval_ns;
    context.retry_admission = .admitted;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 5), context.count(.recover_retry));
    try std.testing.expectEqual(@as(usize, 5), context.count(.admit_retry));
}

fn discoveryClock() !void {
    var context = Recording{ .provider = true, .free = 1, .generation_advance = 0, .auto_advance = 0 };
    context.scheduled_retry = .{ .at_unix_ms = context.unix_ms.? + 5_000 };
    var state: State = .{};
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_retry));
    context.now_ns += retry_poll_interval_ns;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_retry));
    const readable = context.unix_ms;
    context.unix_ms = null;
    context.now_ns += retry_poll_interval_ns;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.count(.admit_retry));
    context.unix_ms = readable.? - 60_000;
    context.now_ns += retry_poll_interval_ns;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.count(.admit_retry));
    context.generation += 1;
    context.now_ns += retry_poll_interval_ns;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 3), context.count(.admit_retry));
}

test "a retry admission that ran no scan keeps the retry scans due" {
    var context = Recording{ .provider = true, .free = 1, .generation_advance = 0, .auto_advance = 0, .scheduled_retry = .unknown };
    var state: State = .{};
    _ = run(&state, &context);
    context.now_ns += retry_poll_interval_ns;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.count(.recover_retry));
    try std.testing.expectEqual(@as(usize, 2), context.count(.admit_retry));
}

test "one work read per commit or pause says which scans run" {
    var context = Recording{ .provider = true, .free = 1, .generation_advance = 0, .work = .{ .core = false, .mcp = false, .bash = false, .message = false, .tool_continuation = false } };
    var state: State = .{};
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.work_scans);
    try std.testing.expectEqual(@as(usize, 0), context.count(.run_core));
    try std.testing.expectEqual(@as(usize, 0), context.count(.admit_bash));
    try std.testing.expectEqual(@as(usize, 0), context.count(.admit_new));
    try std.testing.expectEqual(@as(usize, 0), context.count(.admit_continuation));
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_retry));
    context.slot_changes += 1;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.work_scans);
    try std.testing.expectEqual(@as(usize, 0), context.count(.admit_new));
    context.generation += 1;
    context.work.message = true;
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 2), context.work_scans);
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_new));
    try std.testing.expectEqual(@as(usize, 0), context.count(.admit_bash));
    try std.testing.expectEqual(@as(usize, 0), context.count(.run_core));
    context.paused = true;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 3), context.work_scans);
    try std.testing.expectEqual(@as(?bool, true), context.work_paused);
    try std.testing.expectEqual(@as(usize, 2), context.count(.admit_new));
    context.generation += 1;
    context.work = .{ .core = false, .mcp = true, .bash = false, .message = false, .tool_continuation = false };
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.count(.run_core));
}

test "a kind that stays named keeps its own empty-scan rule within one work read" {
    var context = Recording{ .provider = true, .free = 1, .generation_advance = 0 };
    var state: State = .{};
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.work_scans);
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_new));
    context.slot_changes += 1;
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.work_scans);
    try std.testing.expectEqual(@as(usize, 2), context.count(.admit_new));
}

test "a work read that fails ends the turn before any scan" {
    var context = Recording{ .provider = true, .free = 1, .work_fence = true, .new_admission = .admitted };
    var state: State = .{};
    try std.testing.expectEqual(Outcome.terminate, run(&state, &context));
    try std.testing.expectEqual(@as(usize, 0), context.count(.run_core));
    try std.testing.expectEqual(@as(usize, 0), context.count(.admit_new));
}

test "MCP completion progresses at full ordinary custody without admitting another call" {
    var state: State = .{};
    var context: Recording = .{ .free = 1, .custody_free = 0, .provider = false, .mcp_completion = true, .mcp_available = true, .work = .{ .core = false, .mcp = true, .bash = false, .message = false, .tool_continuation = false, .retry = false } };
    try std.testing.expect(run(&state, &context) == .continue_immediately);
    try std.testing.expectEqual(@as(usize, 1), context.mcp_completions);
    try std.testing.expectEqual(@as(usize, 0), context.mcp_runs);
    try std.testing.expectEqual(@as(usize, 0), context.count(.run_core));
}

test "MCP completion and core calls both progress at full ordinary custody" {
    var state: State = .{};
    var context: Recording = .{ .free = 1, .custody_free = 0, .provider = false, .mcp_completion = true, .mcp_available = true, .core_admission = .admitted };
    try std.testing.expect(run(&state, &context) == .continue_immediately);
    try std.testing.expectEqual(@as(usize, 1), context.mcp_completions);
    try std.testing.expectEqual(@as(usize, 0), context.mcp_runs);
    try std.testing.expectEqual(@as(usize, 1), context.count(.run_core));
}

test "an empty MCP core work scan waits for a commit before admission resumes" {
    var context = Recording{ .free = 1, .provider = false, .generation_advance = 0, .auto_advance = 0 };
    var state: State = .{};
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.count(.run_core));
    context.mcp_available = true;
    _ = run(&state, &context);
    _ = run(&state, &context);
    try std.testing.expectEqual(@as(usize, 1), context.count(.run_core));
    try std.testing.expectEqual(@as(usize, 0), context.mcp_runs);
    context.generation += 1;
    try std.testing.expect(run(&state, &context) == .continue_immediately);
    try std.testing.expectEqual(@as(usize, 1), context.mcp_runs);
    context.mcp_available = true;
    try std.testing.expect(run(&state, &context) == .continue_immediately);
    try std.testing.expectEqual(@as(usize, 2), context.mcp_runs);
}

test "ordinary custody and MCP local availability invalidate only affected dispatch caches" {
    var context: Recording = .{ .free = 1, .custody_free = 0, .generation_advance = 0, .auto_advance = 0, .provider = false, .work = .{ .core = false, .mcp = true, .bash = false, .message = false, .tool_continuation = false, .retry = false } };
    var state: State = .{};
    for (0..2) |_| try std.testing.expect(run(&state, &context) == .wait);
    try std.testing.expectEqual(@as(usize, 1), context.work_scans);
    try std.testing.expectEqual(@as(usize, 0), context.count(.run_core));
    context.custody_free = 1;
    context.mcp_available = true;
    try std.testing.expect(run(&state, &context) == .continue_immediately);
    try std.testing.expectEqual(@as(usize, 1), context.mcp_runs);
    context.mcp_open = false;
    context.mcp_available = true;
    try std.testing.expect(run(&state, &context) == .wait);
    const scans = context.work_scans;
    _ = run(&state, &context);
    try std.testing.expectEqual(scans, context.work_scans);
    context.mcp_open = true;
    try std.testing.expect(run(&state, &context) == .continue_immediately);
    try std.testing.expectEqual(@as(usize, 2), context.mcp_runs);
    try std.testing.expectEqual(@as(u64, 0), context.generation);
    try std.testing.expectEqual(@as(u64, 0), context.slot_changes);
}

test "ordinary custody release admits finite work while MCP remains locally full" {
    var context: Recording = .{ .free = 1, .custody_free = 0, .mcp_open = false, .generation_advance = 0, .auto_advance = 0, .new_admission = .admitted, .work = .{ .core = false, .mcp = false, .bash = false, .message = true, .tool_continuation = false, .retry = false } };
    var state: State = .{};
    for (0..2) |_| try std.testing.expect(run(&state, &context) == .wait);
    try std.testing.expectEqual(@as(usize, 0), context.count(.admit_new));
    try std.testing.expect(!context.dispatchCapacity().includesMcp());
    context.custody_free = 1;
    try std.testing.expect(!context.dispatchCapacity().includesMcp());
    try std.testing.expect(run(&state, &context) == .continue_immediately);
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_new));
    try std.testing.expectEqual(@as(usize, 2), context.work_scans);
    try std.testing.expectEqual(@as(u64, 0), context.generation);
    try std.testing.expectEqual(@as(u64, 0), context.slot_changes);
}

test "ordinary custody snapshot is not relabeled after cleanup during its scan" {
    var context: Recording = .{ .free = 1, .custody_free = 0, .generation_advance = 0, .auto_advance = 0, .provider = false, .release_during_scan = true, .mcp_available = true, .work = .{ .core = false, .mcp = true, .bash = false, .message = false, .tool_continuation = false, .retry = false } };
    var state: State = .{};
    try std.testing.expect(run(&state, &context) == .wait);
    try std.testing.expectEqual(@as(usize, 0), context.mcp_runs);
    try std.testing.expect(run(&state, &context) == .continue_immediately);
    try std.testing.expectEqual(@as(usize, 2), context.work_scans);
    try std.testing.expectEqual(@as(usize, 1), context.mcp_runs);
}

test "dispatch resource snapshots invalidate blocked work and core caches without commits" {
    {
        var context: Recording = .{
            .generation_advance = 0,
            .auto_advance = 0,
            .provider = false,
            .free = 0,
            .custody_free = 0,
            .capacity_work = true,
            .work = .{ .core = false, .mcp = true, .bash = false, .message = false, .tool_continuation = false, .retry = false },
        };
        var state: State = .{};
        for (0..2) |_| try std.testing.expect(run(&state, &context) == .wait);
        try std.testing.expectEqual(@as(usize, 1), context.work_scans);
        try std.testing.expectEqual(@as(usize, 0), context.count(.run_core));
        context.custody_free = 1;
        context.mcp_available = true;
        const result = run(&state, &context);
        try std.testing.expectEqual(.continue_immediately, result);
        try std.testing.expectEqual(@as(usize, 1), context.mcp_runs);
        context.mcp_available = true;
        context.mcp_open = false;
        try std.testing.expect(run(&state, &context) == .wait);
        const scans = context.work_scans;
        _ = run(&state, &context);
        try std.testing.expectEqual(scans, context.work_scans);
        context.mcp_open = true;
        try std.testing.expect(run(&state, &context) == .continue_immediately);
        try std.testing.expectEqual(@as(usize, 2), context.mcp_runs);
        try std.testing.expectEqual(@as(u64, 0), context.generation);
        try std.testing.expectEqual(@as(u64, 0), context.slot_changes);
    }
}

test "a dispatch snapshot is not relabeled when custody releases during its scan" {
    var context: Recording = .{
        .generation_advance = 0,
        .auto_advance = 0,
        .provider = false,
        .free = 0,
        .custody_free = 0,
        .capacity_work = true,
        .release_during_scan = true,
        .released_credits = 2,
        .mcp_available = true,
        .work = .{ .core = false, .mcp = true, .bash = false, .message = false, .tool_continuation = false, .retry = false },
    };
    var state: State = .{};
    try std.testing.expect(run(&state, &context) == .wait);
    try std.testing.expectEqual(@as(usize, 0), context.mcp_runs);
    try std.testing.expect(run(&state, &context) == .continue_immediately);
    try std.testing.expectEqual(@as(usize, 2), context.work_scans);
    try std.testing.expectEqual(@as(usize, 1), context.mcp_runs);
}

test "pending admission work yields a service turn without rotating or becoming idle" {
    for ([_]bool{ false, true }) |continuation| {
        var context: Recording = .{
            .generation_advance = 0,
            .new_admission = if (continuation) .no_work else .progress,
            .continuation_admission = if (continuation) .progress else .no_work,
        };
        var state: State = .{};
        const preference = state.preference;
        const phase: Phase = if (continuation) .admit_continuation else .admit_new;
        for (0..3) |turn| {
            try std.testing.expectEqual(Outcome.continue_immediately, run(&state, &context));
            try std.testing.expectEqual(preference, state.preference);
            try std.testing.expect(state.idle_admission == null);
            try std.testing.expectEqual(turn + 1, context.count(phase));
            try std.testing.expectEqual(3 * (turn + 1), context.lifecycle_count);
            try std.testing.expectEqual(turn + 1, context.count(.completion));
            try std.testing.expectEqual(turn + 1, context.model_advances);
        }
        if (continuation) context.continuation_admission = .admitted else context.new_admission = .admitted;
        try std.testing.expectEqual(Outcome.continue_immediately, run(&state, &context));
        try std.testing.expectEqual(if (continuation) Kind.tool_continuation else Kind.message, state.preference[3]);
    }
}

test "pending admission reads progress with full capacity and stale discovery hints" {
    var context: Recording = .{
        .generation_advance = 0,
        .free = 0,
        .pending_model_admission = .message,
        .admission_read_progress = true,
        .new_admission = .progress,
        .work = .{ .core = false, .mcp = false, .bash = false, .message = false, .tool_continuation = false, .retry = false },
    };
    var state: State = .{};
    const preference = state.preference;
    try std.testing.expectEqual(Outcome.continue_immediately, run(&state, &context));
    try std.testing.expectEqual(@as(usize, 1), context.admission_read_steps);
    try std.testing.expectEqual(@as(usize, 0), context.count(.admit_new));
    try std.testing.expectEqual(preference, state.preference);
    try std.testing.expectEqual(@as(usize, 3), context.lifecycle_count);
    context.free = 1;
    try std.testing.expectEqual(Outcome.continue_immediately, run(&state, &context));
    try std.testing.expectEqual(@as(usize, 2), context.admission_read_steps);
    try std.testing.expectEqual(@as(usize, 1), context.count(.admit_new));
    try std.testing.expectEqual(preference, state.preference);
    try std.testing.expect(state.idle_admission == null);
}

test "EXR-34 discovery_wakeup" {
    try discoveryCapacity();
    try discoveryChanges();
    try discoveryAbsent();
    try discoveryRetry();
    try discoveryClock();
    for ([_]usize{ 0, 1 }) |free| {
        var context = Recording{ .free = free, .generation_advance = 0, .auto_advance = 0, .deadline_next = 1_000_005 };
        context.work.retry_waiting = true;
        var state: State = .{};
        _ = run(&state, &context);
        _ = run(&state, &context);
        try std.testing.expectEqual(@as(usize, 1), context.deadline_reads);
        context.unix_ms = 1_000_004;
        _ = run(&state, &context);
        try std.testing.expectEqual(@as(usize, 1), context.deadline_reads);
        context.unix_ms = 1_000_005;
        _ = run(&state, &context);
        try std.testing.expectEqual(@as(usize, 2), context.deadline_reads);
        try std.testing.expectEqual(@as(u64, 1), context.generation);
        _ = run(&state, &context);
        try std.testing.expectEqual(@as(usize, 2), context.deadline_reads);
    }
}

test "closed lines' claims are swept once per close count, and a close during a sweep sweeps again" {
    const Case = struct { closes: u64, claims: usize, close_during: ?usize = null, passes: usize, cut_offs: usize, sweeps: usize };
    for ([_]Case{
        .{ .closes = 0, .claims = 0, .passes = 3, .cut_offs = 0, .sweeps = 0 },
        .{ .closes = 1, .claims = 0, .passes = 3, .cut_offs = 0, .sweeps = 1 },
        .{ .closes = 1, .claims = 2, .passes = 5, .cut_offs = 2, .sweeps = 3 },
        .{ .closes = 1, .claims = 0, .close_during = 1, .passes = 5, .cut_offs = 1, .sweeps = 3 },
    }) |case| {
        var state: State = .{};
        var context = Recording{ .line_closes = case.closes, .closed_claims = case.claims, .close_during_sweep = case.close_during };
        for (0..case.passes) |_| _ = run(&state, &context);
        try std.testing.expectEqual(case.cut_offs, context.cut_offs);
        try std.testing.expectEqual(case.sweeps, context.cut_off_sweeps);
    }
}

test "app call deadlines are read once per wait change and each passed wait ends once" {
    const Case = struct { dues: []const u64, now: ?u64, passes: usize, expiries: usize, reads: usize };
    for ([_]Case{
        .{ .dues = &.{}, .now = 1_000_000, .passes = 3, .expiries = 0, .reads = 1 },
        .{ .dues = &.{1_000_001}, .now = 1_000_000, .passes = 3, .expiries = 0, .reads = 1 },
        .{ .dues = &.{ 999_000, 1_000_000 }, .now = 1_000_000, .passes = 4, .expiries = 2, .reads = 3 },
        .{ .dues = &.{ 999_000, 2_000_000 }, .now = 1_000_000, .passes = 4, .expiries = 1, .reads = 2 },
        .{ .dues = &.{999_000}, .now = null, .passes = 3, .expiries = 0, .reads = 1 },
    }) |case| {
        var state: State = .{};
        var context = Recording{ .unix_ms = case.now, .app_dues = case.dues };
        for (0..case.passes) |_| _ = run(&state, &context);
        try std.testing.expectEqual(case.expiries, context.app_expiries);
        try std.testing.expectEqual(case.reads, context.app_due_reads);
    }
}

test "dispatch redoes a lost Store pass once, unless stop or transport ends execution" {
    for (std.enums.values(enum { mail, recovery, preflight, close, transport, stop })) |loss| {
        var context = idle();
        var state: State = .{};
        switch (loss) {
            .mail, .stop => {
                context.lose_at = .deliver_peer;
                context.deliver_peer_fence = true;
            },
            .recovery => {
                context.lose_at = .recover_action;
                context.recover_action_fence = true;
            },
            .preflight => context.lose_at = .preflight,
            .close => context.lose_at = .close,
            .transport => {
                context.transport = true;
                context.drive_fence = true;
                context.lose_at = .drive;
            },
        }
        context.stop_on_loss = loss == .stop;
        const outcome = run(&state, &context);
        try std.testing.expect(context.redo_pending);
        try std.testing.expectEqual(1, context.closes);
        if (loss == .transport or loss == .stop) {
            try std.testing.expect(outcome == .terminate);
            continue;
        }
        try std.testing.expect(outcome == .continue_immediately);
        context.lose_at = null;
        context.deliver_peer_fence = false;
        context.recover_action_fence = false;
        context.peer_mail = 1;
        try std.testing.expect(run(&state, &context) == .continue_immediately);
        try std.testing.expectEqual(0, context.peer_mail);
        try std.testing.expect(run(&state, &context) == .wait);
        try std.testing.expectEqual(1, context.redos);
    }
}
