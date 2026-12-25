const DispatchWake = @import("DispatchWake.zig");
const std = @import("std");
const connection = @import("connection.zig");
const ModelLists = @import("ModelLists.zig");
const test_pause = @import("testing/pause.zig");
const cli_grammar = @import("cli_grammar.zig");
const serve_grammar = @import("serve_grammar.zig");
const core_tools = @import("core_tools.zig");
const TestObservation = @import("TestObservation.zig");
const HostDiagnostics = @import("HostDiagnostics.zig");
const trace_native = @import("posix");
const bash = @import("bash.zig");
const environment = @import("environment.zig");
const SessionEnvironments = @import("SessionEnvironments.zig");
const model_adapter = @import("model_adapter.zig");
const signal_stack = @import("signal_stack.zig");
const output_retention = @import("output_retention.zig");
const platform = @import("platform.zig");
const product_defaults = @import("product_defaults.zig");
const provider = @import("provider.zig");
const protocol = @import("protocol.zig");
const settings_handoff = @import("host_settings_handoff.zig");
const wire_request = @import("wire_request.zig");
const retry_policy = @import("retry_policy.zig");
const store_module = @import("store.zig");
const stderr = @import("stderr.zig");
const host_drain = @import("host_drain.zig");
const host_settings = @import("host_settings.zig");

pub const default_bash_timeout_ms = @import("host_settings.zig").default_bash_timeout_ms;
pub const default_bash_path = @import("host_settings.zig").default_bash_path;
pub const scratch_limit_bytes: u64 = 8 * 1024 * 1024 * 1024;
pub const default_retention_entry_capacity = @import("retention_capacity.zig").entries;
pub const Limits = struct {
    request_scratch_limit_bytes: u64 = scratch_limit_bytes,
    request_preparation_byte_allowance: usize = model_adapter.preparation_byte_allowance,
    request_preparation_item_allowance: usize = model_adapter.preparation_item_allowance,
    bash_scratch_limit_bytes: u64 = scratch_limit_bytes,
    retention_entry_capacity: ?usize = null,
    test_call_ceiling: ?usize = null,
    provider_inactivity_seconds: i64 = 5 * 60,
    retry_waits_ms: retry_policy.Waits = retry_policy.default_waits_ms,
    client_send_buffer_bytes: ?u32 = null,
    sqlite_cache_spill: bool = true,
    sqlite_cache_kib: u32 = (store_module.OpenOptions{}).cache_kib,
};

pub const Hooks = struct {
    failures: std.EnumSet(Failure) = .empty,
    bash_lifecycle: bash.LifecycleFault = .none,
    pauses: std.EnumArray(std.meta.Tag(Pause), Hold) = .initFill(.{}),
    bash_reclaim_gate_path: ?[]const u8 = null,
    retry_recovery_gate_path: ?[]const u8 = null,
    retention_removal: bool = false,
    inspection_reply: Hold = .{},
    control_gate: ?ControlGate = null,
    observe_allowance: bool = false,
    phase_trace: bool = false,
    pause_fd: if (test_pause.enabled) ?c_int else void = if (test_pause.enabled) null else {},
    github_api_origin: if (test_pause.enabled) ?[]const u8 else void = if (test_pause.enabled) null else {},
    observation_fd: ?c_int = null,
    observation_state_fd: ?c_int = null,
    observation_plan: ?TestObservation.Plan = null,
    sqlite_diagnostics: bool = false,

    pub const Failure = enum {
        content_acquire,
        content_write,
        content_seal,
        content_read,
        content_import,
        before_commit,
        startup_cleanup,
        shutdown_after_accept,
        attempt_before_commit,
        result_before_commit,
        request_first_step,
        request_write,
        request_seal,
        request_scratch_acquire,
        request_read,
        request_unlink,
        provider_prepare,
        response_acquire,
        response_unlink,
        response_write,
        response_write_once,
        response_seal,
        response_metadata,
        response_metadata_unlink,
        response_read,
        response_import,
        response_commit,
        bash_preparation,
        bash_preparation_after_captures,
        bash_spawn,
        bash_arguments,
        bash_service,
        bash_capture_read,
        bash_capture_write,
        bash_seal,
        bash_cleanup,
        bash_fault_gated,
        lane_scratch_map,
        report_unlink,
    };

    pub const Pause = union(enum) {
        action_launch: store_module.ActionAttemptBinding,
        model_launch: store_module.AttemptBinding,
        action_result: store_module.ActionAttemptBinding,
        model_result: store_module.AttemptBinding,
    };

    pub const Hold = struct {
        delay_ms: i64 = 0,
        gate_path: ?[]const u8 = null,
    };

    pub const ControlGate = struct { keys: []const u8, path: []const u8 };

    pub const StoreCommit = union(enum) {
        command,
        control: ?store_module.ControlTrace,
        attempt_admission,
        action_result,
        model_failure,
        model_output: ?store_module.SettlementTrace,
    };

    pub fn fromOptionName(comptime E: type, name: []const u8) ?E {
        var buffer: [64]u8 = undefined;
        if (name.len > buffer.len or std.mem.indexOfScalar(u8, name, '_') != null) return null;
        _ = std.mem.replace(u8, name, "-", "_", buffer[0..name.len]);
        return std.meta.stringToEnum(E, buffer[0..name.len]);
    }

    pub fn inject(self: *Hooks, name: []const u8) error{UnknownFault}!void {
        if (std.mem.startsWith(u8, name, "bash-")) {
            if (fromOptionName(bash.LifecycleFault, name["bash-".len..])) |lifecycle| if (lifecycle != .none) {
                self.bash_lifecycle = lifecycle;
                return;
            };
        }
        self.failures.insert(fromOptionName(Failure, name) orelse return error.UnknownFault);
    }

    pub fn fails(self: *const Hooks, failure: Failure) bool {
        return self.failures.contains(failure);
    }
};

pub const Tuning = struct {
    admitted_directory: ?[]const u8 = null,
    settings_digest: ?settings_handoff.Digest = null,
    home: ?[]const u8 = null,
    mcp_sign_ins: ?[]const u8 = null,
    mcp_process: ?std.process.Init = null,
    github_environment: ?*const std.process.Environ.Map = null,
    limits: Limits = .{},
    hooks: Hooks = .{},

    pub fn fromOptions(parsed: *const cli_grammar.Parsed) !Tuning {
        var tuning: Tuning = .{ .hooks = .{ .observe_allowance = parsed.has("observe-allowance") } };
        const limits = &tuning.limits;
        const hooks = &tuning.hooks;
        if (try parsed.number(u64, "test-bash-scratch-limit-bytes")) |limit| limits.bash_scratch_limit_bytes = limit;
        limits.retention_entry_capacity = try parsed.number(usize, "test-retention-entry-capacity");
        limits.test_call_ceiling = try parsed.number(usize, "test-call-ceiling");
        if (parsed.has("test-retention-removal-failure")) hooks.retention_removal = true;
        for (parsed.all("fault")) |fault| try hooks.inject(fault);
        if (try parsed.number(i64, "test-provider-inactivity-seconds")) |seconds| limits.provider_inactivity_seconds = seconds;
        if (parsed.get("test-retry-waits-ms")) |waits| limits.retry_waits_ms = try parseRetryWaits(waits);
        if (try parsed.number(i64, "test-before-launch-delay-ms")) |delay| {
            hooks.pauses.getPtr(.action_launch).delay_ms = delay;
            hooks.pauses.getPtr(.model_launch).delay_ms = delay;
        }
        if (try parsed.number(i64, "test-before-result-delay-ms")) |delay| {
            hooks.pauses.getPtr(.action_result).delay_ms = delay;
            hooks.pauses.getPtr(.model_result).delay_ms = delay;
        }
        hooks.retry_recovery_gate_path = parsed.get("test-retry-recovery-gate-path");
        hooks.inspection_reply.gate_path = parsed.get("test-inspection-reply-gate-path");
        if (try parsed.number(i64, "test-inspection-reply-delay-ms")) |delay| hooks.inspection_reply.delay_ms = delay;
        limits.client_send_buffer_bytes = try parsed.number(u32, "test-client-send-buffer-bytes");
        if (parsed.has("test-phase-trace")) hooks.phase_trace = true;
        if (comptime test_pause.enabled) {
            hooks.pause_fd = try parsed.number(c_int, "test-pause-fd");
            if (parsed.get("test-github-api-origin")) |origin| {
                @import("github_watch_origin.zig").validateLoopback(origin) catch return error.InvalidTestGithubOrigin;
                hooks.github_api_origin = origin;
            }
        }
        if (try parsed.number(c_int, "test-observation-fd")) |fd| {
            hooks.observation_fd = fd;
            hooks.phase_trace = true;
        }
        if (try parsed.number(c_int, "test-observation-state-fd")) |fd| hooks.observation_state_fd = fd;
        if (parsed.get("test-observation-plan")) |plan| hooks.observation_plan = std.meta.stringToEnum(TestObservation.Plan, plan) orelse
            return error.InvalidTestObservationPlan;
        hooks.bash_reclaim_gate_path = parsed.get("test-bash-cleanup-gate-path");
        const control_gate_keys = parsed.get("test-control-gate-keys");
        const control_gate_path = parsed.get("test-control-gate-path");
        if (parsed.has("test-sqlite-diagnostics")) hooks.sqlite_diagnostics = true;
        if (parsed.has("test-sqlite-cache-spill-off")) limits.sqlite_cache_spill = false;
        if (try parsed.number(u32, "test-sqlite-cache-kib")) |kib| limits.sqlite_cache_kib = kib;
        if (try parsed.number(u64, "test-request-scratch-limit")) |limit| limits.request_scratch_limit_bytes = limit;
        if (try parsed.number(usize, "test-request-preparation-byte-allowance")) |allowance| limits.request_preparation_byte_allowance = allowance;
        if (try parsed.number(usize, "test-request-preparation-item-allowance")) |allowance| limits.request_preparation_item_allowance = allowance;
        if ((control_gate_keys == null) != (control_gate_path == null)) return error.IncompleteControlGate;
        if (control_gate_keys) |keys| hooks.control_gate = .{ .keys = keys, .path = control_gate_path.? };
        return tuning;
    }
};

fn parseRetryWaits(value: []const u8) !retry_policy.Waits {
    var waits: retry_policy.Waits = undefined;
    var parts = std.mem.splitScalar(u8, value, ',');
    for (&waits) |*wait| {
        const part = parts.next() orelse return error.InvalidRetryWaits;
        wait.* = std.fmt.parseInt(u64, part, 10) catch return error.InvalidRetryWaits;
    }
    if (parts.next() != null) return error.InvalidRetryWaits;
    retry_policy.validateWaits(waits, 0) catch return error.InvalidRetryWaits;
    return waits;
}

fn tuningFor(args: []const []const u8) !Tuning {
    var storage: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var refusal: cli_grammar.Refusal = undefined;
    const parsed = try serve_grammar.definition.parse(args, fixed.allocator(), &refusal);
    return Tuning.fromOptions(&parsed);
}

test "the hidden serve options narrow a Host" {
    const plain = try tuningFor(&.{});
    try std.testing.expectEqual(scratch_limit_bytes, plain.limits.bash_scratch_limit_bytes);
    try std.testing.expectEqual(@as(?usize, null), plain.limits.retention_entry_capacity);
    try std.testing.expect(!plain.hooks.phase_trace and plain.hooks.control_gate == null);

    try std.testing.expectEqual(@as(?usize, 2), (try tuningFor(&.{ "--test-retention-entry-capacity", "2" })).limits.retention_entry_capacity);
    try std.testing.expectError(error.InvalidOptionValue, tuningFor(&.{ "--test-retention-entry-capacity", "1" }));
    try std.testing.expectEqual(@as(?usize, 3), (try tuningFor(&.{ "--test-call-ceiling", "3" })).limits.test_call_ceiling);
    try std.testing.expectEqual(@as(?usize, 0), (try tuningFor(&.{ "--test-call-ceiling", "0" })).limits.test_call_ceiling);
    try std.testing.expectError(error.InvalidOptionValue, tuningFor(&.{ "--test-before-launch-delay-ms", "10001" }));
    try std.testing.expectError(error.InvalidOptionValue, tuningFor(&.{ "--test-provider-inactivity-seconds", "0" }));
    try std.testing.expectError(error.InvalidOptionValue, tuningFor(&.{ "--test-request-preparation-byte-allowance", "0" }));
    const held = try tuningFor(&.{ "--test-before-launch-delay-ms", "10000", "--test-before-result-delay-ms", "5" });
    try std.testing.expectEqual(@as(i64, 10_000), held.hooks.pauses.get(.action_launch).delay_ms);
    try std.testing.expectEqual(@as(i64, 10_000), held.hooks.pauses.get(.model_launch).delay_ms);
    try std.testing.expectEqual(@as(i64, 5), held.hooks.pauses.get(.action_result).delay_ms);
    try std.testing.expectEqual(@as(i64, 5), held.hooks.pauses.get(.model_result).delay_ms);
    try std.testing.expectError(error.InvalidRetryWaits, tuningFor(&.{ "--test-retry-waits-ms", "1,2" }));

    try std.testing.expectError(error.IncompleteControlGate, tuningFor(&.{ "--test-control-gate-keys", "k" }));
    try std.testing.expectError(error.IncompleteControlGate, tuningFor(&.{ "--test-control-gate-path", "/g" }));
    const gated = try tuningFor(&.{ "--test-control-gate-keys", "k", "--test-control-gate-path", "/g" });
    try std.testing.expectEqualStrings("/g", gated.hooks.control_gate.?.path);

    try std.testing.expect((try tuningFor(&.{ "--test-observation-fd", "3" })).hooks.phase_trace);
}

pub const HookProgress = struct {
    response_write_once_spent: bool = false,
    retry_recovery: RetryRecovery = .initial,

    pub const RetryRecovery = @import("retry_recovery_hold.zig").RetryRecovery;
};

pub const Phase = enum(u8) { open, fenced, ending, stopping };

pub const FenceLine = enum { none, first, cause };

pub fn fenceLine(previous: Phase, target: Phase, echo: bool, echo_fenced: bool) FenceLine {
    if (@backingInt(target) > @backingInt(previous)) return .first;
    if (!echo and echo_fenced and previous == target) return .cause;
    return .none;
}

pub fn intakeEnding(failure: ?anyerror, asked: bool) anyerror!void {
    if (failure) |err| return err;
    if (!asked) return error.EffectAwareShutdown;
}

test "a Host that was asked to stop ends cleanly unless intake failed, and a fenced Host ends effect-aware" {
    const Row = struct { failure: ?anyerror, asked: bool, want: anyerror!void };
    const rows = [_]Row{
        .{ .failure = null, .asked = true, .want = {} },
        .{ .failure = null, .asked = false, .want = error.EffectAwareShutdown },
        .{ .failure = error.IntakePollFailed, .asked = true, .want = error.IntakePollFailed },
        .{ .failure = error.IntakePollFailed, .asked = false, .want = error.IntakePollFailed },
    };
    for (rows) |row| {
        if (row.want) |_| try intakeEnding(row.failure, row.asked) else |want| try std.testing.expectError(want, intakeEnding(row.failure, row.asked));
    }
}

pub const Stop = enum(u8) { unasked, normal, forced };

pub const Lifecycle = struct {
    memory_profile: @import("profile_memory.zig").Host = .{},
    io: std.Io,
    lease: *platform.StoreLease,
    phase: std.atomic.Value(Phase) = .init(.open),
    turns_paused: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(Stop) = .init(.unasked),
    drain_until_ns: std.atomic.Value(u64) = .init(0),
    homes_started: std.Io.Event = .unset,
    dispatch_wake: DispatchWake = .{},
    testing_wait: if (@import("builtin").is_test) ?struct { context: *anyopaque, run: *const fn (*anyopaque) void } else void = if (@import("builtin").is_test) null else {},
    intake_wake: ?std.posix.fd_t = null,
    local_gate: store_module.Store.LaunchGate = .{},
    diagnostics: ?*HostDiagnostics = null,
    retained: ?@import("host_fence.zig").Cause = null,
    echo_fenced: bool = false,
    store_gate: ?*store_module.Store.LaunchGate = null,

    pub fn init(io: std.Io, lease: *platform.StoreLease, paused: bool, intake_wake: ?std.posix.fd_t, store_gate: ?*store_module.Store.LaunchGate) Lifecycle {
        return .{ .io = io, .lease = lease, .turns_paused = .init(paused), .intake_wake = intake_wake, .store_gate = store_gate };
    }

    pub fn initServing(io: std.Io, lease: *platform.StoreLease, paused: bool, pair: [2]std.posix.fd_t, store_gate: ?*store_module.Store.LaunchGate) Lifecycle {
        var lifecycle = init(io, lease, paused, pair[1], store_gate);
        lifecycle.dispatch_wake = .fromIntake(pair);
        return lifecycle;
    }

    pub fn sampleMemory(self: *Lifecycle) ?@import("profile_memory.zig").HostSample {
        return self.memory_profile.sample(self.io);
    }

    pub fn publishDispatch(self: *Lifecycle, state: @import("profile_memory.zig").Dispatch) void {
        self.memory_profile.publish(state);
    }

    fn launchGate(self: *Lifecycle) *store_module.Store.LaunchGate {
        return self.store_gate orelse &self.local_gate;
    }

    pub fn acceptsPreparation(self: *const Lifecycle) bool {
        return self.phase.load(.acquire) == .open;
    }

    pub fn launchAllowed(self: *const Lifecycle) bool {
        return self.acceptsPreparation() and self.authority() == .ready;
    }

    fn authority(self: *const Lifecycle) store_module.Store.LaunchGate.State {
        const gate = self.store_gate orelse &self.local_gate;
        return gate.state();
    }

    pub fn stopping(self: *const Lifecycle) bool {
        return self.phase.load(.acquire) == .stopping;
    }

    pub fn executionEnding(self: *const Lifecycle) bool {
        return @backingInt(self.phase.load(.acquire)) >= @backingInt(Phase.ending);
    }

    pub fn advance(self: *Lifecycle, target: Phase) Phase {
        self.launchGate().lock(self.io);
        defer self.launchGate().unlock(self.io);
        const previous = self.phase.load(.monotonic);
        if (@backingInt(target) > @backingInt(previous)) self.phase.store(target, .release);
        return previous;
    }

    fn fence(self: *Lifecycle, target: Phase, phase: []const u8, err: anyerror) FenceLine {
        return self.fenceDetail(target, phase, err, @errorName(err));
    }

    pub fn retainedCause(self: *Lifecycle) ?@import("host_fence.zig").Cause {
        self.launchGate().lock(self.io);
        defer self.launchGate().unlock(self.io);
        return if (self.phase.load(.monotonic) == .fenced) self.retained else null;
    }

    fn fenceDetail(self: *Lifecycle, target: Phase, phase: []const u8, err: anyerror, detail: []const u8) FenceLine {
        self.launchGate().lock(self.io);
        defer self.launchGate().unlock(self.io);
        const echo = err == error.StoreFenced;
        const line = fenceLine(self.phase.load(.monotonic), target, echo, self.echo_fenced);
        if (line == .none) return .none;
        if (line == .first) {
            if (target == .fenced) self.retained = .init(phase, detail);
            self.phase.store(target, .release);
        }
        self.echo_fenced = echo;
        if (self.diagnostics) |writer| writer.recordAs(@tagName(target), phase, detail);
        return line;
    }

    pub fn attachDiagnostics(self: *Lifecycle, writer: *HostDiagnostics) void {
        self.launchGate().lock(self.io);
        defer self.launchGate().unlock(self.io);
        self.diagnostics = writer;
    }

    pub fn turnsHeld(self: *const Lifecycle) bool {
        return self.turns_paused.load(.acquire) or self.drain_until_ns.load(.acquire) != 0;
    }

    pub fn drainUntil(self: *const Lifecycle) ?u64 {
        const until = self.drain_until_ns.load(.acquire);
        return if (until == 0) null else until;
    }

    pub fn ending(self: *const Lifecycle, failure: ?anyerror) !Stop {
        try intakeEnding(failure, self.endsAsAsked());
        return self.stop.load(.acquire);
    }

    pub fn endsAsAsked(self: *const Lifecycle) bool {
        return self.stop.load(.acquire) != .unasked;
    }

    pub fn stopAsked(self: *Lifecycle) bool {
        return self.askStop(.immediate) == .stop_now;
    }

    pub fn askStop(self: *Lifecycle, bound: host_drain.Bound) host_drain.Ask {
        const answer = blk: {
            self.launchGate().lock(self.io);
            defer self.launchGate().unlock(self.io);
            const phase: host_drain.PhaseView = switch (self.phase.load(.monotonic)) {
                .open => .open,
                .fenced => .fenced,
                .ending => .ending,
                .stopping => .stopping,
            };
            const current = self.drainUntil();
            const answer = host_drain.ask(phase, current, bound, nowNs(self.io));
            switch (answer) {
                .already_stopping => {},
                .stop_now => {
                    if (phase == .open) self.stop.store(if (current == null) .normal else .forced, .release);
                    self.phase.store(.stopping, .release);
                    self.recordStop(if (current == null) .asked else .superseded);
                },
                .drain => |drain| if (drain.changed) {
                    self.drain_until_ns.store(drain.until_ns, .release);
                    if (current == null) self.recordStop(.draining);
                },
            }
            break :blk answer;
        };
        if (answer == .drain and answer.drain.changed) self.dispatch_wake.signal();
        return answer;
    }

    pub fn finishDrain(self: *Lifecycle, outcome: host_drain.Outcome) bool {
        self.launchGate().lock(self.io);
        defer self.launchGate().unlock(self.io);
        const phase = self.phase.load(.monotonic);
        if (@backingInt(phase) >= @backingInt(Phase.stopping)) return false;
        if (phase == .open) self.stop.store(if (outcome == .finished) .normal else .forced, .release);
        self.phase.store(.stopping, .release);
        self.recordStop(host_drain.Record.of(outcome));
        return true;
    }

    fn recordStop(self: *Lifecycle, record: host_drain.Record) void {
        self.lease.recordStop(record.text()) catch |err| stderr.print("rui: stop record not written: {s}\n", .{@errorName(err)});
    }

    pub fn tryLaunch(self: *Lifecycle) !void {
        if (!self.launchGate().tryLock()) return error.LaunchDeferred;
        errdefer self.endLaunch();
        if (self.acceptsPreparation() and self.authority() == .recovering) return error.LaunchPendingRecovery;
        if (!self.launchAllowed()) return error.HostDispatchSuppressed;
    }

    pub fn launchDeferred(err: anyerror) bool {
        return err == error.LaunchDeferred or err == error.LaunchPendingRecovery;
    }

    pub fn retryLaunch(self: *Lifecycle, err: anyerror) bool {
        if (err == error.LaunchDeferred) self.wakeDispatch();
        return launchDeferred(err);
    }

    pub fn beginSharedLaunch(self: *Lifecycle) bool {
        self.tryLaunch() catch |err| {
            _ = self.retryLaunch(err);
            return false;
        };
        return true;
    }

    pub fn endLaunch(self: *Lifecycle) void {
        self.launchGate().unlock(self.io);
    }

    pub fn withEffectLaunch(self: *Lifecycle, context: anytype, comptime launch: anytype) !void {
        self.launchGate().lock(self.io);
        defer self.launchGate().unlock(self.io);
        if (!self.launchAllowed()) return error.HostDispatchSuppressed;
        try launch(context);
    }

    pub fn storeFailure(self: *Lifecycle, store: *store_module.Store, phase: []const u8, err: anyerror) void {
        _ = store;
        if (err == error.SessionDamaged) {
            stderr.print("rui: {s} dropped work for a damaged Session\n", .{phase});
            return;
        }
        self.fenceDispatch(phase, err);
    }

    pub fn mailRoundFailed(self: *Lifecycle, store: *store_module.Store, err: anyerror) error{Fence}!void {
        if (err == error.OutOfMemory) return;
        self.storeFailure(store, "Session delivery", err);
        return error.Fence;
    }

    pub fn finishParkedMailOnExit(self: *Lifecycle, store: *store_module.Store) void {
        store.finishParkedMail() catch |err| {
            self.mailRoundFailed(store, err) catch {};
        };
    }

    pub fn fenceDispatch(self: *Lifecycle, phase: []const u8, err: anyerror) void {
        const line = self.fence(.stopping, phase, err);
        if (line == .none) return;
        stderr.print("rui: dispatch fenced after {s} failure: {s}\nHost cannot safely continue; wait for shutdown before restarting this Store. Use saved request handles; do not resubmit uncertain work.\n", .{ phase, @errorName(err) });
        if (line == .first) self.wakeListener();
    }

    pub fn retainDispatchFence(self: *Lifecycle, phase: []const u8, err: anyerror) void {
        self.retainFailure(phase, err, @errorName(err));
    }

    pub fn retainFailure(self: *Lifecycle, phase: []const u8, err: anyerror, detail: []const u8) void {
        if (self.fenceDetail(.fenced, phase, err, detail) == .none) return;
        stderr.print("rui: dispatch fenced after {s} failure: {s}\nNew work is blocked; retained cleanup is still owned. Inspect saved requests; do not resubmit uncertain work.\n", .{ phase, detail });
    }

    pub fn wakeListener(self: *Lifecycle) void {
        if (self.intake_wake) |fd| _ = std.c.write(fd, "x", 1);
    }

    pub fn setTurnsPaused(self: *Lifecycle, paused: bool) void {
        self.turns_paused.store(paused, .release);
    }

    pub fn finishHomeStartup(self: *Lifecycle) void {
        if (!self.homes_started.isSet()) self.homes_started.set(self.io);
    }

    pub fn awaitHomes(self: *Lifecycle, storage: *store_module.Store) !void {
        self.homes_started.waitUncancelable(self.io);
        for (storage.lanes()) |*lane| if (!lane.acceptsClients()) return error.MultiLaneDispatchUnavailable;
    }

    pub fn dispatchSender(self: *Lifecycle) DispatchWake.Sender {
        return self.dispatch_wake.sender();
    }

    pub fn wakeDispatch(self: *Lifecycle) void {
        self.dispatch_wake.signal();
    }

    pub fn resetDispatchWake(self: *Lifecycle) void {
        self.dispatch_wake.reset();
    }

    pub fn dispatchWakeIsSet(self: *Lifecycle) bool {
        return self.dispatch_wake.isSet();
    }

    pub fn awaitDispatchWake(self: *Lifecycle, timeout_ms: u32, waiting: []const *store_module.Store.WaitingLane) void {
        if (comptime @import("builtin").is_test) if (self.testing_wait) |hook| if (waiting.len == 0) return hook.run(hook.context);
        store_module.Store.awaitDispatch(waiting, self.dispatch_wake.waitUntil(DispatchWake.afterMs(timeout_ms)));
    }

    pub fn openUninherited(self: *Lifecycle, context: anytype, comptime open: anytype) @TypeOf(open(context)) {
        self.launchGate().lock(self.io);
        defer self.launchGate().unlock(self.io);
        return open(context);
    }

    pub fn handOff(self: *Lifecycle, context: anytype, comptime hand_off: anytype) @TypeOf(hand_off(context, false)) {
        self.launchGate().lock(self.io);
        defer self.launchGate().unlock(self.io);
        return hand_off(context, self.stopping());
    }
};

pub const Probes = struct {
    io: std.Io = undefined,
    hooks: Hooks = .{},
    pause_owner: if (test_pause.enabled) ?*test_pause.PauseController else void = if (test_pause.enabled) null else {},
    hook_progress: HookProgress = .{},
    trace_run_ns: u64 = 0,
    trace_sequence: u64 = 0,
    trace_lost: std.atomic.Value(bool) = .init(false),
    observation: ?TestObservation = null,
    last_unprocessed_completions: ?u64 = null,

    pub fn init(io: std.Io, hooks: Hooks) Probes {
        return .{ .io = io, .hooks = hooks, .trace_run_ns = nowNs(io) };
    }

    pub fn githubFixtureOrigin(self: *const Probes) ?[]const u8 {
        if (comptime test_pause.enabled) return self.hooks.github_api_origin;
        return null;
    }

    pub fn attachPauseOwner(self: *Probes, owner: ?*test_pause.PauseController) void {
        if (comptime test_pause.enabled) self.pause_owner = owner;
    }

    pub fn reach(self: *Probes, point: test_pause.Point, context: test_pause.Context) void {
        if (comptime test_pause.enabled) if (self.pause_owner) |owner| {
            _ = owner.reach(point, context) catch {};
        };
    }

    pub fn openObservation(self: *Probes) !void {
        const fd = self.hooks.observation_fd orelse return;
        self.observation = try TestObservation.init(
            fd,
            self.hooks.observation_state_fd orelse return error.MissingTestObservationState,
            self.hooks.observation_plan orelse return error.MissingTestObservationPlan,
            self.trace_run_ns,
        );
    }

    pub fn closeObservation(self: *Probes) void {
        if (self.observation) |*writer| writer.close();
    }

    pub fn arm(self: *Probes, failure: Hooks.Failure) void {
        self.hooks.failures.insert(failure);
    }

    pub fn fails(self: *const Probes, failure: Hooks.Failure) bool {
        return self.hooks.fails(failure);
    }

    pub fn contentFaults(self: *const Probes) wire_request.ContentFaults {
        return .{
            .acquire = self.fails(.content_acquire),
            .write = self.fails(.content_write),
            .seal = self.fails(.content_seal),
        };
    }

    pub fn storeFaults(self: *const Probes, commit: Hooks.StoreCommit) store_module.Faults {
        return switch (commit) {
            .command => .{
                .content_read = self.fails(.content_read),
                .content_import = self.fails(.content_import),
                .before_commit = self.fails(.before_commit),
            },
            .control => |trace| .{ .before_commit = self.fails(.before_commit), .control_trace = trace },
            .attempt_admission => .{ .attempt_before_commit = self.fails(.attempt_before_commit) },
            .action_result => .{
                .content_import = self.fails(.content_import),
                .before_commit = self.fails(.result_before_commit),
            },
            .model_failure => .{ .before_commit = self.fails(.result_before_commit) },
            .model_output => |trace| .{
                .output_read = self.fails(.response_read),
                .output_import = self.fails(.response_import),
                .output_commit = self.fails(.response_commit),
                .settlement_trace = trace,
            },
        };
    }

    pub fn preparationFaults(self: *const Probes) model_adapter.PreparationFaults {
        return .{
            .first_step = self.fails(.request_first_step),
            .write = self.fails(.request_write),
            .seal = self.fails(.request_seal),
            .unlink = self.fails(.request_unlink),
        };
    }

    pub fn transferFaults(self: *const Probes) provider.Faults {
        const write_once_spent = self.hook_progress.response_write_once_spent;
        return .{
            .request_read = self.fails(.request_read),
            .response_acquire = self.fails(.response_acquire),
            .response_unlink = self.fails(.response_unlink),
            .response_write = self.fails(.response_write) or (self.fails(.response_write_once) and !write_once_spent),
        };
    }

    pub fn bashFaults(self: *const Probes) bash.Faults {
        return .{
            .preparation = self.fails(.bash_preparation),
            .preparation_after_captures = self.fails(.bash_preparation_after_captures),
            .spawn = self.fails(.bash_spawn),
            .arguments = self.fails(.bash_arguments),
            .service = self.fails(.bash_service),
            .capture_read = self.fails(.bash_capture_read),
            .capture_write = self.fails(.bash_capture_write),
            .seal = self.fails(.bash_seal),
            .cleanup = self.fails(.bash_cleanup),
            .lifecycle = self.hooks.bash_lifecycle,
            .fault_gated = self.fails(.bash_fault_gated),
        };
    }

    pub fn noteTransferStarted(self: *Probes) void {
        self.hook_progress.response_write_once_spent = self.fails(.response_write_once);
    }

    pub fn beginObservation(self: *Probes, phase: []const u8, subject: ?[]const u8) ?TestObservation.Publication {
        const writer = if (self.observation) |*value| value else return null;
        return writer.begin(phase, subject);
    }

    pub fn writeTrace(self: *Probes, trace: *protocol.DiagnosticBuffer, publication: *?TestObservation.Publication) void {
        if (!self.hooks.phase_trace) return;
        if (publication.*) |*value| value.record(trace.slice());
        if (self.hooks.observation_plan == .mixed_timing and self.observation != null) return;
        if (!self.acquireTrace()) {
            self.trace_lost.store(true, .release);
            return;
        }
        defer stderr.release();
        self.trace_sequence += 1;
        const original = trace.slice();
        if (original.len == 0 or original[original.len - 1] != '}') {
            self.trace_lost.store(true, .release);
            return;
        }
        trace.len -= 1;
        trace.appendFmt(
            ",\"process\":\"{d}\",\"run\":\"{d}\",\"clock\":\"awake_ns\",\"sequence\":\"{d}\",\"trace_lost\":{s}}}\n",
            .{ trace_native.getpid(), self.trace_run_ns, self.trace_sequence, if (self.trace_lost.load(.acquire)) "true" else "false" },
        ) catch {
            self.trace_lost.store(true, .release);
            return;
        };
        if (!stderr.writeHeld(trace.slice())) self.trace_lost.store(true, .release);
    }

    fn acquireTrace(self: *Probes) bool {
        const attempts = 20;
        for (0..attempts) |attempt| {
            if (attempt != 0) self.io.sleep(.fromMicroseconds(100), .awake) catch return false;
            if (stderr.tryAcquire()) return true;
            if (stderr.isDisabled()) return false;
        }
        return false;
    }

    pub fn noteUnprocessedCompletions(self: *Probes, count: u64) bool {
        if (self.last_unprocessed_completions) |previous| {
            if (previous == count) return false;
        }
        self.last_unprocessed_completions = count;
        return true;
    }

    fn holdRetryRecovery(self: *Probes) ?[]const u8 {
        const path = self.hooks.retry_recovery_gate_path orelse return null;
        const before = self.hook_progress.retry_recovery;
        self.hook_progress.retry_recovery = before.next(.{ .retried = if (testGateActive(path)) .present else .absent });
        return if (before == .initial and self.hook_progress.retry_recovery == .held) path else null;
    }

    pub fn releaseRetryRecovery(self: *Probes) bool {
        const path = self.hooks.retry_recovery_gate_path orelse return false;
        const before = self.hook_progress.retry_recovery;
        self.hook_progress.retry_recovery = before.next(.{ .released_check = if (testGateActive(path)) .present else .absent });
        return before == .held and self.hook_progress.retry_recovery == .held;
    }

    fn bashReclaimGatePresent(self: *const Probes) ?bool {
        const path = self.hooks.bash_reclaim_gate_path orelse return null;
        return testGateActive(path);
    }

    fn pauseDelayMs(self: *const Probes, point: Hooks.Pause) i64 {
        return self.hooks.pauses.get(point).delay_ms;
    }

    pub fn holdAt(self: *Probes, point: Hooks.Pause) void {
        const delay_ms = self.pauseDelayMs(point);
        if (delay_ms == 0) return;
        switch (point) {
            .action_launch => |binding| self.traceAction("prepared_before_handoff", binding),
            .model_launch => |binding| self.traceOperation("prepared_before_handoff", binding),
            .action_result => |binding| self.traceAction("sealed_before_settlement", binding),
            .model_result => |binding| self.traceOperation("sealed_before_settlement", binding),
        }
        self.io.sleep(.fromMilliseconds(delay_ms), .awake) catch {};
    }

    pub fn retryRecovered(self: *Probes) void {
        const path = self.holdRetryRecovery() orelse return;
        self.traceSubject("exhausted_retry_recovery_held", "path", path);
    }

    pub fn bashReclaimHeld(self: *Probes, binding: store_module.ActionAttemptBinding, attempted: bool) bool {
        const present = self.bashReclaimGatePresent() orelse return false;
        if (present) return true;
        if (!attempted) self.traceAction("cleanup_release_observed", binding);
        return false;
    }

    pub inline fn traceSubject(self: *Probes, phase: []const u8, subject_kind: []const u8, subject: []const u8) void {
        if (self.hooks.phase_trace) self.writeSubjectTrace(phase, subject_kind, subject);
    }

    noinline fn writeSubjectTrace(self: *Probes, phase: []const u8, subject_kind: []const u8, subject: []const u8) void {
        var publication = self.beginObservation(phase, subject);
        defer if (publication) |*value| value.finish();
        var trace: protocol.DiagnosticBuffer = .{};
        trace.append("{\"rui_test_phase\":") catch return;
        trace.appendJsonString(phase) catch return;
        trace.appendFmt(",\"at_ns\":\"{d}\",\"subject_kind\":", .{nowNs(self.io)}) catch return;
        trace.appendJsonString(subject_kind) catch return;
        trace.append(",\"subject\":") catch return;
        trace.appendJsonString(subject) catch return;
        trace.append("}") catch return;
        self.writeTrace(&trace, &publication);
    }

    pub inline fn traceCommandObservation(self: *Probes, key: []const u8, phase: []const u8) void {
        if (self.hooks.phase_trace) self.writeCommandObservationTrace(key, phase);
    }

    noinline fn writeCommandObservationTrace(self: *Probes, key: []const u8, phase: []const u8) void {
        var publication = self.beginObservation(phase, null);
        defer if (publication) |*value| value.finish();
        var trace: protocol.DiagnosticBuffer = .{};
        trace.append("{\"rui_test_phase\":") catch return;
        trace.appendJsonString(phase) catch return;
        trace.append(",\"command_key\":") catch return;
        trace.appendJsonString(key) catch return;
        trace.append("}") catch return;
        self.writeTrace(&trace, &publication);
    }

    pub inline fn traceRequest(self: *Probes, phase: []const u8, request_number: u64, scratch_used_bytes: ?u64) void {
        if (self.hooks.phase_trace) self.writeRequestTrace(phase, request_number, scratch_used_bytes);
    }

    noinline fn writeRequestTrace(self: *Probes, phase: []const u8, request_number: u64, scratch_used_bytes: ?u64) void {
        var publication = self.beginObservation(phase, null);
        defer if (publication) |*value| value.finish();
        var trace: protocol.DiagnosticBuffer = .{};
        trace.append("{\"rui_test_phase\":") catch return;
        trace.appendJsonString(phase) catch return;
        trace.appendFmt(
            ",\"at_ns\":\"{d}\",\"subject_kind\":\"request_number\",\"subject\":\"{d}\"",
            .{ nowNs(self.io), request_number },
        ) catch return;
        if (scratch_used_bytes) |used|
            trace.appendFmt(",\"scratch_used_bytes\":\"{d}\"", .{used}) catch return;
        trace.append("}") catch return;
        self.writeTrace(&trace, &publication);
    }

    pub inline fn traceServiceBoundary(self: *Probes, start_ns: u64, end_ns: u64, wait_ns: u64) void {
        if (self.hooks.phase_trace) self.writeServiceBoundaryTrace(start_ns, end_ns, wait_ns);
    }

    noinline fn writeServiceBoundaryTrace(self: *Probes, start_ns: u64, end_ns: u64, wait_ns: u64) void {
        var publication = self.beginObservation("lifecycle_boundary", null);
        defer if (publication) |*value| value.finish();
        var trace: protocol.DiagnosticBuffer = .{};
        trace.appendFmt(
            "{{\"rui_test_phase\":\"lifecycle_boundary\",\"at_ns\":\"{d}\",\"start_ns\":\"{d}\",\"wait_ns\":\"{d}\"}}",
            .{ end_ns, start_ns, wait_ns },
        ) catch return;
        self.writeTrace(&trace, &publication);
    }

    pub inline fn traceLifecycleService(self: *Probes, maximum_gap_ns: u64) void {
        if (self.hooks.phase_trace) self.writeLifecycleServiceTrace(maximum_gap_ns);
    }

    noinline fn writeLifecycleServiceTrace(self: *Probes, maximum_gap_ns: u64) void {
        var publication = self.beginObservation("lifecycle_service_observation", null);
        defer if (publication) |*value| value.finish();
        var trace: protocol.DiagnosticBuffer = .{};
        trace.appendFmt(
            "{{\"rui_test_phase\":\"lifecycle_service_observation\",\"at_ns\":\"{d}\",\"maximum_gap_ns\":\"{d}\",\"owner\":\"execution\"}}",
            .{ nowNs(self.io), maximum_gap_ns },
        ) catch return;
        self.writeTrace(&trace, &publication);
    }

    pub inline fn traceOperation(self: *Probes, phase: []const u8, binding: store_module.AttemptBinding) void {
        if (self.hooks.phase_trace) self.writeOperationTrace(phase, binding);
    }

    noinline fn writeOperationTrace(self: *Probes, phase: []const u8, binding: store_module.AttemptBinding) void {
        var publication = self.beginObservation(phase, null);
        defer if (publication) |*value| value.finish();
        var trace: protocol.DiagnosticBuffer = .{};
        trace.append("{\"rui_test_phase\":") catch return;
        trace.appendJsonString(phase) catch return;
        trace.appendFmt(",\"at_ns\":\"{d}\",\"turn\":\"{d}\",\"operation\":\"{d}\",\"attempt\":\"{d}\"}}", .{
            nowNs(self.io),
            binding.turn_id,
            binding.operation_id,
            binding.attempt_ordinal,
        }) catch return;
        self.writeTrace(&trace, &publication);
    }

    pub noinline fn traceAdmission(self: *Probes, binding: store_module.AttemptBinding, timing: store_module.Faults.AdmissionTiming) void {
        var trace: protocol.DiagnosticBuffer = .{};
        trace.appendFmt(
            "{{\"rui_test_phase\":\"model_admitted\",\"at_ns\":\"{d}\",\"turn\":\"{d}\",\"operation\":\"{d}\",\"attempt\":\"{d}\",\"requested_ns\":\"{d}\",\"acquired_ns\":\"{d}\",\"released_ns\":\"{d}\"}}",
            .{ nowNs(self.io), binding.turn_id, binding.operation_id, binding.attempt_ordinal, timing.requested_ns, timing.acquired_ns, timing.released_ns },
        ) catch return;
        var publication = self.beginObservation("model_admitted", null);
        defer if (publication) |*value| value.finish();
        self.writeTrace(&trace, &publication);
    }

    pub inline fn tracePreparationAdvance(
        self: *Probes,
        phase: []const u8,
        stats: model_adapter.PreparationAdvanceStats,
        binding: store_module.AttemptBinding,
    ) void {
        if (self.hooks.phase_trace) self.writePreparationAdvanceTrace(phase, stats, binding);
    }

    noinline fn writePreparationAdvanceTrace(
        self: *Probes,
        phase: []const u8,
        stats: model_adapter.PreparationAdvanceStats,
        binding: store_module.AttemptBinding,
    ) void {
        var publication = self.beginObservation(phase, null);
        defer if (publication) |*value| value.finish();
        var trace: protocol.DiagnosticBuffer = .{};
        trace.append("{\"rui_test_phase\":") catch return;
        trace.appendJsonString(phase) catch return;
        trace.appendFmt(
            ",\"at_ns\":\"{d}\",\"work_bytes\":\"{d}\",\"work_items\":\"{d}\",\"request_bytes\":\"{d}\",\"turn\":\"{d}\",\"operation\":\"{d}\",\"attempt\":\"{d}\"}}",
            .{ nowNs(self.io), stats.work_bytes, stats.work_items, stats.request_bytes, binding.turn_id, binding.operation_id, binding.attempt_ordinal },
        ) catch return;
        self.writeTrace(&trace, &publication);
    }

    pub inline fn tracePreparationAdvanceError(
        self: *Probes,
        phase: []const u8,
        err: anyerror,
        stats: model_adapter.PreparationAdvanceStats,
        binding: store_module.AttemptBinding,
    ) void {
        if (self.hooks.phase_trace) self.writePreparationAdvanceErrorTrace(phase, err, stats, binding);
    }

    noinline fn writePreparationAdvanceErrorTrace(
        self: *Probes,
        phase: []const u8,
        err: anyerror,
        stats: model_adapter.PreparationAdvanceStats,
        binding: store_module.AttemptBinding,
    ) void {
        var publication = self.beginObservation(phase, null);
        defer if (publication) |*value| value.finish();
        var trace: protocol.DiagnosticBuffer = .{};
        trace.append("{\"rui_test_phase\":") catch return;
        trace.appendJsonString(phase) catch return;
        trace.appendFmt(",\"at_ns\":\"{d}\",\"error\":", .{nowNs(self.io)}) catch return;
        trace.appendJsonString(@errorName(err)) catch return;
        trace.appendFmt(
            ",\"work_bytes\":\"{d}\",\"work_items\":\"{d}\",\"request_bytes\":\"{d}\",\"turn\":\"{d}\",\"operation\":\"{d}\",\"attempt\":\"{d}\"}}",
            .{ stats.work_bytes, stats.work_items, stats.request_bytes, binding.turn_id, binding.operation_id, binding.attempt_ordinal },
        ) catch return;
        self.writeTrace(&trace, &publication);
    }

    pub inline fn traceCompletionQueue(self: *Probes, queued_after: usize, binding: store_module.AttemptBinding) void {
        if (self.hooks.phase_trace) self.writeCompletionQueueTrace(queued_after, binding);
    }

    noinline fn writeCompletionQueueTrace(self: *Probes, queued_after: usize, binding: store_module.AttemptBinding) void {
        var publication = self.beginObservation("provider_completion_removed", null);
        defer if (publication) |*value| value.finish();
        var trace: protocol.DiagnosticBuffer = .{};
        trace.appendFmt(
            "{{\"rui_test_phase\":\"provider_completion_removed\",\"at_ns\":\"{d}\",\"queued_after\":\"{d}\",\"turn\":\"{d}\",\"operation\":\"{d}\",\"attempt\":\"{d}\"}}",
            .{ nowNs(self.io), queued_after, binding.turn_id, binding.operation_id, binding.attempt_ordinal },
        ) catch return;
        self.writeTrace(&trace, &publication);
    }

    pub fn traceBashExit(self: *Probes, observation: bash.Execution.LeaderObservation, binding: store_module.ActionAttemptBinding) void {
        if (observation == .none) return;
        self.traceAction("bash_exit_observed", binding);
        if (observation == .open_pipes) self.traceAction("bash_leader_observed_with_open_pipes", binding);
    }

    pub inline fn traceAction(self: *Probes, phase: []const u8, binding: store_module.ActionAttemptBinding) void {
        if (self.hooks.phase_trace) self.writeActionTrace(phase, binding, null);
    }

    pub fn traceTicketReady(self: *Probes, binding: store_module.ActionAttemptBinding, timing: store_module.TicketTiming) void {
        self.writeActionTrace("bash_ticket_ready", binding, timing);
    }

    noinline fn writeActionTrace(self: *Probes, phase: []const u8, binding: store_module.ActionAttemptBinding, timing: ?store_module.TicketTiming) void {
        var publication = self.beginObservation(phase, null);
        defer if (publication) |*value| value.finish();
        var trace: protocol.DiagnosticBuffer = .{};
        trace.append("{\"rui_test_phase\":") catch return;
        trace.appendJsonString(phase) catch return;
        trace.appendFmt(",\"at_ns\":\"{d}\",\"turn\":\"{d}\",\"operation\":\"{d}\",\"action\":\"{d}\"", .{
            if (timing) |value| value.ready_ns else nowNs(self.io),
            binding.turn_id,
            binding.parent_operation_id,
            binding.action_id,
        }) catch return;
        if (timing) |value| {
            if (value.group) |group| {
                inline for (comptime std.meta.fieldNames(@TypeOf(group))) |field|
                    trace.appendFmt(",\"" ++ field ++ "\":\"{d}\"", .{@field(group, field)}) catch return;
            }
        }
        trace.append("}") catch return;
        self.writeTrace(&trace, &publication);
    }

    pub inline fn traceOperationControl(
        self: *Probes,
        phase: []const u8,
        command_key: []const u8,
        binding: store_module.AttemptBinding,
    ) void {
        if (self.hooks.phase_trace) self.writeOperationControlTrace(phase, command_key, binding);
    }

    noinline fn writeOperationControlTrace(
        self: *Probes,
        phase: []const u8,
        command_key: []const u8,
        binding: store_module.AttemptBinding,
    ) void {
        var publication = self.beginObservation(phase, null);
        defer if (publication) |*value| value.finish();
        var trace: protocol.DiagnosticBuffer = .{};
        trace.append("{\"rui_test_phase\":") catch return;
        trace.appendJsonString(phase) catch return;
        trace.appendFmt(",\"at_ns\":\"{d}\",\"control_key\":", .{nowNs(self.io)}) catch return;
        trace.appendJsonString(command_key) catch return;
        trace.appendFmt(",\"turn\":\"{d}\",\"operation\":\"{d}\",\"attempt\":\"{d}\"}}", .{
            binding.turn_id,
            binding.operation_id,
            binding.attempt_ordinal,
        }) catch return;
        self.writeTrace(&trace, &publication);
    }

    pub inline fn traceActionControl(
        self: *Probes,
        phase: []const u8,
        command_key: []const u8,
        binding: store_module.ActionAttemptBinding,
    ) void {
        if (self.hooks.phase_trace) self.writeActionControlTrace(phase, command_key, binding);
    }

    noinline fn writeActionControlTrace(
        self: *Probes,
        phase: []const u8,
        command_key: []const u8,
        binding: store_module.ActionAttemptBinding,
    ) void {
        var publication = self.beginObservation(phase, null);
        defer if (publication) |*value| value.finish();
        var trace: protocol.DiagnosticBuffer = .{};
        trace.append("{\"rui_test_phase\":") catch return;
        trace.appendJsonString(phase) catch return;
        trace.appendFmt(",\"at_ns\":\"{d}\",\"control_key\":", .{nowNs(self.io)}) catch return;
        trace.appendJsonString(command_key) catch return;
        trace.appendFmt(",\"turn\":\"{d}\",\"operation\":\"{d}\",\"action\":\"{d}\"}}", .{
            binding.turn_id,
            binding.parent_operation_id,
            binding.action_id,
        }) catch return;
        self.writeTrace(&trace, &publication);
    }

    pub inline fn traceActionControlOutcome(
        self: *Probes,
        phase: []const u8,
        command_key: []const u8,
        attempted: bool,
        failed: bool,
        binding: store_module.ActionAttemptBinding,
    ) void {
        if (self.hooks.phase_trace) self.writeActionControlOutcomeTrace(phase, command_key, attempted, failed, binding);
    }

    noinline fn writeActionControlOutcomeTrace(
        self: *Probes,
        phase: []const u8,
        command_key: []const u8,
        attempted: bool,
        failed: bool,
        binding: store_module.ActionAttemptBinding,
    ) void {
        var publication = self.beginObservation(phase, null);
        defer if (publication) |*value| value.finish();
        var trace: protocol.DiagnosticBuffer = .{};
        trace.append("{\"rui_test_phase\":") catch return;
        trace.appendJsonString(phase) catch return;
        trace.appendFmt(",\"at_ns\":\"{d}\",\"control_key\":", .{nowNs(self.io)}) catch return;
        trace.appendJsonString(command_key) catch return;
        trace.appendFmt(",\"attempted\":{s},\"failed\":{s},\"turn\":\"{d}\",\"operation\":\"{d}\",\"action\":\"{d}\"}}", .{
            if (attempted) "true" else "false",
            if (failed) "true" else "false",
            binding.turn_id,
            binding.parent_operation_id,
            binding.action_id,
        }) catch return;
        self.writeTrace(&trace, &publication);
    }

    pub inline fn traceActionDeadline(
        self: *Probes,
        phase: []const u8,
        deadline_ns: u64,
        failed: bool,
        binding: store_module.ActionAttemptBinding,
    ) void {
        if (self.hooks.phase_trace) self.writeActionDeadlineTrace(phase, deadline_ns, failed, binding);
    }

    noinline fn writeActionDeadlineTrace(
        self: *Probes,
        phase: []const u8,
        deadline_ns: u64,
        failed: bool,
        binding: store_module.ActionAttemptBinding,
    ) void {
        var publication = self.beginObservation(phase, null);
        defer if (publication) |*value| value.finish();
        var trace: protocol.DiagnosticBuffer = .{};
        trace.append("{\"rui_test_phase\":") catch return;
        trace.appendJsonString(phase) catch return;
        trace.appendFmt(",\"at_ns\":\"{d}\",\"deadline_ns\":\"{d}\",\"failed\":{s},\"turn\":\"{d}\",\"operation\":\"{d}\",\"action\":\"{d}\"}}", .{
            nowNs(self.io),
            deadline_ns,
            if (failed) "true" else "false",
            binding.turn_id,
            binding.parent_operation_id,
            binding.action_id,
        }) catch return;
        self.writeTrace(&trace, &publication);
    }

    pub inline fn observeUnprocessedCompletions(self: *Probes, reactor: *provider.Reactor) void {
        const count: u64 = reactor.finishedCount();
        if (!self.noteUnprocessedCompletions(count)) return;
        if (self.hooks.phase_trace) self.writeUnprocessedCompletionsTrace(count);
    }

    noinline fn writeUnprocessedCompletionsTrace(self: *Probes, count: u64) void {
        var publication = self.beginObservation("native_completions_unprocessed", null);
        defer if (publication) |*value| value.finish();
        var trace: protocol.DiagnosticBuffer = .{};
        trace.appendFmt(
            "{{\"rui_test_phase\":\"native_completions_unprocessed\",\"at_ns\":\"{d}\",\"queued_after\":\"{d}\"}}",
            .{ nowNs(self.io), count },
        ) catch return;
        self.writeTrace(&trace, &publication);
    }

    pub inline fn traceTransfer(self: *Probes, transfer: *provider.Transfer, binding: store_module.AttemptBinding) void {
        if (self.hooks.phase_trace) self.writeTransferTrace(transfer, binding);
    }

    noinline fn writeTransferTrace(self: *Probes, transfer: *provider.Transfer, binding: store_module.AttemptBinding) void {
        var publication = self.beginObservation("codex_transfer", null);
        defer if (publication) |*value| value.finish();
        const observation = transfer.protocolObservation();
        const correlation = transfer.requestId();
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(correlation, &digest, .{});
        var trace: protocol.DiagnosticBuffer = .{};
        trace.appendFmt("{{\"rui_test_phase\":\"codex_transfer\",\"operation\":\"{d}\",\"new_connections\":{d},\"replays\":{d},\"correlation_present\":{s},\"correlation_sha256\":\"{x}\"}}", .{
            binding.operation_id,
            observation.new_connections,
            observation.replays,
            if (correlation.len != 0) "true" else "false",
            digest,
        }) catch unreachable;
        self.writeTrace(&trace, &publication);
    }

    pub inline fn traceSqliteDiagnostic(self: *Probes, store: *store_module.Store, subject: []const u8) void {
        if (self.hooks.phase_trace and self.hooks.sqlite_diagnostics) self.writeSqliteDiagnosticTrace(store, subject);
    }

    noinline fn writeSqliteDiagnosticTrace(self: *Probes, store: *store_module.Store, subject: []const u8) void {
        var publication = self.beginObservation("sqlite_diagnostic", subject);
        defer if (publication) |*value| value.finish();
        switch (store.diagnostic() catch return) {
            .sqlite => |*value| self.renderSqliteDiagnosticTrace(subject, value, &publication),
            .mysql => {},
        }
    }

    noinline fn renderSqliteDiagnosticTrace(self: *Probes, subject: []const u8, value: *const @FieldType(store_module.Diagnostic, "sqlite"), publication: *?TestObservation.Publication) void {
        var trace: protocol.DiagnosticBuffer = .{};
        trace.append("{\"rui_test_phase\":\"sqlite_diagnostic\",\"at_ns\":\"") catch return;
        trace.appendFmt("{d}", .{nowNs(self.io)}) catch return;
        trace.append("\",\"subject\":") catch return;
        trace.appendJsonString(subject) catch return;
        trace.append(",\"process_memory_scope\":\"SQLite process-global allocator; one Store per Host\",") catch return;
        appendOptionalUnsigned(&trace, "process_memory_current_bytes", value.process_memory_current_bytes) catch return;
        trace.append(",") catch return;
        appendOptionalUnsigned(&trace, "process_memory_highwater_bytes", value.process_memory_highwater_bytes) catch return;
        trace.append(",") catch return;
        appendOptionalUnsigned(&trace, "cache_used_bytes", value.cache_used_bytes) catch return;
        trace.append(",\"cache_used_scope\":\"connection-current approximate pager bytes\",") catch return;
        appendOptionalUnsigned(&trace, "cache_spills", value.cache_spills) catch return;
        trace.append(",\"cache_spills_scope\":\"connection cumulative mid-transaction spills\",") catch return;
        appendOptionalUnsigned(&trace, "hard_heap_limit_bytes", value.hard_heap_limit_bytes) catch return;
        trace.append(",") catch return;
        appendOptionalUnsigned(&trace, "page_size_bytes", value.page_size_bytes) catch return;
        trace.append(",") catch return;
        appendOptionalSigned(&trace, "cache_size_setting", value.cache_size_setting) catch return;
        trace.append(",\"cache_size_setting_scope\":\"raw PRAGMA cache_size; negative magnitude is suggested KiB, positive value is suggested pages\",") catch return;
        appendOptionalSigned(&trace, "cache_spill_threshold", value.cache_spill_threshold) catch return;
        trace.append(",") catch return;
        appendOptionalUnsigned(&trace, "mmap_size_bytes", value.mmap_size_bytes) catch return;
        trace.append(",") catch return;
        appendOptionalSigned(&trace, "synchronous", value.synchronous) catch return;
        trace.append(",") catch return;
        appendOptionalSigned(&trace, "temp_store", value.temp_store) catch return;
        trace.append(",") catch return;
        appendOptionalUnsigned(&trace, "busy_timeout_ms", value.busy_timeout_ms) catch return;
        trace.append(",\"journal_mode\":") catch return;
        if (value.journal_mode) |mode| {
            trace.appendJsonString(mode.slice()) catch return;
        } else trace.append("null") catch return;
        trace.append("}") catch return;
        self.writeTrace(&trace, publication);
    }
};

pub fn nowNs(io: std.Io) u64 {
    return @intCast(std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds);
}

const StderrSink = struct {
    fn write(_: StderrSink, bytes: []const u8) bool {
        return stderr.write(bytes);
    }
};

pub fn writeAllowance(diagnostic: *AllowanceDiagnostic, observation: provider.AllowanceObservation) void {
    diagnostic.write(observation, StderrSink{});
}

pub const AllowanceDiagnostic = struct {
    lost: std.atomic.Value(bool) = .init(false),

    pub fn write(self: *AllowanceDiagnostic, observation: provider.AllowanceObservation, sink: anytype) void {
        var buffer: [1024]u8 = undefined;
        const line = formatAllowance(observation, self.lost.load(.acquire), &buffer) catch {
            self.lost.store(true, .release);
            return;
        };
        if (!sink.write(line)) self.lost.store(true, .release);
    }
};

fn allowanceField(comptime T: type, field: provider.AllowanceField(T), buffer: []u8) []const u8 {
    return switch (field) {
        .missing => "missing",
        .invalid => "invalid",
        .value => |value| if (T == f64)
            std.fmt.bufPrint(buffer, "{e}", .{value}) catch "format_unavailable"
        else
            std.fmt.bufPrint(buffer, "{d}", .{value}) catch "format_unavailable",
    };
}

fn formatAllowance(observation: provider.AllowanceObservation, lost: bool, buffer: []u8) ![]const u8 {
    var values: [6][64]u8 = undefined;
    return std.fmt.bufPrint(buffer, "rui: allowance source_account=unconfirmed provider={s} turn={d} operation={d} attempt={d} status={d} observed_at={d} delivery=completion prior_loss={s} primary_used={s} primary_minutes={s} primary_reset_at={s} secondary_used={s} secondary_minutes={s} secondary_reset_at={s}\n", .{ observation.provider.slice(), observation.binding.turn_id, observation.binding.operation_id, observation.binding.attempt_ordinal, observation.status, observation.observed_at, if (lost) "true" else "false", allowanceField(f64, observation.primary.used, &values[0]), allowanceField(u64, observation.primary.minutes, &values[1]), allowanceField(u64, observation.primary.reset_at, &values[2]), allowanceField(f64, observation.secondary.used, &values[3]), allowanceField(u64, observation.secondary.minutes, &values[4]), allowanceField(u64, observation.secondary.reset_at, &values[5]) });
}

test "CM-54 allowance diagnostic delivers bounded typed records and reports loss" {
    const Sink = struct {
        fd: c_int,
        fn write(self: @This(), bytes: []const u8) bool {
            const count = std.c.write(self.fd, bytes.ptr, bytes.len);
            return count >= 0 and @as(usize, @intCast(count)) == bytes.len;
        }
    };
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    const flags = std.c.fcntl(fds[0], std.c.F.GETFL);
    try std.testing.expect(flags >= 0);
    const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
    try std.testing.expectEqual(@as(c_int, 0), std.c.fcntl(fds[0], std.c.F.SETFL, flags | nonblock));
    const output: Sink = .{ .fd = fds[1] };
    var diagnostic: AllowanceDiagnostic = .{};
    const sparse: provider.AllowanceObservation = .{
        .binding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 2, .attempt_ordinal = 3 },
        .provider = connection.Name.parse("codex").?,
        .status = 200,
        .observed_at = 123,
        .primary = .{ .used = .{ .value = 9.5 }, .reset_at = .invalid },
    };
    var buffer: [1024]u8 = undefined;
    diagnostic.write(sparse, output);
    var count = std.c.read(fds[0], &buffer, buffer.len);
    try std.testing.expect(count > 0);
    try std.testing.expectEqualStrings("rui: allowance source_account=unconfirmed provider=codex turn=1 operation=2 attempt=3 status=200 observed_at=123 delivery=completion prior_loss=false primary_used=9.5e0 primary_minutes=missing primary_reset_at=invalid secondary_used=missing secondary_minutes=missing secondary_reset_at=missing\n", buffer[0..@intCast(count)]);
    const extreme: provider.AllowanceObservation = .{
        .binding = .{ .session = "abcdef".*, .turn_id = std.math.maxInt(u64), .operation_id = std.math.maxInt(u64), .attempt_ordinal = std.math.maxInt(u64) },
        .provider = connection.Name.parse("chatgpt").?,
        .status = 599,
        .observed_at = std.math.maxInt(i64),
        .primary = .{ .used = .{ .value = std.math.floatMax(f64) }, .minutes = .{ .value = std.math.maxInt(u64) } },
    };
    diagnostic.write(extreme, output);
    count = std.c.read(fds[0], &buffer, buffer.len);
    try std.testing.expect(count > 0);
    try std.testing.expectEqualStrings("rui: allowance source_account=unconfirmed provider=chatgpt turn=18446744073709551615 operation=18446744073709551615 attempt=18446744073709551615 status=599 observed_at=9223372036854775807 delivery=completion prior_loss=false primary_used=1.7976931348623157e308 primary_minutes=18446744073709551615 primary_reset_at=missing secondary_used=missing secondary_minutes=missing secondary_reset_at=missing\n", buffer[0..@intCast(count)]);

    diagnostic.write(sparse, Sink{ .fd = fds[0] });
    var pollfds = [_]std.posix.pollfd{.{ .fd = fds[0], .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&pollfds, 0));
    diagnostic.write(sparse, output);
    count = std.c.read(fds[0], &buffer, buffer.len);
    try std.testing.expect(count > 0);
    try std.testing.expectEqualStrings("rui: allowance source_account=unconfirmed provider=codex turn=1 operation=2 attempt=3 status=200 observed_at=123 delivery=completion prior_loss=true primary_used=9.5e0 primary_minutes=missing primary_reset_at=invalid secondary_used=missing secondary_minutes=missing secondary_reset_at=missing\n", buffer[0..@intCast(count)]);
}

pub fn testGateActive(path: []const u8) bool {
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0) catch return false;
    _ = std.c.close(fd);
    return true;
}

fn appendOptionalUnsigned(
    trace: *protocol.DiagnosticBuffer,
    name: []const u8,
    value: ?u64,
) !void {
    try trace.appendJsonString(name);
    try trace.append(":");
    if (value) |present| {
        try trace.appendFmt("{d}", .{present});
    } else try trace.append("null");
}

fn appendOptionalSigned(
    trace: *protocol.DiagnosticBuffer,
    name: []const u8,
    value: ?i64,
) !void {
    try trace.appendJsonString(name);
    try trace.append(":");
    if (value) |present| {
        try trace.appendFmt("{d}", .{present});
    } else try trace.append("null");
}

pub const SettlementTrace = struct {
    probes: *Probes,
    binding: store_module.AttemptBinding,

    pub fn init(probes: *Probes, binding: store_module.AttemptBinding) SettlementTrace {
        return .{ .probes = probes, .binding = binding };
    }

    pub fn storeTrace(self: *SettlementTrace) ?store_module.SettlementTrace {
        if (!self.probes.hooks.phase_trace) return null;
        return .{ .context = self, .mark_fn = markStore };
    }

    fn markStore(context: *anyopaque, phase: store_module.SettlementTracePhase) void {
        const self: *SettlementTrace = @ptrCast(@alignCast(context));
        self.probes.traceOperation(switch (phase) {
            .lock_requested => "settlement_lock_requested",
            .lock_acquired => "settlement_lock_acquired",
            .transaction_active => "settlement_transaction_active",
            .settlement_complete => "settlement_complete",
        }, self.binding);
    }
};

test "every --fault name reaches its own hook and nothing else" {
    for (std.enums.values(Hooks.Failure)) |failure| {
        var buffer: [64]u8 = undefined;
        const name = buffer[0..@tagName(failure).len];
        _ = std.mem.replace(u8, @tagName(failure), "_", "-", name);
        var hooks: Hooks = .{};
        try hooks.inject(name);
        for (std.enums.values(Hooks.Failure)) |other|
            try std.testing.expectEqual(other == failure, hooks.fails(other));
        try std.testing.expectEqual(bash.LifecycleFault.none, hooks.bash_lifecycle);
    }
    const lifecycles = [_]struct { []const u8, bash.LifecycleFault }{
        .{ "bash-observe", .observe },
        .{ "bash-reap", .reap },
        .{ "bash-reap-watchdog", .reap_watchdog },
        .{ "bash-group-probe", .group_probe },
        .{ "bash-tail-snapshot", .tail_snapshot },
        .{ "bash-signal", .signal },
        .{ "bash-cleanup-watchdog", .cleanup_watchdog },
    };
    for (lifecycles) |case| {
        var hooks: Hooks = .{};
        try hooks.inject(case[0]);
        try std.testing.expectEqual(case[1], hooks.bash_lifecycle);
        for (std.enums.values(Hooks.Failure)) |failure| try std.testing.expect(!hooks.fails(failure));
    }
    var hooks: Hooks = .{};
    for ([_][]const u8{ "bash-none", "none", "retention-removal", "content_acquire", "content-acquire-", "" }) |name|
        try std.testing.expectError(error.UnknownFault, hooks.inject(name));
}

test "required Bash observations publish while optional stderr custody is held" {
    const native = @import("posix");
    inline for (.{ TestObservation.Plan.bash_cleanup, TestObservation.Plan.bash_pipes }) |plan| {
        var descriptors: [2]c_int = undefined;
        try std.testing.expectEqual(@as(c_int, 0), native.pipe(&descriptors));
        defer _ = native.close(descriptors[0]);
        for (descriptors) |fd| {
            try std.testing.expectEqual(@as(c_int, 0), native.fcntl(fd, native.F_SETFL, @as(c_int, native.O_NONBLOCK)));
        }
        const backing = native.tmpfile() orelse return error.TestUnexpectedResult;
        defer _ = native.fclose(backing);
        try std.testing.expectEqual(@as(c_int, 0), native.ftruncate(native.fileno(backing), TestObservation.state_bytes));
        var observation = try TestObservation.init(descriptors[1], native.dup(native.fileno(backing)), plan, 37);
        defer observation.close();
        var probes: Probes = .{ .io = std.testing.io, .hooks = .{ .phase_trace = true }, .observation = observation };
        try std.testing.expect(stderr.tryAcquire());
        defer stderr.release();
        var count: u64 = 0;
        inline for (.{ "cleanup_started", "cleanup_release_observed", "cleanup_completed", "inspection_captured", "bash_leader_observed_with_open_pipes", "control_store_complete" }) |phase| {
            if (std.mem.eql(u8, phase, "inspection_captured") or std.mem.eql(u8, phase, "control_store_complete")) {
                probes.traceSubject(phase, "command_key", "required");
            } else {
                probes.traceAction(phase, .{ .session = "abcdef".*, .turn_id = 1, .parent_operation_id = 2, .action_id = 3 });
            }
            const selected = if (plan == .bash_cleanup)
                std.mem.startsWith(u8, phase, "cleanup_") or std.mem.eql(u8, phase, "inspection_captured")
            else
                std.mem.eql(u8, phase, "bash_leader_observed_with_open_pipes") or std.mem.eql(u8, phase, "control_store_complete");
            var bytes: [TestObservation.record_bytes]u8 = undefined;
            const length = native.read(descriptors[0], &bytes, bytes.len);
            if (selected) {
                count += 1;
                try std.testing.expect(length >= 28);
                const frame = bytes[0..@intCast(length)];
                try std.testing.expectEqual(@as(u8, 0), frame[3]);
                try std.testing.expectEqual(count, std.mem.readInt(u64, frame[4..12], .little));
                try std.testing.expect(std.mem.indexOf(u8, frame, phase) != null);
            } else {
                try std.testing.expectEqual(@as(isize, -1), length);
            }
            try std.testing.expectEqual(count * 2, observation.shared.state.load(.acquire));
            try std.testing.expectEqual(@as(u64, 0), observation.shared.active.load(.acquire));
        }
        try std.testing.expect(probes.trace_lost.load(.acquire));
    }
}

fn tempStorePath(tmp: *std.testing.TmpDir, out: []u8) ![]const u8 {
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    return std.fmt.bufPrint(out, "{s}/store", .{root});
}

fn withTraceSink(io: std.Io, plan: TestObservation.Plan, hooks: Hooks, dir: std.Io.Dir, body: *const fn (*Probes, c_int, std.Io.Dir) anyerror!void) !void {
    const native = @import("posix");
    var descriptors: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), native.pipe(&descriptors));
    defer _ = native.close(descriptors[0]);
    for (descriptors) |fd| {
        try std.testing.expectEqual(@as(c_int, 0), native.fcntl(fd, native.F_SETFL, @as(c_int, native.O_NONBLOCK)));
    }
    const backing = native.tmpfile() orelse return error.TestUnexpectedResult;
    defer _ = native.fclose(backing);
    try std.testing.expectEqual(@as(c_int, 0), native.ftruncate(native.fileno(backing), TestObservation.state_bytes));
    var observation = try TestObservation.init(descriptors[1], native.dup(native.fileno(backing)), plan, 37);
    defer observation.close();
    try std.testing.expect(stderr.tryAcquire());
    defer stderr.release();
    var traced = hooks;
    traced.phase_trace = true;
    var probes: Probes = .{ .io = io, .hooks = traced, .observation = observation };
    try body(&probes, descriptors[0], dir);
}

fn countTraces(read_fd: c_int, phase: []const u8) error{TestUnexpectedResult}!usize {
    const native = @import("posix");
    var count: usize = 0;
    var bytes: [4 * TestObservation.record_bytes]u8 = undefined;
    var held: usize = 0;
    while (true) {
        const length = native.read(read_fd, bytes[held..].ptr, bytes.len - held);
        if (length > 0) held += @intCast(length);
        var start: usize = 0;
        while (held - start >= 2) {
            const frame = std.mem.readInt(u16, bytes[start..][0..2], .little);
            if (frame < 2 or held - start < frame) break;
            if (std.mem.indexOf(u8, bytes[start..][0..frame], phase) == null) return error.TestUnexpectedResult;
            count += 1;
            start += frame;
        }
        std.mem.copyForwards(u8, bytes[0 .. held - start], bytes[start..held]);
        held -= start;
        if (length <= 0) {
            std.debug.assert(held == 0);
            return count;
        }
    }
}

const HoldSleep = struct {
    var read_fd: c_int = -1;
    var phase: []const u8 = "";
    var requested: ?std.Io.Timeout = null;
    var traced_before: usize = 0;

    fn sleep(_: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        requested = timeout;
        traced_before +|= countTraces(read_fd, phase) catch std.math.maxInt(usize);
    }
};

const HoldRow = struct { point: Hooks.Pause, delay_ms: i64, phase: []const u8 };
var hold_row: HoldRow = undefined;

fn holdCase(probes: *Probes, read_fd: c_int, dir: std.Io.Dir) anyerror!void {
    _ = dir;
    HoldSleep.read_fd = read_fd;
    HoldSleep.phase = hold_row.phase;
    HoldSleep.requested = null;
    HoldSleep.traced_before = 0;
    probes.holdAt(hold_row.point);
    if (hold_row.delay_ms == 0) {
        try std.testing.expect(HoldSleep.requested == null);
    } else {
        try std.testing.expectEqual(@as(usize, 1), HoldSleep.traced_before);
        const requested = HoldSleep.requested orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(i96, hold_row.delay_ms) * std.time.ns_per_ms, requested.duration.raw.nanoseconds);
        try std.testing.expectEqual(std.Io.Clock.awake, requested.duration.clock);
    }
    try std.testing.expectEqual(@as(usize, 0), try countTraces(read_fd, hold_row.phase));
}

fn retryCase(probes: *Probes, read_fd: c_int, dir: std.Io.Dir) anyerror!void {
    try std.testing.expectEqual(@as(usize, 0), try countTraces(read_fd, "exhausted_retry_recovery_held"));
    try dir.writeFile(std.testing.io, .{ .sub_path = "retry-gate", .data = "" });
    probes.retryRecovered();
    probes.retryRecovered();
    try std.testing.expectEqual(@as(usize, 1), try countTraces(read_fd, "exhausted_retry_recovery_held"));
    try std.testing.expect(probes.releaseRetryRecovery());
    try dir.deleteFile(std.testing.io, "retry-gate");
    try std.testing.expect(!probes.releaseRetryRecovery());
    try dir.writeFile(std.testing.io, .{ .sub_path = "retry-gate", .data = "" });
    probes.retryRecovered();
    try std.testing.expect(!probes.releaseRetryRecovery());
    try std.testing.expectEqual(@as(usize, 0), try countTraces(read_fd, "exhausted_retry_recovery_held"));
    try dir.deleteFile(std.testing.io, "retry-gate");
}

fn unconfiguredRetryCase(probes: *Probes, read_fd: c_int, dir: std.Io.Dir) anyerror!void {
    try dir.writeFile(std.testing.io, .{ .sub_path = "retry-gate", .data = "" });
    defer dir.deleteFile(std.testing.io, "retry-gate") catch {};
    probes.retryRecovered();
    try std.testing.expect(!probes.releaseRetryRecovery());
    try std.testing.expectEqual(@as(usize, 0), try countTraces(read_fd, "exhausted_retry_recovery_held"));
}

fn unconfiguredBashCase(probes: *Probes, read_fd: c_int, dir: std.Io.Dir) anyerror!void {
    const binding: store_module.ActionAttemptBinding = .{ .session = "abcdef".*, .turn_id = 1, .parent_operation_id = 2, .action_id = 3 };
    try dir.writeFile(std.testing.io, .{ .sub_path = "bash-gate", .data = "" });
    defer dir.deleteFile(std.testing.io, "bash-gate") catch {};
    try std.testing.expect(!probes.bashReclaimHeld(binding, true));
    try std.testing.expect(!probes.bashReclaimHeld(binding, false));
    try std.testing.expectEqual(@as(usize, 0), try countTraces(read_fd, "cleanup_release_observed"));
}

fn bashCase(probes: *Probes, read_fd: c_int, dir: std.Io.Dir) anyerror!void {
    const binding: store_module.ActionAttemptBinding = .{ .session = "abcdef".*, .turn_id = 1, .parent_operation_id = 2, .action_id = 3 };
    try dir.writeFile(std.testing.io, .{ .sub_path = "bash-gate", .data = "" });
    try std.testing.expect(probes.bashReclaimHeld(binding, false));
    try std.testing.expect(probes.bashReclaimHeld(binding, true));
    try std.testing.expectEqual(@as(usize, 0), try countTraces(read_fd, "cleanup_release_observed"));
    try dir.deleteFile(std.testing.io, "bash-gate");
    try std.testing.expect(!probes.bashReclaimHeld(binding, true));
    try std.testing.expectEqual(@as(usize, 0), try countTraces(read_fd, "cleanup_release_observed"));
    try std.testing.expect(!probes.bashReclaimHeld(binding, false));
    try std.testing.expectEqual(@as(usize, 1), try countTraces(read_fd, "cleanup_release_observed"));
}

test "SH-128 each configured test hold traces once then asks for its delay, unconfigured holds and gates do nothing, and the retry and Bash reclaim gates hold while present" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var retry_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var bash_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var hold_vtable = std.testing.io.vtable.*;
    hold_vtable.sleep = HoldSleep.sleep;
    var hold_io = std.testing.io;
    hold_io.vtable = &hold_vtable;
    const action: store_module.ActionAttemptBinding = .{ .session = "abcdef".*, .turn_id = 1, .parent_operation_id = 2, .action_id = 3 };
    const model: store_module.AttemptBinding = .{ .session = "abcdef".*, .turn_id = 4, .operation_id = 5, .attempt_ordinal = 6 };
    for ([_]i64{ 0, 7 }) |delay_ms| {
        for ([_]HoldRow{
            .{ .point = .{ .action_launch = action }, .delay_ms = delay_ms, .phase = "prepared_before_handoff" },
            .{ .point = .{ .model_launch = model }, .delay_ms = delay_ms, .phase = "prepared_before_handoff" },
            .{ .point = .{ .action_result = action }, .delay_ms = delay_ms, .phase = "sealed_before_settlement" },
            .{ .point = .{ .model_result = model }, .delay_ms = delay_ms, .phase = "sealed_before_settlement" },
        }) |row| {
            hold_row = row;
            var hooks: Hooks = .{};
            hooks.pauses.getPtr(std.meta.activeTag(row.point)).delay_ms = row.delay_ms;
            try withTraceSink(hold_io, .control, hooks, tmp.dir, holdCase);
        }
    }
    try withTraceSink(std.testing.io, .dispatch, .{}, tmp.dir, unconfiguredRetryCase);
    try withTraceSink(std.testing.io, .bash_cleanup, .{}, tmp.dir, unconfiguredBashCase);
    try withTraceSink(std.testing.io, .dispatch, .{ .retry_recovery_gate_path = try std.fmt.bufPrint(&retry_buffer, "{s}/retry-gate", .{root}) }, tmp.dir, retryCase);
    try withTraceSink(std.testing.io, .bash_cleanup, .{ .bash_reclaim_gate_path = try std.fmt.bufPrint(&bash_buffer, "{s}/bash-gate", .{root}) }, tmp.dir, bashCase);
}

const ReleasingSleep = struct {
    var remaining: usize = 0;

    fn sleep(_: ?*anyopaque, _: std.Io.Timeout) std.Io.Cancelable!void {
        remaining -= 1;
        if (remaining == 0) stderr.release();
    }
};

fn contendedCase(probes: *Probes, _: c_int, dir: std.Io.Dir) anyerror!void {
    const output = try dir.createFile(std.testing.io, "stderr", .{ .read = true });
    defer output.close(std.testing.io);
    const saved = std.c.dup(2);
    if (saved < 0) return error.TestRedirectFailed;
    defer _ = std.c.close(saved);
    {
        if (std.c.dup2(output.handle, 2) != 2) return error.TestRedirectFailed;
        defer std.debug.assert(std.c.dup2(saved, 2) == 2);
        probes.traceSubject("contended", "path", "kept");
    }
    var bytes: [1024]u8 = undefined;
    const written = bytes[0..try output.readPositionalAll(std.testing.io, &bytes, 0)];
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, written, "\n"));
    const line = try std.json.parseFromSlice(struct { rui_test_phase: []const u8, subject_kind: []const u8, subject: []const u8, trace_lost: bool }, std.testing.allocator, written, .{ .ignore_unknown_fields = true });
    defer line.deinit();
    try std.testing.expectEqualDeep(@TypeOf(line.value){ .rui_test_phase = "contended", .subject_kind = "path", .subject = "kept", .trace_lost = false }, line.value);
    try std.testing.expect(!probes.trace_lost.load(.acquire));
    try std.testing.expect(stderr.tryAcquire());
}

test "a trace line waits for another writer to let go of stderr" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var vtable = std.testing.io.vtable.*;
    vtable.sleep = ReleasingSleep.sleep;
    var io = std.testing.io;
    io.vtable = &vtable;
    for ([_]usize{ 1, 19 }) |held| {
        ReleasingSleep.remaining = held;
        try withTraceSink(io, .control, .{}, tmp.dir, contendedCase);
    }
}

fn disabledCase(probes: *Probes, _: c_int, _: std.Io.Dir) anyerror!void {
    stderr.disableForTesting();
    defer stderr.enableForTesting();
    probes.traceSubject("disabled", "path", "lost");
    try std.testing.expect(probes.trace_lost.load(.acquire));
}

test "a trace line never waits for a stderr that is disabled for good" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var vtable = std.testing.io.vtable.*;
    vtable.sleep = ReleasingSleep.sleep;
    var io = std.testing.io;
    io.vtable = &vtable;
    ReleasingSleep.remaining = 20;
    try withTraceSink(io, .control, .{}, tmp.dir, disabledCase);
    try std.testing.expectEqual(20, ReleasingSleep.remaining);
}

test "SH-124 Host phases only move forward and the phase readers follow them" {
    for (std.enums.values(Phase)) |start| {
        for (std.enums.values(Phase)) |target| {
            errdefer std.debug.print("phases: {t} then {t}\n", .{ start, target });
            var lifecycle = Lifecycle.init(std.testing.io, undefined, false, null, null);
            try std.testing.expectEqual(Phase.open, lifecycle.advance(start));
            try std.testing.expectEqual(start, lifecycle.advance(target));
            const later = if (@backingInt(target) > @backingInt(start)) target else start;
            try std.testing.expectEqual(later == .open, lifecycle.launchAllowed());
            try std.testing.expectEqual(later == .stopping, lifecycle.stopping());
            try std.testing.expectEqual(later == .ending or later == .stopping, lifecycle.executionEnding());
        }
    }
}

test "retained cleanup keeps its first cause through competing failures and unavailable diagnostics" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var writer = try HostDiagnostics.open(io, tmp.dir, HostDiagnostics.default_cap_bytes);
    defer writer.close();
    try writer.dir.createDir(io, "host-1.jsonl", .default_dir);
    var lifecycle = Lifecycle.init(io, undefined, false, null, null);
    lifecycle.attachDiagnostics(&writer);
    lifecycle.retainDispatchFence("request scratch unlink", error.Unexpected);
    try std.testing.expect(writer.failure != null);
    lifecycle.retainDispatchFence("Bash resource reclamation", error.NoSpaceLeft);
    const cause = lifecycle.retainedCause().?;
    try std.testing.expectEqualStrings("request scratch unlink", cause.phase.slice());
    try std.testing.expectEqualStrings("Unexpected", cause.detail.slice());
    try std.testing.expect(!lifecycle.launchAllowed());
    lifecycle.fenceDispatch("Store commit", error.StoreFenced);
    try std.testing.expect(lifecycle.retainedCause() == null);
    try std.testing.expect(lifecycle.stopping());
}

test "SH-129 a StoreFenced echo that fences first still leaves the cause its line, once" {
    const rows = [_]struct { previous: Phase, target: Phase, echo: bool, echo_fenced: bool, line: FenceLine }{
        .{ .previous = .open, .target = .stopping, .echo = false, .echo_fenced = false, .line = .first },
        .{ .previous = .open, .target = .stopping, .echo = true, .echo_fenced = false, .line = .first },
        .{ .previous = .fenced, .target = .stopping, .echo = true, .echo_fenced = false, .line = .first },
        .{ .previous = .stopping, .target = .stopping, .echo = false, .echo_fenced = true, .line = .cause },
        .{ .previous = .stopping, .target = .stopping, .echo = true, .echo_fenced = true, .line = .none },
        .{ .previous = .stopping, .target = .stopping, .echo = false, .echo_fenced = false, .line = .none },
        .{ .previous = .stopping, .target = .stopping, .echo = true, .echo_fenced = false, .line = .none },
        .{ .previous = .stopping, .target = .fenced, .echo = false, .echo_fenced = true, .line = .none },
        .{ .previous = .ending, .target = .fenced, .echo = false, .echo_fenced = false, .line = .none },
    };
    for (rows) |row| {
        errdefer std.debug.print("row: {any}\n", .{row});
        try std.testing.expectEqual(row.line, fenceLine(row.previous, row.target, row.echo, row.echo_fenced));
    }
    var lifecycle = Lifecycle.init(std.testing.io, undefined, false, null, null);
    try std.testing.expectEqual(FenceLine.first, lifecycle.fence(.stopping, "app call deadline read", error.StoreFenced));
    try std.testing.expectEqual(FenceLine.none, lifecycle.fence(.stopping, "turn read", error.StoreFenced));
    try std.testing.expectEqual(FenceLine.cause, lifecycle.fence(.stopping, "result observation", error.ResultReadFailed));
    try std.testing.expectEqual(FenceLine.none, lifecycle.fence(.stopping, "result observation", error.ResultReadFailed));
    try std.testing.expect(lifecycle.stopping());
    try std.testing.expect(!lifecycle.endsAsAsked());
}

test "launch contention retries immediately but recovery waits for the ownership wake" {
    var lifecycle = Lifecycle.init(std.testing.io, undefined, false, null, null);
    try lifecycle.tryLaunch();
    try std.testing.expect(!lifecycle.beginSharedLaunch());
    lifecycle.endLaunch();
    try std.testing.expect(lifecycle.dispatchWakeIsSet());
    lifecycle.resetDispatchWake();
    lifecycle.launchGate().block(std.testing.io, 0);
    for (0..3) |_| {
        try std.testing.expect(!lifecycle.beginSharedLaunch());
        try std.testing.expect(!lifecycle.dispatchWakeIsSet());
    }
}

test "SH-125 an effect launch runs only while open, is refused in every other phase, and releases its lock after a failed launch" {
    const Launch = struct {
        fn run(calls: *usize) !void {
            calls.* += 1;
        }

        fn fail(calls: *usize) !void {
            calls.* += 1;
            return error.TestLaunchFailure;
        }
    };
    const rows = [_]struct { phase: Phase, runs: bool }{
        .{ .phase = .open, .runs = true },
        .{ .phase = .fenced, .runs = false },
        .{ .phase = .ending, .runs = false },
        .{ .phase = .stopping, .runs = false },
    };
    for (rows) |row| {
        errdefer std.debug.print("phase: {t}\n", .{row.phase});
        var lifecycle = Lifecycle.init(std.testing.io, undefined, false, null, null);
        _ = lifecycle.advance(row.phase);
        try std.testing.expectEqual(row.runs, lifecycle.launchAllowed());
        var calls: usize = 0;
        if (row.runs) {
            try lifecycle.tryLaunch();
            try std.testing.expectError(error.LaunchDeferred, lifecycle.tryLaunch());
            lifecycle.endLaunch();
            try lifecycle.withEffectLaunch(&calls, Launch.run);
        } else {
            try std.testing.expectError(error.HostDispatchSuppressed, lifecycle.tryLaunch());
            try std.testing.expectError(error.HostDispatchSuppressed, lifecycle.withEffectLaunch(&calls, Launch.run));
        }
        try std.testing.expectEqual(@as(usize, if (row.runs) 1 else 0), calls);
    }
    var lifecycle = Lifecycle.init(std.testing.io, undefined, false, null, null);
    var calls: usize = 0;
    try std.testing.expectError(error.TestLaunchFailure, lifecycle.withEffectLaunch(&calls, Launch.fail));
    try lifecycle.withEffectLaunch(&calls, Launch.run);
    try std.testing.expectEqual(@as(usize, 2), calls);
}

test "SH-126 an asked stop leaves the stop record only when it is what stops the Host, and the next start removes it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tempStorePath(&tmp, &path_buffer);
    for (std.enums.values(Phase)) |before| {
        errdefer std.debug.print("phase before the ask: {t}\n", .{before});
        var lease = try platform.StoreLease.acquire(io, path);
        defer lease.release();
        try lease.prepareForServing(false);
        try std.testing.expectEqual(platform.StoreLease.LastStop.unasked, platform.StoreLease.lastStop(io, path));
        var lifecycle = Lifecycle.init(io, &lease, false, null, null);
        _ = lifecycle.advance(before);
        try std.testing.expectEqual(platform.StoreLease.LastStop.unasked, platform.StoreLease.lastStop(io, path));
        const stopped = before != .stopping;
        try std.testing.expectEqual(stopped, lifecycle.stopAsked());
        try std.testing.expect(lifecycle.stopping());
        try std.testing.expectEqual(before == .open, lifecycle.endsAsAsked());
        try std.testing.expectEqual(if (stopped) platform.StoreLease.LastStop.asked else .unasked, platform.StoreLease.lastStop(io, path));
        try std.testing.expect(!lifecycle.stopAsked());
        try std.testing.expectEqual(if (stopped) platform.StoreLease.LastStop.asked else .unasked, platform.StoreLease.lastStop(io, path));
        try lease.prepareForServing(false);
        try std.testing.expectEqual(platform.StoreLease.LastStop.unasked, platform.StoreLease.lastStop(io, path));
    }
}

test "SH-127 a draining stop holds new Turns, only tightens, outlives an operator release, and records how it ended" {
    const io = std.testing.io;
    const Clock = struct {
        const at_ns: i96 = 5 * std.time.ns_per_s;
        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (clock != .awake) return std.testing.io.vtable.now(userdata, clock);
            return .fromNanoseconds(at_ns);
        }
    };
    var clock_vtable = std.testing.io.vtable.*;
    clock_vtable.now = Clock.now;
    var clock_io = std.testing.io;
    clock_io.vtable = &clock_vtable;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tempStorePath(&tmp, &path_buffer);
    for ([_]?host_drain.Outcome{ .finished, .deadline, null }) |ending| {
        errdefer std.debug.print("ending: {?t}\n", .{ending});
        var lease = try platform.StoreLease.acquire(io, path);
        defer lease.release();
        try lease.prepareForServing(false);
        var lifecycle = Lifecycle.init(clock_io, &lease, false, null, null);
        try std.testing.expect(!lifecycle.turnsHeld());
        const first = lifecycle.askStop(try .seconds(60));
        try std.testing.expectEqual(host_drain.Ask{ .drain = .{ .until_ns = Clock.at_ns + 60 * std.time.ns_per_s, .changed = true } }, first);
        try std.testing.expect(lifecycle.turnsHeld() and !lifecycle.stopping());
        try std.testing.expectEqual(host_drain.Record.draining, platform.StoreLease.stopRecord(io, path));
        const longer = lifecycle.askStop(try .seconds(600));
        try std.testing.expectEqual(host_drain.Ask{ .drain = .{ .until_ns = first.drain.until_ns, .changed = false } }, longer);
        const shorter = lifecycle.askStop(try .seconds(1));
        try std.testing.expectEqual(host_drain.Ask{ .drain = .{ .until_ns = Clock.at_ns + std.time.ns_per_s, .changed = true } }, shorter);
        try std.testing.expectEqual(shorter.drain.until_ns, lifecycle.drainUntil().?);
        lifecycle.setTurnsPaused(false);
        try std.testing.expect(lifecycle.turnsHeld());
        if (ending) |outcome| {
            try std.testing.expect(lifecycle.finishDrain(outcome));
            try std.testing.expectEqual(host_drain.Record.of(outcome), platform.StoreLease.stopRecord(io, path));
            try std.testing.expect(!lifecycle.stopAsked());
        } else {
            try std.testing.expect(lifecycle.stopAsked());
            try std.testing.expectEqual(host_drain.Record.superseded, platform.StoreLease.stopRecord(io, path));
            try std.testing.expect(!lifecycle.finishDrain(.finished));
        }
        try std.testing.expect(lifecycle.stopping() and lifecycle.endsAsAsked());
        try std.testing.expectEqual(if (ending == .finished) Stop.normal else Stop.forced, try lifecycle.ending(null));
        try std.testing.expectEqual(host_drain.Ask.already_stopping, lifecycle.askStop(try .seconds(60)));
        try std.testing.expectEqual(platform.StoreLease.LastStop.asked, platform.StoreLease.lastStop(io, path));
    }
}

test "a fence before or during an asked stop makes the Host end effect-aware, and a fence after it does not" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try tempStorePath(&tmp, &path_buffer);
    const Order = enum { fence_then_stop, fence_then_drain_finished, drain_then_fence_then_finished, stop_then_fence };
    for (std.enums.values(Order)) |order| {
        for ([_]Phase{ .fenced, .stopping }) |fence| {
            errdefer std.debug.print("order {t}, fence to {t}\n", .{ order, fence });
            var lease = try platform.StoreLease.acquire(io, path);
            defer lease.release();
            try lease.prepareForServing(false);
            var lifecycle = Lifecycle.init(io, &lease, false, null, null);
            switch (order) {
                .fence_then_stop => {
                    _ = lifecycle.fence(fence, "test", error.ResultReadFailed);
                    _ = lifecycle.stopAsked();
                },
                .fence_then_drain_finished => {
                    _ = lifecycle.fence(fence, "test", error.ResultReadFailed);
                    _ = lifecycle.askStop(try .seconds(60));
                    _ = lifecycle.finishDrain(.finished);
                },
                .drain_then_fence_then_finished => {
                    _ = lifecycle.askStop(try .seconds(60));
                    _ = lifecycle.fence(fence, "test", error.ResultReadFailed);
                    _ = lifecycle.finishDrain(.finished);
                },
                .stop_then_fence => {
                    try std.testing.expect(lifecycle.stopAsked());
                    _ = lifecycle.fence(fence, "test", error.ResultReadFailed);
                },
            }
            try std.testing.expect(lifecycle.stopping());
            const clean = order == .stop_then_fence;
            try std.testing.expectEqual(clean, lifecycle.endsAsAsked());
            if (clean) try intakeEnding(null, lifecycle.endsAsAsked()) else try std.testing.expectError(error.EffectAwareShutdown, intakeEnding(null, lifecycle.endsAsAsked()));
        }
    }
}

test "CM-55 allowance observer Host tuning is default off and explicitly enabled" {
    var refusal: cli_grammar.Refusal = undefined;
    const absent = try serve_grammar.definition.parseSyntax(&.{}, std.testing.allocator, &refusal);
    const enabled = try serve_grammar.definition.parseSyntax(&.{"--observe-allowance"}, std.testing.allocator, &refusal);
    try std.testing.expect(!(try Tuning.fromOptions(&absent)).hooks.observe_allowance);
    try std.testing.expect((try Tuning.fromOptions(&enabled)).hooks.observe_allowance);
}

test "fatal transport stops dispatch and wakes intake during Store redo" {
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(0, std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    var redo: store_module.Store.LaunchGate = .{};
    redo.block(std.testing.io, 0);
    var lifecycle = Lifecycle.init(std.testing.io, undefined, false, fds[1], &redo);
    try std.testing.expect(lifecycle.acceptsPreparation());
    lifecycle.fenceDispatch("transport reactor", error.TransportFailed);
    _ = std.c.close(fds[1]);
    try std.testing.expect(lifecycle.stopping());
    var bytes: [2]u8 = undefined;
    try std.testing.expectEqual(1, std.c.read(fds[0], &bytes, bytes.len));
}

test "fatal ownership stops dispatch even with a sibling in recovery" {
    var redo: store_module.Store.LaunchGate = .{};
    redo.block(std.testing.io, 1);
    var lifecycle = Lifecycle.init(std.testing.io, undefined, false, null, &redo);
    try std.testing.expect(lifecycle.acceptsPreparation());
    try std.testing.expect(!lifecycle.launchAllowed());
    lifecycle.fenceDispatch("lane reclaim", error.OwnershipLost);
    try std.testing.expect(!lifecycle.acceptsPreparation());
    try std.testing.expect(lifecycle.stopping());
    try std.testing.expect(!lifecycle.launchAllowed());
}
