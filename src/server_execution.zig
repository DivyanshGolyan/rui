const DispatchWake = @import("DispatchWake.zig");
const provider_facts = @import("provider_diagnostics.zig");
const diagnostics = @import("diagnostic.zig");
const std = @import("std");
const provider_route = @import("provider_route.zig");
const connection = @import("connection.zig");
const heap_unfilled = @import("heap_unfilled.zig");
const listing_slot = @import("listing_slot.zig");
const tool_result = @import("tool_result.zig");
const server_mcp = @import("server_mcp.zig");
const HostedActions = @import("server_hosted_actions.zig").HostedActions;
const server_mcp_relist = @import("server_mcp_relist.zig");
const server_mcp_settings = @import("server_mcp_settings.zig");
const tool_record = @import("tool_record.zig");
const action_attempt = @import("action_attempt.zig");
const bash = @import("bash.zig");
const bash_lanes = @import("bash_lanes.zig");
const change_ring = @import("change_ring.zig");
const codecs = @import("codecs.zig");
const execution = @import("execution.zig");
const credential_queue = @import("credential_queue.zig");
const failure_class = @import("failure_class.zig");
const result_fault = @import("result_fault.zig");
const DispatchCapacity = @import("execution.zig").DispatchCapacity;
const execution_turn = @import("execution_turn.zig");
const failed_responses = @import("failed_responses.zig");
const failure_report = @import("failure_report.zig");
const memory_budget = @import("memory_budget.zig");
const model_adapter = @import("model_adapter.zig");
const models_dev = @import("models_dev.zig");
const model_list = @import("model_list.zig");
const model_observation = @import("model_observation.zig");
const named_scratch = @import("named_scratch.zig");
const output_decode = @import("output_decode.zig");
const output_format = @import("output_format.zig");
const output_retention = @import("output_retention.zig");
const platform = @import("platform.zig");
const process = @import("os/process.zig");
const provider = @import("provider.zig");
const providers = @import("providers.zig");
const turn_states_module = @import("turn_states.zig");
const protocol = @import("protocol.zig");
const ScratchBudget = @import("ScratchBudget.zig");
const wire_request = @import("wire_request.zig");
const retry_policy = @import("retry_policy.zig");
const transport_policy = @import("transport_policy.zig");
const store_module = @import("store.zig");
const store_slice = @import("store_slice.zig");
const stderr = @import("stderr.zig");
const server_host = @import("server_host.zig");
const ModelLists = @import("ModelLists.zig");
const ConnectionUsage = @import("ConnectionUsage.zig");
const usage_fetch = @import("usage_fetch.zig");
const lifecycle_measurement = @import("lifecycle_measurement.zig");
const UsageAsks = @import("UsageAsks.zig");
const model_refusals = @import("model_refusals.zig");
const execution_owner = @import("execution_owner.zig");
const corpus_pace = @import("corpus_pace.zig");
const host_drain = @import("host_drain.zig");
const signal_stack = @import("signal_stack.zig");
const child_exit_wake = @import("child_exit_wake.zig");
const tools = @import("tools.zig");
const test_poll = @import("test_poll");
const bash_service = @import("testing/bash_service.zig");
const environment = @import("environment.zig");
const SessionEnvironments = @import("SessionEnvironments.zig");
const child_model_choice = @import("child_model_choice.zig");
const child_environment = @import("child_environment.zig");
const find_tools = @import("find_tools.zig");
const http = @import("http");
const read_transcript = @import("read_transcript.zig");
const search_sessions = @import("search_sessions_tool.zig");
const session_skills = @import("session_skills.zig");
const session_id = @import("session_id.zig");
const agents_md = @import("agents_md.zig");
const bash_paths = @import("bash_paths.zig");
const bash_group_scan = @import("bash_group_scan.zig");
const Fixture = if (@import("builtin").is_test) @import("server_host_testing.zig").Fixture else void;
const auth = @import("server_auth_worker.zig");
const AuthWorker = auth.AuthWorker;

const Run = struct {
    shared: Shared,
    settings: Settings,
    execution: *execution_owner.Execution,
    slots: Slots,
    lane_count: u8 = 1,
    homes: []const *LaneLink = &.{},
    auth_worker: ?*AuthWorker = null,
    sign_in_worker: ?*AuthWorker = null,
    scratch_budget: ?provider.ScratchBudget = null,
    credentials: provider.Credentials = undefined,
    turn_states: turn_states_module.PerConnection = .{},
    history_memos: model_adapter.HistoryMemos = .{},
    bash_ready: ?bash.ReadySet = null,
    bash_groups: ?*bash_group_scan.Scanner = null,
    bash_scan: Reserved(bash_paths.Places) = .empty,
    bash_pad: bash.LaunchPad = .unopened,

    fn storeFailure(self: *Run, phase: []const u8, err: anyerror) void {
        self.shared.lifecycle.storeFailure(self.shared.store, phase, err);
    }

    fn callUnsaved(self: *Run, session: *const change_ring.Id, phase: []const u8, err: anyerror) void {
        const cause = store_module.unsavedFailure(err);
        if (cause == error.SupersededByControl) return;
        if (cause == error.SessionDamaged) self.shared.store.leaveOut(session.*) catch |left| self.storeFailure(phase, left);
        self.storeFailure(phase, cause);
    }

    fn homeOf(self: *Run, session: *const change_ring.Id) *LaneLink {
        const lane = self.shared.store.bindTo(session);
        for (self.homes) |home| if (home.unit.lane == lane) return home;
        unreachable;
    }

    pub fn awaitingFailure(self: *Run, binding: execution.CustodyBinding) bool {
        return self.homes.len != 0 and self.homeOf(&binding.session()).unit.awaitingFailure(binding);
    }

    fn release(self: *Run, slot: *ExecutionSlot) void {
        self.slots.retire(slot, self);
    }

    fn dispatchCapacity(self: *const Run) DispatchCapacity {
        return self.slots.dispatchCapacity();
    }

    fn canPrepareBash(self: *Run, binding: store_module.ActionAttemptBinding) bool {
        return self.homes.len == 0 or self.shared.store.bindTo(&binding.session).canPrepareBash(binding);
    }

    fn mayPrepare(self: *const Run) bool {
        return if (self.homes.len != 0) self.shared.lifecycle.acceptsPreparation() else self.shared.lifecycle.launchAllowed();
    }

    const BashOffer = union(enum) {
        bash_not_single,
        bash_launch_closed,
        bash_fault,
        bash_no_credit,
        bash_preparation_busy,
        offer: DispatchCapacity,
    };

    fn settlementBashCapacity(self: *const Run, call_count: u64) BashOffer {
        if (call_count != 1) return .bash_not_single;
        if (!self.shared.lifecycle.launchAllowed()) return .bash_launch_closed;
        if (self.shared.probes.storeFaults(.attempt_admission).attempt_before_commit) return .bash_fault;
        const capacity = self.dispatchCapacity().workInput();
        if (!capacity.hasCredit()) return .bash_no_credit;
        return if (capacity.bash_open) .{ .offer = capacity } else .bash_preparation_busy;
    }
};

const Slots = @import("server_execution_slots.zig");
const AttemptOwner = Slots.AttemptOwner;
const ProviderSlot = Slots.ProviderSlot;
const ModelPreparingSlot = Slots.ModelPreparingSlot;
const ModelAuthenticatingSlot = Slots.ModelAuthenticatingSlot;
const ModelRefreshingSlot = Slots.ModelRefreshingSlot;
const PendingFailure = Slots.PendingFailure;
pub const ExecutionSlot = Slots.ExecutionSlot;
const Release = Slots.Release;

comptime {
    const per_call = @sizeOf(execution.CustodyRecord) + @sizeOf(Slots.Entry) + @sizeOf(model_adapter.HistoryMemos.Entry) + @sizeOf(turn_states_module.TurnStates.Entry);
    if (per_call > 2048) @compileError(std.fmt.comptimePrint("per-call tables use {d} bytes, over the 2048-byte budget", .{per_call}));
}

fn coverNextCall(run: *Run) bool {
    const wanted = run.slots.grow() catch return false;
    run.history_memos.grow(wanted) catch return false;
    run.turn_states.grow(wanted) catch return false;
    return true;
}

fn toolResults(run: *const Run) tool_result.Results {
    return .{ .allocator = run.shared.allocator, .io = run.shared.io, .retention = run.shared.retention };
}

pub const Shared = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    lease: *platform.StoreLease,
    store: *store_module.Store,
    lifecycle: *server_host.Lifecycle,
    probes: *server_host.Probes,
    retention: *output_retention.Queue,
    model_lists: *ModelLists,
    usage: *ConnectionUsage,
    usage_asks: *UsageAsks,
    environments: ?*SessionEnvironments,
    allowance_diagnostic: *server_host.AllowanceDiagnostic,
    github_environment: ?*const std.process.Environ.Map = null,
    open_lines: ?*const @import("line_intake.zig").OpenLines = null,
};

pub const CatalogUrl = union(enum) {
    default,
    off,
    url: []const u8,
};

pub const Settings = struct {
    mcp_management: ?*@import("mcp_management.zig").Manager = null,
    bash_path: []const u8 = server_host.default_bash_path,
    bash_timeout_ms: u64 = server_host.default_bash_timeout_ms,
    background_after_ms: u64 = @import("host_settings.zig").default_background_after_ms,
    catalog_url: CatalogUrl = .default,
    failed_response_store: ?std.Io.Dir = null,
    limits: Limits = .{},
    providers: *const providers.Providers = &providers.none,
    presets: []const tools.core_tools.Preset = &.{},
    bash_facts: environment.HostFacts = bash.default_facts,
    mcp_servers: server_mcp_settings.Connections = .{},
};

const pages = @import("os/pages.zig");
const Reserved = @import("os").reserved.Reserved;
const mapZeroed = pages.mapZeroed;
const unmapZeroed = pages.unmapZeroed;
const Limits = server_host.Limits;
const SettlementTrace = server_host.SettlementTrace;
const default_bash_path = server_host.default_bash_path;
const test_pause = @import("testing/pause.zig");
const sign_in = @import("testing/sign_in.zig");

fn reachAction(run: *Run, point: test_pause.Point, binding: store_module.ActionAttemptBinding) void {
    run.shared.probes.reach(point, .{
        .operation = binding.parent_operation_id,
        .action = binding.action_id,
        .attempt = @import("attempt.zig").action_attempt_ordinal,
    });
}

fn reachModel(run: *Run, point: test_pause.Point, binding: store_module.AttemptBinding) void {
    run.shared.probes.reach(point, .{ .operation = binding.operation_id, .attempt = binding.attempt_ordinal });
}

fn pauseHolds(run: *Run, point: test_pause.Point, context: test_pause.Context) bool {
    const owner = run.shared.probes.pause_owner orelse return false;
    const work = std.hash.Wyhash.hash(0, std.mem.asBytes(&[4]u64{ @backingInt(point), context.operation.?, context.action orelse 0, context.attempt.? }));
    const answer = owner.poll(work, point, context, .{
        .context = run.shared.lifecycle,
        .call = struct {
            fn wake(opaque_lifecycle: *anyopaque, _: u64) void {
                const lifecycle: *server_host.Lifecycle = @ptrCast(@alignCast(opaque_lifecycle));
                lifecycle.wakeDispatch();
            }
        }.wake,
    }) catch return false;
    return answer == .pending;
}

fn modelHeld(run: *Run, point: test_pause.Point, binding: store_module.AttemptBinding) bool {
    return pauseHolds(run, point, .{ .operation = binding.operation_id, .attempt = binding.attempt_ordinal });
}

fn actionHeld(run: *Run, point: test_pause.Point, binding: store_module.ActionAttemptBinding) bool {
    return pauseHolds(run, point, .{
        .operation = binding.parent_operation_id,
        .action = binding.action_id,
        .attempt = @import("attempt.zig").action_attempt_ordinal,
    });
}

fn gatedLaunch(run: *Run, slot: *ExecutionSlot, step: ParkedStep) ParkedStep {
    if (comptime test_pause.enabled) {
        const gate = &slot.provider.gate;
        if (step != .discard and gate.* != .handoff_passed and gate.* != .holding_result and gate.* != .result_passed) {
            if (modelHeld(run, .model_before_handoff, slot.provider.owner.binding)) {
                if (gate.* == .unpassed) gate.* = .holding_handoff;
                return .wait;
            }
        }
        if (step == .wait) return step;
        if (gate.* == .holding_leased_handoff or gate.* == .superseded_leased_handoff) run.auth_worker.?.finish();
        if (gate.* == .superseded_handoff or gate.* == .superseded_leased_handoff) {
            gate.* = .handoff_passed;
            run.shared.probes.traceOperation("canonical_handoff_superseded", slot.provider.owner.binding);
            return .discard;
        }
        gate.* = .handoff_passed;
    }
    return step;
}

fn supersedeHeldHandoff(slot: *ExecutionSlot) bool {
    if (comptime test_pause.enabled) {
        if (slot.* != .provider) return false;
        slot.provider.gate = switch (slot.provider.gate) {
            .holding_handoff => .superseded_handoff,
            .holding_leased_handoff => .superseded_leased_handoff,
            else => return false,
        };
        return true;
    }
    return false;
}

fn keepLease(slot: *ExecutionSlot) bool {
    if (comptime test_pause.enabled) {
        if (slot.* == .provider and slot.provider.gate == .holding_handoff) {
            slot.provider.gate = .holding_leased_handoff;
            return true;
        }
    }
    return false;
}

fn gatedBashLaunch(run: *Run, slot: *ExecutionSlot, step: ParkedStep) ParkedStep {
    if (comptime test_pause.enabled) {
        const preparing = &slot.bash_preparing;
        if (step != .discard and preparing.gate != .handoff_passed) {
            if (actionHeld(run, .action_before_handoff, preparing.attempt.binding)) {
                preparing.gate = .holding_handoff;
                return .wait;
            }
            preparing.gate = .handoff_passed;
        }
    }
    return step;
}

fn holdResult(run: *Run, workspace: *Workspace, slot: *ExecutionSlot, completion: provider.Completion) bool {
    const active = &slot.provider;
    const response = classifyArrival(run, workspace, active, completion);
    if (execution.transferDecision(completion.outcome, response, active.transfer.rateLimit()) != .interpret_output) return false;
    if (!modelHeld(run, .model_result_ready, active.owner.binding)) return false;
    active.gate = .holding_result;
    return true;
}

fn holdBashResult(run: *Run, active: anytype) bool {
    const held = actionHeld(run, .action_result_ready, active.attempt.binding);
    active.gate = if (held) .holding_result else .result_passed;
    return held;
}

fn commitHeld(run: *Run) bool {
    inline for (.{ .bash, .bash_quiet }) |shelf| {
        var walk = run.slots.each(shelf);
        while (walk.next()) |slot| {
            if (slot.bash.delivery == .closed and slot.bash.gate == .holding_result) return true;
        }
    }
    return false;
}

fn releaseHeldResults(run: *Run) bool {
    var moved = false;
    var walk = run.slots.each(.provider);
    while (walk.next()) |slot| {
        const active = &slot.provider;
        if (active.gate != .holding_result or modelHeld(run, .model_result_ready, active.owner.binding)) continue;
        active.gate = .result_passed;
        run.homeOf(&active.owner.binding.session).ready.append(&active.completed.node);
        moved = true;
    }
    return moved;
}

const ModelOutcome = enum { served, refused, unrelated, none };

fn modelOutcome(code: []const u8) ModelOutcome {
    return if (failure_class.of(code) == .model) .refused else .unrelated;
}

fn noteModelOutcome(usage: *ConnectionUsage, routed: ?provider.TurnStateKey, model: model_refusals.Model, outcome: ModelOutcome) void {
    const turn = routed orelse return;
    usage.noteModelOutcome(turn.provider, model.slice(), turn.epoch, switch (outcome) {
        .served => .served,
        .refused => .refused,
        .unrelated, .none => return,
    });
}

fn recordModelOutcome(shared: Shared, routed: ?provider.TurnStateKey, model: model_refusals.Model, outcome: ModelOutcome) void {
    noteModelOutcome(shared.usage, routed, model, outcome);
    if (outcome != .refused) return;
    const turn = routed orelse return;
    _ = shared.model_lists.request(.{ .live = turn.provider });
    shared.lifecycle.wakeDispatch();
}

test "MRF-11 a model outcome is recorded from the captured routed turn: a refusal at its epoch holds until the captured success clears it, and an unrouted attempt records nothing" {
    var usage: ConnectionUsage = .init(std.testing.io);
    const codex = provider_route.nameOf(.codex);
    var model: model_refusals.Model = .{};
    try model.set("gpt-6.1-sol");
    usage.begin(codex, 4);
    const routed: ?provider.TurnStateKey = .{ .provider = codex, .turn_id = 9, .epoch = 4 };
    noteModelOutcome(&usage, null, model, .served);
    try std.testing.expect(!usage.modelRefused(codex, "gpt-6.1-sol"));
    noteModelOutcome(&usage, null, model, .refused);
    try std.testing.expect(!usage.modelRefused(codex, "gpt-6.1-sol"));
    noteModelOutcome(&usage, routed, model, .refused);
    try std.testing.expect(usage.modelRefused(codex, "gpt-6.1-sol"));
    noteModelOutcome(&usage, routed, model, .served);
    try std.testing.expect(!usage.modelRefused(codex, "gpt-6.1-sol"));
}

test "MRF-12 a routed refusal requests a refresh even if the connection has changed owner" {
    const name = provider_route.nameOf(.codex);
    var served: providers.Providers = .{};
    try served.table.set(name, .{ .formats = .testingResponses("https://example.test/v1/responses"), .credential = .{ .key_file = .{ .key = "synthetic" } }, .list = .openai });
    var host: Fixture = .{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .lease = undefined,
        .store = undefined,
        .model_lists = .init(std.testing.io, std.testing.allocator, &served),
    };
    defer host.model_lists.deinit();
    var parts: TestParts = undefined;
    parts.attach(&host, undefined);
    const shared = testing_parts.sharedOf(&host);
    var model: model_refusals.Model = .{};
    try model.set("gpt-6.1-sol");
    const routed: provider.TurnStateKey = .{ .provider = name, .turn_id = 9, .epoch = 4 };
    host.usage.begin(name, 5);
    recordModelOutcome(shared, null, model, .refused);
    recordModelOutcome(shared, routed, model, modelOutcome("provider_quota"));
    try std.testing.expect(host.model_lists.startRefresh(name) == null);
    recordModelOutcome(shared, routed, model, modelOutcome(transport_policy.refusalCode(.model_unavailable)));
    try std.testing.expect(!host.usage.modelRefused(name, model.slice()));
    try std.testing.expect(host.model_lists.startRefresh(name) != null);
    try std.testing.expect(host.lifecycle.dispatchWakeIsSet());
}

test "MRF-14 an outcome that is no evidence, or a decoded non-refusal, leaves a remembered refusal; accepted output clears it" {
    var usage: ConnectionUsage = .init(std.testing.io);
    const codex = provider_route.nameOf(.codex);
    var model: model_refusals.Model = .{};
    try model.set("gpt-6.1-sol");
    usage.begin(codex, 4);
    const routed: ?provider.TurnStateKey = .{ .provider = codex, .turn_id = 9, .epoch = 4 };
    const no_evidence = [_]ModelOutcome{ .none, modelOutcome("malformed_provider_output"), modelOutcome("provider_quota") };
    for (no_evidence) |outcome| {
        usage.noteModelOutcome(codex, "gpt-6.1-sol", 4, .refused);
        noteModelOutcome(&usage, routed, model, outcome);
        try std.testing.expect(usage.modelRefused(codex, "gpt-6.1-sol"));
    }
    noteModelOutcome(&usage, routed, model, modelOutcome(transport_policy.refusalCode(.model_unavailable)));
    try std.testing.expect(usage.modelRefused(codex, "gpt-6.1-sol"));
    noteModelOutcome(&usage, routed, model, .served);
    try std.testing.expect(!usage.modelRefused(codex, "gpt-6.1-sol"));
}

test "child route refusal admission follows served outcomes and credential epochs" {
    const name = provider_route.nameOf(.codex);
    var model: model_refusals.Model = .{};
    try model.set("gpt-6.1-terra");
    const routed: ?provider.TurnStateKey = .{ .provider = name, .turn_id = 9, .epoch = 4 };
    const candidates: []const model_observation.Availability = &.{.{
        .connection = name,
        .source = .live,
        .refresh = .succeeded,
        .listed = true,
    }};
    const requests: []const child_model_choice.Request = &.{
        .{ .explicit = name },
        .{ .inherited_or_preset = name },
        .{ .lookup = .{ .saved = name, .candidates = candidates } },
        .{ .lookup = .{ .saved = null, .candidates = candidates } },
    };
    for (requests) |request| {
        var usage: ConnectionUsage = .init(std.testing.io);
        usage.begin(name, 4);
        try std.testing.expect(child_model_choice.transition(request, model.slice(), &usage) == .start);
        noteModelOutcome(&usage, routed, model, modelOutcome("provider_quota"));
        try std.testing.expect(child_model_choice.transition(request, model.slice(), &usage) == .start);
        noteModelOutcome(&usage, routed, model, .refused);
        try std.testing.expectEqual(child_model_choice.Failure.refused, child_model_choice.transition(request, model.slice(), &usage).fail.kind);
        noteModelOutcome(&usage, routed, model, .served);
        try std.testing.expect(child_model_choice.transition(request, model.slice(), &usage) == .start);
        noteModelOutcome(&usage, routed, model, .refused);
        usage.begin(name, 5);
        try std.testing.expect(child_model_choice.transition(request, model.slice(), &usage) == .start);
    }
}

fn transferFailureCode(rejection: providers.Credential.Rejection, failure: execution.TransferFailure, buffer: *[96]u8) []const u8 {
    if (execution.rejectsCredential(failure)) switch (rejection) {
        .key_rejected => return failure_class.api_key_rejected,
        .settle, .refresh_once => {},
    };
    return failure.codeText(buffer);
}

const BashLane = struct {
    preparation: bash.Preparation,
    input: store_module.ActionExecutionInput,
    prepared: bash.Prepared,
};

const MappedBashLane = struct {
    lane: BashLane,
    arguments_head: store_module.ArgumentsHead,
};

comptime {
    const page = std.heap.page_size_min;
    const launch = @sizeOf(store_module.ActionExecutionInput) + @sizeOf(bash.Prepared);
    const budget = std.mem.alignForward(usize, launch, page) + std.mem.alignForward(usize, @sizeOf(bash.Preparation), page);
    if (@sizeOf(MappedBashLane) > budget)
        @compileError("a Bash arguments head must fit in the slack of the launch and preparation pages");
}

const BashLaneMemory = struct {
    base: BashLane,
    base_head: ?*store_module.ArgumentsHead,
    mapped: [store_module.cohort_max - 1]?*MappedBashLane,

    fn at(memory: *BashLaneMemory, lane: u8) *BashLane {
        return if (lane == 0) &memory.base else &memory.mapped[lane - 1].?.lane;
    }

    fn indexOf(memory: *BashLaneMemory, input: *store_module.ActionExecutionInput) u8 {
        if (input == &memory.base.input) return 0;
        for (memory.mapped, 1..) |mapped, i| {
            const held = mapped orelse continue;
            if (input == &held.lane.input) return @intCast(i);
        }
        unreachable;
    }

    fn head(memory: *BashLaneMemory, lane: u8) ?*store_module.ArgumentsHead {
        return if (lane == 0) memory.base_head else &memory.mapped[lane - 1].?.arguments_head;
    }

    fn reserve(memory: *BashLaneMemory, lane: u8) bool {
        if (lane == 0) {
            if (memory.base_head == null) memory.base_head = if (pages.Mapped(store_module.ArgumentsHead).map()) |fresh| fresh.value else |_| null;
            return true;
        }
        if (memory.mapped[lane - 1] != null) return true;
        const fresh = pages.Mapped(MappedBashLane).map() catch return false;
        memory.mapped[lane - 1] = fresh.value;
        return true;
    }

    fn release(memory: *BashLaneMemory, lanes: []const u8) void {
        for (lanes) |lane| {
            if (lane == 0) {
                const held = memory.base_head orelse continue;
                (pages.Mapped(store_module.ArgumentsHead){ .value = held }).unmap();
                memory.base_head = null;
                continue;
            }
            const held = memory.mapped[lane - 1] orelse continue;
            (pages.Mapped(MappedBashLane){ .value = held }).unmap();
            memory.mapped[lane - 1] = null;
        }
    }

    fn releaseAll(memory: *BashLaneMemory) void {
        var every: [store_module.cohort_max]u8 = undefined;
        for (&every, 0..) |*lane, i| lane.* = @intCast(i);
        memory.release(&every);
    }
};

fn takeBashPreparing(slot: *const ExecutionSlot, workspace: *Workspace) bash.PreparedCleanup {
    const active = &slot.bash_preparing;
    return switch (active.stage) {
        .queued => .{},
        .preparing => workspace.bash_lanes.at(active.lane).preparation.cancel(),
        .parked => workspace.bash_lanes.at(active.lane).prepared.takeCleanup(),
    };
}

const BashLanes = bash_lanes.Lanes(store_module.cohort_max);

const BashLaneUses = struct {
    uses: [store_module.cohort_max]bash_lanes.Use = undefined,
    slots: [store_module.cohort_max]*ExecutionSlot = undefined,
    len: usize = 0,

    fn append(found: *BashLaneUses, use: bash_lanes.Use) void {
        found.uses[found.len] = use;
        found.len += 1;
    }

    fn of(run: *Run) BashLaneUses {
        var found: BashLaneUses = .{};
        var walk = run.slots.each(.bash_preparing);
        while (walk.next()) |slot| {
            found.slots[found.len] = slot;
            found.append(.{ .lane = slot.bash_preparing.lane, .stage = slot.bash_preparing.stage });
        }
        return found;
    }
};

fn freeBashLanes(run: *Run, memory: *BashLaneMemory, into: *[store_module.cohort_max]u8) []u8 {
    var found = BashLaneUses.of(run);
    for (run.homes) |home| {
        if (!home.unit.idle()) for (home.unit.retained.unresolved()) |*member| {
            if (member.* != .model) continue;
            const offer = member.model.input.bash orelse continue;
            found.append(.{ .lane = memory.indexOf(offer.out), .stage = .parked });
        };
        const buffer = (home.bash orelse continue).buffer;
        found.append(.{ .lane = buffer, .stage = .parked });
    }
    return BashLanes.free(found.uses[0..found.len], into);
}

fn reservedBashLanes(run: *Run, workspace: *Workspace, wanted: usize, into: *[store_module.cohort_max]u8) []u8 {
    return reserveLanes(&workspace.bash_lanes, freeBashLanes(run, &workspace.bash_lanes, into), wanted);
}

fn reserveLanes(memory: anytype, free: []u8, wanted: usize) []u8 {
    var usable: usize = 0;
    for (free) |lane| {
        if (usable == wanted) break;
        if (!memory.reserve(lane)) continue;
        free[usable] = lane;
        usable += 1;
    }
    return free[0..usable];
}

const bash_labels: action_attempt.Labels = .{
    .admission = "Bash Attempt admission",
    .custody = "Bash custody attachment",
    .stop = "Bash stop reconciliation",
    .result = "Bash result settlement",
    .failure = "Bash failure settlement",
};

const TestParts = if (@import("builtin").is_test) @import("server_host_testing.zig").TestParts else void;

pub const testing_parts = if (@import("builtin").is_test) struct {
    pub fn sharedOf(host: *Fixture) Shared {
        return .{
            .io = host.io,
            .allocator = host.allocator,
            .lease = host.lease,
            .store = host.store,
            .lifecycle = host.lifecycle,
            .probes = host.probes,
            .retention = host.retention,
            .model_lists = &host.model_lists,
            .usage = &host.usage,
            .usage_asks = &host.usage_asks,
            .environments = host.environments,
            .allowance_diagnostic = &host.allowance_diagnostic,
        };
    }

    pub fn settingsOf(host: *const Fixture) Settings {
        return .{
            .limits = host.limits,
            .providers = host.providers,
            .presets = host.presets,
            .bash_facts = host.bash_facts,
            .mcp_servers = host.mcp_servers,
        };
    }
} else struct {};

fn testAttempt(shared: Shared, custody: *execution.CustodyPool, token: execution.CustodyToken, binding: store_module.ActionAttemptBinding) action_attempt.Attempt {
    return .{
        .parts = .{ .store = shared.store, .lifecycle = shared.lifecycle, .probes = shared.probes, .custody = custody, .background_after_ms = 30_000 },
        .token = token,
        .labels = bash_labels,
        .binding = binding,
        .background_after_ms = 30_000,
    };
}

fn testBashAttempt(shared: Shared, custody: *execution.CustodyPool, token: execution.CustodyToken, permit: anytype) !action_attempt.Attempt {
    return testAttempt(shared, custody, token, try custody.attach(token, permit));
}

var test_places: bash_paths.Places = undefined;

fn expectPendingReport(expected: []const u8, report: *const failure_report.Report) !void {
    comptime std.debug.assert(@import("builtin").is_test);
    var out: [protocol.max_report_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(expected, report.joined(&out));
}

const Settling = struct {
    answered: AnsweredAttempt,
    http_status: u16,
    response: provider.SealedResponse,

    fn rejected(self: *const Settling) failed_responses.Source {
        return .{ .file = self.response.file, .length = self.response.length, .transfer = .complete };
    }
};

const LaneFiles = struct {
    metadata: ?std.Io.File = null,
    event_data: ?std.Io.File = null,

    fn close(self: LaneFiles, io: std.Io) void {
        if (self.metadata) |file| file.close(io);
        if (self.event_data) |file| file.close(io);
    }
};

const LaneScratch = struct {
    model_preparation: model_adapter.Preparation,
    settlement: store_module.ValidatedOutput,
    metadata: output_format.OutputMetadataWriter,
    event_data: output_decode.EventData,
    settling: ?Settling,
    files: *LaneFiles,

    fn idle(self: *LaneScratch) void {
        self.settling = null;
    }

    fn startMetadata(self: *LaneScratch, io: std.Io, scratch_path: []const u8, name: []const u8, budget: ScratchBudget, faults: output_format.OutputMetadataWriter.Faults, retained: *?named_scratch.Owner) !void {
        const file = self.files.metadata orelse try output_format.OutputMetadataWriter.open(io, scratch_path, name, faults.unlink, retained);
        self.files.metadata = file;
        self.metadata = .{ .io = io, .file = file, .budget = budget, .fail_writes = faults.writes };
    }

    fn startEventData(self: *LaneScratch, io: std.Io, scratch_path: []const u8, name: []const u8, budget: ScratchBudget, retained: *?named_scratch.Owner) !void {
        const file = self.files.event_data orelse try output_decode.EventData.open(io, scratch_path, name, false, retained);
        self.files.event_data = file;
        self.event_data = .{ .io = io, .file = file, .budget = budget };
    }

    fn endMetadata(self: *LaneScratch) void {
        endReply(&self.metadata, &self.files.metadata);
    }

    fn endEventData(self: *LaneScratch) void {
        endReply(&self.event_data, &self.files.event_data);
    }

    fn settlingArmed(self: *const LaneScratch) bool {
        return self.settling != null;
    }

    fn arm(self: *LaneScratch, settling: Settling) void {
        self.settling = settling;
    }

    fn closeSettling(self: *LaneScratch) void {
        self.endEventData();
        self.endMetadata();
        self.settling.?.response.deinit();
        self.settling = null;
    }
};

fn endReply(writer: anytype, kept: *?std.Io.File) void {
    const io = writer.io;
    writer.empty() catch {
        kept.*.?.close(io);
        kept.* = null;
    };
}

const ExtraLanes = struct {
    maps: [store_module.max_lanes - 1]?pages.Mapped(LaneScratch) = @splat(null),

    fn get(self: *ExtraLanes, lane: u8, map_fails: bool) ?*LaneScratch {
        std.debug.assert(lane != 0);
        const entry = &self.maps[lane - 1];
        if (entry.*) |existing| return existing.value;
        if (map_fails) return null;
        entry.* = pages.Mapped(LaneScratch).map() catch return null;
        entry.*.?.value.idle();
        return entry.*.?.value;
    }

    fn settlingArmed(self: *const ExtraLanes, lane: u8) bool {
        std.debug.assert(lane != 0);
        const entry = self.maps[lane - 1] orelse return false;
        return entry.value.settlingArmed();
    }

    fn mapped(self: *const ExtraLanes, lane: u8) bool {
        std.debug.assert(lane != 0);
        return self.maps[lane - 1] != null;
    }

    fn release(self: *ExtraLanes, lane: u8) void {
        std.debug.assert(lane != 0);
        dropMapping(&self.maps[lane - 1]);
    }

    fn unmapAll(self: *ExtraLanes) void {
        for (&self.maps) |*entry| dropMapping(entry);
    }
};

fn dropMapping(entry: *?pages.Mapped(LaneScratch)) void {
    if (entry.*) |mapped| mapped.unmap();
    entry.* = null;
}

fn laneScratch(workspace: *Workspace, lane: u8, map_fails: bool) ?*LaneScratch {
    const scratch = if (lane == 0) &workspace.lane0 else workspace.extra.get(lane, map_fails) orelse return null;
    scratch.files = &workspace.lane_files[lane];
    return scratch;
}

const Workspace = struct {
    lane0: LaneScratch,
    bash_window: [bash.copy_window_bytes]u8,
    auth_worker: AuthWorker,
    bash_lanes: BashLaneMemory,
    interpret: output_decode.Interpret,
    interpretation: output_decode.Interpretation,
    provider_failure: output_decode.ProviderFailure,
    decode: output_decode.Decode,
    listings: listing_slot.ListingArray(ListingWork),
    extra: ExtraLanes,
    lane_files: [store_module.max_lanes]LaneFiles,

    fn closeLanes(self: *Workspace, io: std.Io) void {
        for (self.lane_files) |files| files.close(io);
        self.extra.unmapAll();
    }
};

const OriginalBashOutcome = struct {
    code: store_module.ActionResolutionCode,
    content: [bash.excerpt_bytes + 4096]u8,
    content_len: usize,
    tail: [bash.excerpt_bytes + 14]u8,
};

fn WorkspaceBefore() type {
    const fields = std.meta.fieldNames(Workspace);
    const lane_fields = std.meta.fieldNames(LaneScratch);
    var names: [fields.len + lane_fields.len + 1][:0]const u8 = undefined;
    var types: [names.len]type = undefined;
    var next: usize = 0;
    for (fields) |name| {
        if (std.mem.eql(u8, name, "extra")) continue;
        if (std.mem.eql(u8, name, "lane0")) {
            for (lane_fields) |lane_name| {
                names[next] = lane_name;
                types[next] = @FieldType(LaneScratch, lane_name);
                next += 1;
            }
            continue;
        }
        names[next] = name;
        types[next] = @FieldType(Workspace, name);
        next += 1;
    }
    names[next] = "original_bash_outcome";
    types[next] = OriginalBashOutcome;
    next += 1;
    return @Struct(.auto, null, names[0..next], types[0..next], &@splat(.{}));
}

comptime {
    if (@sizeOf(Workspace) >= @sizeOf(WorkspaceBefore()))
        @compileError("Bash result migration must reduce workspace allocation");
}

const ListingWork = struct {
    fetch: provider.ListingFetch,
    credential: ?*provider.SharedCredential,
    response: ?[]u8,
    url: ?[]const u8 = null,
    generation: ?u64 = null,
    usage_epoch: u64 = 0,
    usage_account: provider.AccountEmail = .{},
    auth: credential_queue.Auth = .none,
};

pub fn executionMain(shared: Shared, settings: Settings, execution_state: *execution_owner.Execution) void {
    defer shared.lifecycle.finishHomeStartup();
    const parts = execution_state.attempts(shared.store, shared.probes, settings.background_after_ms);
    var run: Run = .{ .shared = shared, .settings = settings, .execution = execution_state, .slots = .{ .pool = parts.custody }, .lane_count = @intCast(shared.store.lanes().len) };
    run.bash_pad = .init();
    defer run.bash_pad.deinit();
    const mapped_workspace = pages.Mapped(Workspace).map() catch |err| {
        run.shared.lifecycle.fenceDispatch("execution workspace allocation", err);
        return;
    };
    defer mapped_workspace.unmap();
    const workspace = mapped_workspace.value;
    workspace.lane_files = @splat(.{});
    defer workspace.closeLanes(run.shared.io);
    defer workspace.bash_lanes.releaseAll();
    withAuthWorkers(&run, workspace);
}

fn withAuthWorkers(run: *Run, workspace: *Workspace) void {
    const mcp_sign_ins = run.settings.mcp_servers.sign_ins != null;
    const provider_sign_ins = run.settings.providers.anySignIn();
    const auth_worker = &workspace.auth_worker;
    const auth_thread: ?std.Thread = if (provider_sign_ins or mcp_sign_ins) start: {
        auth_worker.* = .{ .io = run.shared.io, .wake = run.shared.lifecycle.dispatchSender() };
        break :start signal_stack.spawn(.{}, AuthWorker.run, .{auth_worker}) catch |err| {
            run.shared.lifecycle.fenceDispatch("authentication worker initialization", err);
            return;
        };
    } else null;
    run.auth_worker = if (provider_sign_ins) auth_worker else null;
    run.sign_in_worker = if (mcp_sign_ins) auth_worker else null;
    defer if (auth_thread) |thread| {
        run.auth_worker = null;
        run.sign_in_worker = null;
        auth_worker.stop(thread);
    };
    withCallRegions(run, workspace);
}

fn reserveCallTables(run: *Run) !void {
    errdefer releaseCallTables(run);
    const calls = try run.slots.reserve();
    run.bash_scan = try .reserve(1);
    try run.bash_scan.grow(1);
    run.history_memos = try .reserve(calls, run.shared.lease.paths.scratch.slice());
}

fn releaseCallTables(run: *Run) void {
    run.history_memos.deinit(run.shared.io);
    run.bash_scan.release();
    run.slots.deinit();
}

fn withCallRegions(run: *Run, workspace: *Workspace) void {
    const served_names = run.settings.providers.table.names[0..run.settings.providers.table.len];
    reserveCallTables(run) catch |err| {
        run.shared.lifecycle.fenceDispatch("execution workspace allocation", err);
        return;
    };
    defer releaseCallTables(run);
    run.bash_ready = bash.ReadySet.open() catch null;
    defer if (run.bash_ready) |set| {
        set.close();
        run.bash_ready = null;
    };
    run.turn_states.init(served_names, run.shared.usage, run.slots.capacity()) catch |err| {
        run.shared.lifecycle.fenceDispatch("execution workspace allocation", err);
        return;
    };
    defer run.turn_states.deinit();
    const budget = run.shared.retention.sharedBudget().narrowed(
        if (run.shared.probes.fails(.request_scratch_acquire)) 0 else run.settings.limits.request_scratch_limit_bytes,
    );
    var listing_urls: listing_slot.ListingArray(?[]const u8) = .initFill(null);
    defer for (listing_urls.values, listing_slot.ListingSlot.all) |url, kind| {
        if (kind != .catalog) if (url) |owned| run.shared.allocator.free(owned);
    };
    {
        resolveListingUrls(run, &listing_urls);
        listing_urls.set(.catalog, switch (run.settings.catalog_url) {
            .default => "https://models.dev/api.json",
            .off => null,
            .url => |url| url,
        });
        for (listing_urls.values, &workspace.listings.values) |url, *work| work.url = url;
    }
    withReactor(run, workspace, budget, listing_urls);
}

fn resolveListingUrls(run: *Run, urls: *listing_slot.ListingArray(?[]const u8)) void {
    for (listing_slot.ListingSlot.all) |kind| {
        if (usageRead(run.settings.providers, kind)) |found| {
            var url_buffer: [providers.Connected.max_url_bytes]u8 = undefined;
            const url = usage_fetch.url(&url_buffer, found.served.formats.url(.responses).?).?;
            urls.set(kind, run.shared.allocator.dupe(u8, url) catch continue);
            continue;
        }
        const found = run.settings.providers.listed(kind) orelse continue;
        const served = found.served;
        const name = found.name;
        urls.set(kind, served.modelDiscovery().?.url(run.shared.allocator) catch |err| {
            _ = run.shared.model_lists.request(.{ .live = name });
            if (run.shared.model_lists.startRefresh(name)) |generation| listingFailed(run, kind, generation, err);
            continue;
        });
    }
}

fn withReactor(run: *Run, workspace: *Workspace, budget: ScratchBudget, listing_urls: listing_slot.ListingArray(?[]const u8)) void {
    const reactor_mapping = pages.Mapped(provider.Reactor).map() catch |err| {
        run.shared.lifecycle.fenceDispatch("transport reactor allocation", err);
        return;
    };
    defer reactor_mapping.unmap();
    const reactor_storage = reactor_mapping.value;
    run.credentials = .{ .allocator = run.shared.allocator, .io = run.shared.io };
    defer run.credentials.deinit();
    const reactor = initReactor(run, reactor_storage, budget, listing_urls) catch return;
    defer if (reactor) |active| active.deinit();
    _ = run.shared.model_lists.request(.startup);
    defer if (reactor) |active| {
        for (listing_slot.ListingSlot.all) |kind| {
            const work = workspace.listings.getPtr(kind);
            if (work.generation != null or work.response != null) listingFailed(run, kind, work.generation, error.ListingCancelled);
            endListing(run, active, kind, work);
        }
    };
    var registration: store_module.Store.DispatchRegistration = undefined;
    run.shared.store.attachDispatch(&registration, run.shared.store.lanes(), run.shared.lifecycle.dispatchSender());
    defer run.shared.store.detachDispatch(&registration);
    var child_wake: child_exit_wake.Wake = .{ .dispatch = run.shared.lifecycle.dispatchSender() };
    child_exit_wake.attach(&child_wake);
    defer child_exit_wake.detach(&child_wake);
    if (!run.shared.lifecycle.executionEnding()) withTransport(run, workspace, reactor, budget, &child_wake);
}

fn initReactor(run: *Run, reactor_storage: *provider.Reactor, budget: ScratchBudget, listing_urls: listing_slot.ListingArray(?[]const u8)) error{Fenced}!?*provider.Reactor {
    const served_names = run.settings.providers.table.names[0..run.settings.providers.table.len];
    const call_capacity = run.slots.capacity();
    return reactor: {
        const any_listing = for (listing_urls.values) |url| {
            if (url != null) break true;
        } else false;
        if (call_capacity == 0 and !any_listing) break :reactor null;
        var endpoints: provider.Endpoints = .{};
        for (served_names, run.settings.providers.table.values[0..run.settings.providers.table.len]) |name, served| {
            endpoints.set(name, served.formats) catch unreachable;
        }
        reactor_storage.init(run.shared.allocator, run.shared.io, .{
            .endpoints = endpoints,
            .ca_file = run.settings.providers.ca_file,
            .capacity = call_capacity,
            .inactivity_seconds = @intCast(run.settings.limits.provider_inactivity_seconds),
            .observation = .{ .turn_state = run.turn_states.sink() },
            .scratch_path = run.shared.lease.paths.scratch.slice(),
            .budget = budget,
            .credentials = &run.credentials,
            .listing_urls = listing_urls,
            .wake = run.shared.lifecycle.dispatchSender(),
        }) catch |err| {
            if (!run.settings.providers.any()) {
                catalogUnavailable(err);
                break :reactor null;
            }
            run.shared.lifecycle.fenceDispatch("transport reactor initialization", err);
            return error.Fenced;
        };
        if (reactor_storage.catalog_endpoint_error) |err| catalogUnavailable(err);
        break :reactor reactor_storage;
    };
}

fn withTransport(run: *Run, workspace: *Workspace, reactor: ?*provider.Reactor, budget: ScratchBudget, child_wake: *const child_exit_wake.Wake) void {
    const transport: ?std.Thread = if (reactor) |active|
        signal_stack.spawn(.{}, provider.Reactor.serve, .{active}) catch |err| {
            run.shared.lifecycle.fenceDispatch("transport thread start", err);
            return;
        }
    else
        null;
    defer if (transport) |thread| {
        reactor.?.stop();
        thread.join();
    };
    if (reactor != null) run.scratch_budget = budget;
    defer run.scratch_budget = null;
    const group_scan = startBashGroupScan(run, child_wake.dispatch);
    defer if (group_scan) |thread| {
        run.bash_groups.?.stop(thread);
        run.shared.allocator.destroy(run.bash_groups.?);
        run.bash_groups = null;
    };
    var hosted: HostedActions = .init(run.shared.github_environment, run.shared.probes.githubFixtureOrigin());
    const attempts: action_attempt.Parts = run.execution.attempts(run.shared.store, run.shared.probes, run.settings.background_after_ms);
    defer shutdownExecution(run, workspace);
    defer hosted.shutdown(toolResults(run));

    var measurement: lifecycle_measurement.Measurement = .{};
    defer traceStop(run, &measurement);
    var native = NativeTurn.init(run, workspace, reactor, &measurement, &hosted, attempts);
    serveHomes(&native, run.shared.store.lanes(), null) catch |err| run.shared.lifecycle.fenceDispatch("execution lanes", err);
}

const independent = @import("execution_lanes.zig");

test {
    _ = independent;
}

const SettlementLoan = union(enum) {
    stopping: *ExecutionSlot,
    model: ?SettleEntry,
    action: struct { slot: usize, result: *tool_result.Result, instructions: agents_md.Unshown },

    fn finish(loan: *SettlementLoan, native: *NativeTurn, delivery: store_module.LaneUnit.Group.Delivery, draining: bool) !void {
        const run = native.run;
        switch (delivery.answer) {
            .model => |*model| {
                const entry = &loan.model.?;
                const binding = model.binding;
                std.debug.assert(std.meta.eql(binding, run.slots.at(entry.slot).provider.owner.binding));
                const outcome = model.result;
                if (draining or delivery.rejected) entry.withdrawBash(&run.slots);
                if (delivery.rejected) {
                    entry.close();
                    run.release(run.slots.at(entry.slot));
                    return if (outcome) |_| error.StoreFenced else |err| err;
                }
                finishSettled(run, native.workspace, entry, outcome);
                _ = outcome catch |err| if (execution.SettlementFailure.of(err) == .fence and run.homeOf(&binding.session).unit.failures.first == null) return err;
            },
            .action => |*a| {
                if (loan.* == .stopping) {
                    _ = try a.result;
                    const slot = loan.stopping;
                    if (!run.slots.claimTerminalDelivery(slot.bash_preparing.attempt.token)) return error.DuplicateTerminalDelivery;
                    _ = releaseSlot(run, native.workspace, slot, .superseded);
                    return;
                }
                const slot = run.slots.at(loan.action.slot);
                std.debug.assert(std.meta.eql(a.binding, slot.bash.attempt.binding));
                defer loan.action.instructions.deinit();
                defer loan.action.result.destroy();
                const settled = a.result;
                loan.action.result.settleRetention(if (settled) |resolved| resolved.kept else |_| false);
                run.shared.probes.traceAction("bash_result_returned", a.binding);
                closeBashDelivery(run, slot);
                _ = try settled;
                if (comptime test_pause.enabled) {
                    if (actionHeld(run, .action_result_committed, a.binding)) slot.bash.gate = .holding_result;
                }
            },
            else => unreachable,
        }
    }
};

const LaneLink = struct {
    mcp: server_mcp.Home = .{},
    local: @import("server_hosted_actions.zig").Local = .{},
    unit: store_module.LaneUnit,
    ready: std.DoublyLinkedList = .{},
    bash: ?struct { token: execution.CustodyToken, buffer: u8 } = null,

    fn revoke(link: *LaneLink, parts: action_attempt.Parts, results: tool_result.Results, binding: execution.CustodyBinding, stopped: bool) !action_attempt.Revoked {
        if (binding != .action) return .absent;
        const local = try link.local.revoke(parts, results, binding.action, stopped);
        return if (local != .absent) local else link.mcp.revoke(&link.unit, parts, results, binding.action, stopped);
    }
};

fn canGroup(occupied: usize, free: usize, used: u64, limit: u64) bool {
    return occupied > 1 and free != 0 and used < limit;
}

const ActionTimers = struct {
    waits: u64 = 0,
    closes: u64 = 0,
    due: ?store_module.LaneUnit.AppDeadline = null,

    fn finish(self: *ActionTimers, completed: *const store_module.LaneUnit.Result) !void {
        switch (completed.*) {
            .app_wait => |result| self.due = try result,
            .expire => |result| {
                _ = try result;
                self.waits = 0;
                self.due = null;
            },
            .cut_off => |result| if (try result) {
                self.closes = 0;
            },
            else => unreachable,
        }
    }

    fn expire(self: *ActionTimers, unit: *store_module.LaneUnit, native: *NativeTurn) !bool {
        const waits = native.run.shared.store.appCallWaits();
        if (self.waits != waits) {
            self.waits = waits;
            return unit.submit(.app_wait);
        }
        const due = self.due orelse return false;
        const now_ms = native.unixMilliseconds() orelse return false;
        if (now_ms < due.wait_until) return false;
        return unit.submit(.{ .expire = .{ .action_id = due.action_id, .now_ms = now_ms, .faults = native.run.shared.probes.storeFaults(.action_result) } });
    }

    fn cutOff(self: *ActionTimers, unit: *store_module.LaneUnit, native: *NativeTurn) !bool {
        const lines = native.run.shared.open_lines orelse return false;
        const closes = lines.closeCount();
        if (self.closes == closes) return false;
        self.closes = closes;
        return unit.submit(.{ .cut_off = lines.openLine() });
    }
};

const stop_tool = @import("stop_action_tool.zig");
const action_page = @import("action_read.zig");
const Parked = @import("ready_set.zig").Parked;
const AgentSend = struct {
    parsed: store_module.Store.AgentMessage,
    lookup: store_module.LaneRead = undefined,
    send: ?store_module.MailHop = null,
};
const AgentSpawn = struct {
    args: tools.core_tools.StartAgent = undefined,
    choice: store_module.LaneRead = undefined,
    candidates: [connection.max_served]model_observation.Availability = undefined,
    route: ?store_module.Store.ModelConnectionChoice = null,
    inheritance: ?child_environment.Inheritance = null,
    prepared: session_skills.PreparedMessage = .{},
    birth: ?store_module.Birth = null,
    key: [128]u8 = undefined,
    result: [tool_record.HostToolSet.max_refusal_message_bytes]u8 = undefined,

    fn savedProvider(spawn: *const AgentSpawn) ?connection.Name {
        return if (spawn.choice.query.choice.answer) |found| found.provider else null;
    }
};

const CoreCall = struct {
    parked: Parked = undefined,
    target: *action_page.Request = undefined,
    result: *action_page.Read = undefined,
    memory: std.heap.ArenaAllocator,
    input: store_module.CoreActionInput,
    bytes: []u8 = &.{},
    reader: ?store_module.ContentReader = null,
    skill: protocol.SkillRequest = .{},
    snapshot: ModelLists.Snapshot = undefined,
    transcript: ?*read_transcript.Reading = null,
    remote: ?*store_module.LaneUnit.TranscriptLoan = null,
    message: ?*AgentSend = null,
    spawn: ?*AgentSpawn = null,
    parked_on: ?*const store_module.LaneLoan = null,

    fn deinit(call: *CoreCall) void {
        if (call.reader) |*reader| reader.close();
        const allocator = call.memory.child_allocator;
        if (call.spawn) |spawn| if (spawn.inheritance) |*inheritance| inheritance.deinit(allocator);
        call.memory.deinit();
        allocator.destroy(call);
    }

    fn argumentLength(call: *const CoreCall) !?usize {
        const len = call.input.arguments.reference.length;
        const max: usize = switch (call.input.tool) {
            .curr_time => 256,
            .stop_action => tools.core_tools.stop_action_max_argument_bytes,
            .search_sessions => search_sessions.max_argument_bytes,
            .read_transcript => tools.core_tools.read_transcript_max_argument_bytes,
            .list_models => 4096,
            .skill => tools.core_tools.skill_max_argument_bytes,
            .find_tools => tools.core_tools.find_tools_max_argument_bytes,
            .list_mcp_servers, .configure_mcp_server => @import("host_settings.zig").max_document_bytes,
            .start_agent => tools.core_tools.start_agent_max_argument_bytes,
            .message_agent => return std.math.cast(usize, len) orelse error.CorruptStore,
        };
        return if (len <= max) @intCast(len) else null;
    }

    fn selected(result: anyerror!?store_module.CoreWork, draining: bool) !?store_module.CoreWork {
        const work = try result;
        return if (draining) null else work;
    }

    fn settled(result: anyerror!void) !void {
        result catch |err| if (err != error.StaleActionAttemptBinding) return err;
    }

    fn read(call: *CoreCall, native: *NativeTurn, home: *Home) !void {
        if (try call.argumentLength()) |len| call.bytes = try call.memory.allocator().alloc(u8, len);
        return call.advanceArguments(native, home, 0, {});
    }

    fn advanceArguments(call: *CoreCall, native: *NativeTurn, home: *Home, offset: usize, received: anyerror!void) !void {
        const unit = &home.link.unit;
        if (!try unit.readable(call.input.binding.session, "core call arguments", received)) return home.clearCore();
        if (offset == call.bytes.len) return home.executeCore(native);
        if (offset == 0) {
            call.reader = @as(store_module.ContentReader, undefined);
            call.reader.?.openReply(native.run.shared.store.locate(unit.lane, call.input.arguments), false);
        }
        try call.window(unit, offset);
    }

    fn window(call: *CoreCall, unit: *store_module.LaneUnit, start: usize) !void {
        const end = @min(call.bytes.len, start + store_module.ContentReader.content_window_bytes);
        _ = try unit.submit(.{ .arguments = .{ .reader = &call.reader.?, .start = start, .into = call.bytes[start..end] } });
    }

    fn execute(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit) !void {
        const arena = call.memory.allocator();
        const bytes = call.bytes;
        const too_long = call.input.arguments.reference.length > bytes.len;
        const binding = call.input.binding;
        switch (call.input.tool) {
            .stop_action => {
                const parsed: stop_tool.Parsed = if (too_long) .{ .rejected = "arguments exceed 4096 bytes" } else try stop_tool.parse(arena, bytes);
                if (parsed == .rejected) return call.resolve(run, unit, false, try stop_tool.refusal(arena, parsed.rejected));
                call.target = try arena.create(action_page.Request);
                call.target.* = .{ .session = call.input.session, .action_id = parsed.action };
                _ = try unit.submit(.{ .stop = .{ .binding = binding, .target = parsed.action, .faults = run.shared.probes.storeFaults(.action_result) } });
            },
            .search_sessions => switch (try search_sessions.parse(arena, if (too_long) null else bytes)) {
                .rejected => |message| return call.resolve(run, unit, false, message),
                .request => |request| {
                    const page = try arena.create(@import("session_search.zig").Page);
                    const found = try search_sessions.answer(arena, page, unit.searchCorpus(&request, page));
                    return call.resolve(run, unit, found.succeeded, found.text);
                },
            },
            .read_transcript => {
                const outline = try arena.create(read_transcript.Reading);
                outline.* = .{};
                call.transcript = outline;
                const check: tools.core_tools.ReadTranscriptCheck = if (too_long) .{ .rejected = "the arguments take more than 4096 bytes" } else try tools.core_tools.checkReadTranscript(arena, bytes, &outline.arguments);
                if (check == .rejected) return call.resolve(run, unit, false, try read_transcript.refusal(arena, check.rejected));
                const question = try outline.start(arena, call.input.session.slice());
                try call.submitTranscript(run, unit, .{ .transcript = question });
            },
            .curr_time => {
                if (!try CurrentTime.valid(arena, bytes)) return call.resolve(run, unit, false, CurrentTime.refusal);
                const buf = try arena.create([64]u8);
                try call.resolve(run, unit, true, @import("codecs/responses_clock.zig").answer(std.Io.Clock.real.now(run.shared.io).toSeconds(), buf));
            },
            .list_models => {
                const request = try ListModels.parse(arena, bytes) orelse return call.resolve(run, unit, false, ListModels.refusal);
                call.snapshot = try ListModels.snapshotFor(run, arena, &call.input, request);
                _ = try unit.submit(.{ .catalog = .{ .arena = arena, .need = try call.snapshot.selection(arena) } });
            },
            .skill => {
                const check: tools.core_tools.StartAgentCheck = if (too_long) .{ .rejected = "the arguments take more than 4096 bytes" } else try tools.core_tools.checkSkill(arena, bytes, &call.skill);
                if (check == .rejected) return call.settleSkill(run, unit, .{ .failed = .{ .code = .skills_unavailable, .bytes = check.rejected } });
                _ = try unit.submit(.{ .skill_context = .{ .arena = arena, .session = call.input.session.slice(), .reload = call.skill.operation == .reload } });
            },
            .find_tools => {
                const query = try arena.create(find_tools.Call);
                query.* = if (too_long) .{ .refusal = tools.core_tools.find_tools_too_long } else try find_tools.parse(arena, bytes);
                if (query.reloads()) query.words.report = try findToolsReload(run, arena);
                _ = try unit.submit(.{ .core_write = .{ .faults = run.shared.probes.storeFaults(.action_result), .input = .{ .find_tools = .{ .binding = binding, .arena = arena, .words = &query.words, .refusal = query.refusal } } } });
            },
            .message_agent => {
                const message = try arena.create(AgentSend);
                message.* = .{ .parsed = try .parse(arena, bytes) };
                call.message = message;
                const target = message.parsed.id.slice();
                if (!session_id.valid(target)) return call.postMessage(run, null);
                message.lookup = .{ .query = .{ .birth = .{ .target = target } } };
                try call.lend(run, run.shared.store.bindToRef(target), &message.lookup.loan, target);
            },
            .start_agent => {
                const spawn = try arena.create(AgentSpawn);
                spawn.* = .{};
                call.spawn = spawn;
                const check: tools.core_tools.StartAgentCheck = if (too_long)
                    .{ .rejected = std.fmt.comptimePrint("the arguments take more than {d} bytes", .{tools.core_tools.start_agent_max_argument_bytes}) }
                else
                    try tools.core_tools.checkStartAgentWithPresets(arena, bytes, run.settings.presets, &spawn.args);
                if (check == .rejected) return call.refuseStart(run, unit, check.rejected);
                const args = &spawn.args;
                try args.inheritCallingRoute(call.input.calling_model.slice(), call.input.calling_connection);
                const configured = args.namedProvider();
                if (!args.explicit_model) return call.chooseModel(run, unit, .{ .inherited_or_preset = configured orelse call.input.calling_connection });
                if (configured) |name| return call.chooseModel(run, unit, .{ .explicit = name });
                spawn.choice = .{ .query = .{ .choice = .{ .session = call.input.session.slice(), .model = args.requestedModel() } } };
                try call.lend(run, unit.lane, &spawn.choice.loan, call.input.session.slice());
            },
            .list_mcp_servers, .configure_mcp_server => unreachable,
        }
    }

    fn lend(call: *CoreCall, run: *Run, target: *store_module.Store.WaitingLane, loan: *store_module.LaneLoan, session: []const u8) !void {
        call.parked_on = try target.lend(loan, session, store_module.LaneUnit.dispatchWake(run.shared.lifecycle.dispatchSender()));
    }

    fn resumeParked(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit) !enum { pending, finished } {
        call.parked_on = null;
        switch (call.input.tool) {
            .read_transcript => try call.resumeTranscript(run, unit, call.remote.?.result()),
            .message_agent => {
                const message = call.message.?;
                if (message.send) |*hop| {
                    try settled(hop.loan.result);
                    return .finished;
                }
                try message.lookup.loan.result;
                try call.postMessage(run, if (message.lookup.query.birth.answer) |found| found.birth_id else null);
            },
            .start_agent => {
                const spawn = call.spawn.?;
                if (spawn.birth) |*birth| {
                    try settled(birth.loan.result);
                    return .finished;
                }
                try spawn.choice.loan.result;
                if (run.shared.model_lists.request(.use).wake) run.shared.lifecycle.wakeDispatch();
                const arena = call.memory.allocator();
                call.snapshot = try run.shared.model_lists.capture(arena, .{ .discovery = .{ .model = spawn.args.requestedModel() } });
                _ = try unit.submit(.{ .catalog = .{ .arena = arena, .need = try call.snapshot.selection(arena) } });
            },
            .find_tools, .list_models, .search_sessions, .skill, .stop_action, .curr_time, .list_mcp_servers, .configure_mcp_server => unreachable,
        }
        return .pending;
    }

    fn postMessage(call: *CoreCall, run: *Run, birth: ?u64) !void {
        const message = call.message.?;
        message.send = .sending(.{ .binding = call.input.binding, .target = message.parsed.id.slice(), .birth = birth, .message = message.parsed.text }, run.shared.probes.storeFaults(.action_result));
        call.parked_on = try message.send.?.dispatch(run.shared.store, store_module.LaneUnit.dispatchWake(run.shared.lifecycle.dispatchSender()));
    }

    fn chooseModel(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit, request: child_model_choice.Request) !void {
        const spawn = call.spawn.?;
        const model = spawn.args.requestedModel();
        const transition = child_model_choice.transition(request, model, run.shared.usage);
        const accepted = switch (transition) {
            .start => |accepted| accepted,
            .fail => |*failure| {
                if (failure.refresh) |*refresh| {
                    for (refresh.connections()) |name| _ = run.shared.model_lists.request(.{ .live = name });
                    run.shared.lifecycle.wakeDispatch();
                }
                return call.refuseStart(run, unit, failure.kind.reason());
            },
        };
        if (accepted.remember) |name| {
            spawn.route = .{ .model = model, .connection = try spawn.args.useProvider(name) };
        }
        _ = try unit.submit(.{ .skill_context = .{ .arena = call.memory.allocator(), .session = call.input.session.slice(), .reload = false } });
    }

    fn refuseStart(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit, reason: []const u8) !void {
        const text = try std.fmt.allocPrint(call.memory.allocator(), "Rui could not start the agent: {s}. Nothing was started.", .{reason});
        try call.resolve(run, unit, false, text);
    }

    fn birthAgent(call: *CoreCall, run: *Run, workspace: []const u8) !void {
        const arena = call.memory.allocator();
        const spawn = call.spawn.?;
        const store = run.shared.store;
        const session = call.input.session.slice();
        spawn.inheritance = try child_environment.Inheritance.init(run.shared.environments, session, run.shared.allocator, arena);
        const committed = spawn.inheritance.?.messageCallback();
        spawn.prepared = try session_skills.prepareCreation(arena, run.shared.allocator, run.shared.io, workspace, run.settings.bash_facts.home, .{ .bytes = spawn.args.task });
        var input: store_module.BirthInput = .{
            .io = store.io,
            .served = undefined,
            .tools = undefined,
            .binding = call.input.binding,
            .caller = session,
            .task = undefined,
            .attached = undefined,
            .configuration = undefined,
            .committed = committed,
            .initial_skills = spawn.prepared.initial,
            .captured = if (spawn.prepared.captured) |*value| value else null,
            .choice = spawn.route,
            .result_buffer = &spawn.result,
        };
        spawn.args.describe(&input);
        spawn.birth = store_module.agentBirth(store, input, &spawn.key, run.shared.probes.storeFaults(.action_result));
        call.parked_on = try spawn.birth.?.dispatch(store, store_module.LaneUnit.dispatchWake(run.shared.lifecycle.dispatchSender()));
    }

    fn submitTranscript(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit, request: store_module.LaneUnit.Request) !void {
        const target = run.shared.store.bindToRef(call.transcript.?.request.session.slice());
        if (target == unit.lane) {
            _ = try unit.submit(request);
            return;
        }
        const job = call.remote orelse try call.memory.allocator().create(store_module.LaneUnit.TranscriptLoan);
        call.parked_on = try job.post(target, call.transcript.?.request.session.slice(), run.shared.lifecycle.dispatchSender(), request);
        call.remote = job;
    }

    fn resumeTranscript(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit, completed: anyerror!store_module.LaneUnit.Result) !void {
        call.advanceTranscript(run, unit, completed) catch |err| {
            call.remote = null;
            const answer = try call.transcript.?.failure(call.memory.allocator(), err);
            try call.resolve(run, unit, answer.succeeded, answer.text);
        };
    }

    fn advanceTranscript(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit, completed: anyerror!store_module.LaneUnit.Result) !void {
        const arena = call.memory.allocator();
        const transcript = call.transcript.?;
        if (try transcript.acceptRound(arena, try completed)) |request| return call.submitTranscript(run, unit, request);
        if (try transcript.nextWindow()) |win| {
            const target = run.shared.store.bindToRef(transcript.request.session.slice());
            try call.submitTranscript(run, unit, win.request(run.shared.store, target, &call.reader));
            return;
        }
        if (try transcript.afterWindows(arena)) |request| return call.submitTranscript(run, unit, request);
        call.remote = null;
        return call.resolve(run, unit, true, try transcript.finish(arena));
    }

    fn resolve(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit, succeeded: bool, text: []const u8) !void {
        _ = try unit.submit(.{ .core_write = .{ .faults = run.shared.probes.storeFaults(.action_result), .input = .{ .resolve_core = .{ .binding = call.input.binding, .code = if (succeeded) .succeeded else .failed, .result = text } } } });
    }

    fn settleSkill(call: *CoreCall, run: *Run, unit: *store_module.LaneUnit, value: store_module.CapturedSkill) !void {
        const arena = call.memory.allocator();
        const captured = try arena.create(store_module.CapturedSkill);
        captured.* = value;
        _ = try unit.submit(.{ .core_write = .{ .faults = run.shared.probes.storeFaults(.action_result), .input = .{ .settle_skill = .{ .binding = call.input.binding, .allocator = arena, .captured = captured } } } });
    }
};

const Home = struct {
    relist: ?*server_mcp_relist.Relist = null,
    core_call: ?*CoreCall = null,
    mail_loop: store_module.MailLoop = undefined,
    mail: ?*store_module.MailLoop = null,
    link: LaneLink,
    loans: [store_module.LaneUnit.Group.capacity]SettlementLoan = undefined,
    scratch: *LaneScratch,
    round: ?LaneRound = null,
    messages: store_module.ModelAdmissionPreparation = .{},
    continuations: store_module.ModelAdmissionPreparation = .{},
    tokens: AdmissionLanes = undefined,
    timers: ActionTimers = .{},
    turns: execution_turn.HomeTurns = .{},
    abandoned: execution_turn.AbandonedSweep = .{},

    fn init(home: *Home, lane: *store_module.Store.WaitingLane, scratch: *LaneScratch) void {
        heap_unfilled.initUnfilled(home, .{ .scratch = scratch }, &.{ "mail_loop", "link", "loans", "tokens" });
        heap_unfilled.initUnfilled(&home.link, .{}, &.{"unit"});
        home.link.unit.init(lane);
    }

    fn startMail(home: *Home, db: *store_module.Store, faults: store_module.Faults) void {
        home.mail_loop.init(db, home.link.unit.lane, faults, session_skills.mail_files);
        home.mail = &home.mail_loop;
    }

    pub fn start(home: *Home, native: *NativeTurn, now: ?u64) !bool {
        if (home.takeParked()) |call| {
            home.core_call = call;
            switch (try call.resumeParked(native.run, &home.link.unit)) {
                .pending => home.park(),
                .finished => home.clearCore(),
            }
            return true;
        }
        if (try home.link.unit.startFailure(home.othersReady())) return true;
        if (home.link.unit.reconcile()) return true;
        if (!native.run.shared.lifecycle.acceptsPreparation()) return try home.complete(native) or home.link.unit.receive(home.othersReady());
        if (home.link.mcp.picked()) {
            if (try home.link.mcp.start(&home.link.unit, native.attempts, toolResults(native.run))) return true;
            return home.link.unit.receive(home.othersReady());
        }
        if (now) |ms| if (try home.link.unit.publishDue(&native.crossings, ms)) return true;
        {
            var walk = native.run.slots.each(.bash_preparing);
            while (walk.next()) |slot| {
                const active = &slot.bash_preparing;
                if (active.stage == .preparing and home.link.unit.lane.homes(&active.attempt.binding.session)) return false;
            }
        }
        return home.turns.start(home, native, now);
    }

    pub fn startClass(home: *Home, native: *NativeTurn, class: execution_turn.HomeTurns.Class) !bool {
        const unit = &home.link.unit;
        switch (class) {
            .catalog => return native.catalog.start(native, unit),
            .expiry => return home.timers.expire(unit, native),
            .cutoff => return home.timers.cutOff(unit, native),
            .promotion => {
                const binding = native.run.slots.nextBackgroundDue(native.now(), .{ .index = unit.lane.index, .count = native.run.lane_count }) orelse return false;
                unit.promote(binding);
                return true;
            },
            .client => return unit.receive(home.othersReady()),
            .completion => return home.complete(native),
            .preparation => return home.prepare(native),
            .task_discovery => return home.link.mcp.discover(unit),
            .mcp => return home.link.mcp.start(unit, native.attempts, toolResults(native.run)),
            .relist => return if (home.relist) |owner| owner.saveCatalog(unit) else false,
            .core => return !unit.discovering() and unit.lane.current() and try home.pickCore(native),
            .local => return home.link.local.start(unit, native.attempts, toolResults(native.run), native.now()),
            .recovery => return unit.submit(.{ .recover = .{ .actions = native.activeActions(), .models = native.activeOperations(), .hold_models = native.run.shared.probes.releaseRetryRecovery() } }),
            .survey => return !unit.lane.current() and try unit.submit(.{ .survey = .{ .paused = native.turnsPaused(), .capacity = native.dispatchCapacity() } }),
            .message_read => return unit.submit(.{ .prepare = &home.messages }),
            .continuation_read => return unit.submit(.{ .prepare = &home.continuations }),
            .admission => unreachable,
        }
    }

    pub fn nextWake(home: *const Home, observed: ?u64) ?u64 {
        const app = if (home.timers.due) |due| due.wait_until else null;
        const now = observed orelse return app;
        if (!home.link.unit.attemptsRunning()) return app;
        const sweep = home.abandoned.wake(now) orelse return app;
        return @min(app orelse sweep, sweep);
    }

    pub fn startAdmission(home: *Home, native: *NativeTurn, class: execution_turn.Kind, observed: ?u64) !bool {
        const unit = &home.link.unit;
        if (unit.discovering() or !unit.lane.current()) return false;
        if (class == .bash) return home.pickBash(native);
        if (comptime test_pause.enabled) {
            if (commitHeld(native.run)) return false;
        }
        const lane = home.link.unit.lane;
        const run = native.run;
        if (oldestLaneModel(run, lane.index) != null or modelLaneBusy(run, lane.index) or !native.providerConfigured()) return false;
        const paused = native.turnsPaused();
        const capacity = native.dispatchCapacity();
        const found = lane.ready.answers(lane.admissionGate(), paused, capacity).kept();
        const prep = if (class == .tool_continuation) &home.continuations else &home.messages;
        if (prep.next() != .idle) return false;
        if (class == .retry) return home.startRetry(native, observed orelse return false);
        switch (class) {
            .message => if (!found.message) return false,
            .tool_continuation => if (!found.continuation) return false,
            .bash, .retry => unreachable,
        }
        home.tokens = AdmissionLanes.reserveWidth(run, store_module.Store.AdmissionUnit.limit);
        if (home.tokens.width == 0) return false;
        var selected: usize = 0;
        defer home.tokens.keep(&run.slots, selected);
        const faults = run.shared.probes.storeFaults(.attempt_admission);
        const kind: store_module.ModelAdmissionKind = if (class == .tool_continuation) .tool_continuation else if (paused) .open_turn_message else .message;
        const started = try unit.submit(.{ .admit = .{ .kind = kind, .preparation = prep, .width = home.tokens.width, .first = startOf(run, &home.scratch.model_preparation), .faults = faults } });
        if (started) selected = unit.selectedCount();
        return started;
    }

    fn startRetry(home: *Home, native: *NativeTurn, now: u64) !bool {
        const unit = &home.link.unit;
        const run = native.run;
        const reach = unit.retryReach(now, home.abandoned.due(now)) orelse return false;
        const sweeping = reach == .scheduled_and_running;
        home.tokens = AdmissionLanes.reserveWidth(run, 1);
        if (home.tokens.width == 0) return false;
        var selected: usize = 0;
        defer home.tokens.keep(&run.slots, selected);
        const running: Slots.RunningOperations = if (sweeping) Slots.RunningOperations.collect(&run.slots, run.shared.allocator) catch {
            home.abandoned.foundNone(now);
            return false;
        } else .{};
        defer running.deinit(run.shared.allocator);
        const started = try unit.submit(.{ .retry = .{
            .now_ms = now,
            .reach = reach,
            .active = if (sweeping) running.filter() else native.activeOperations(),
            .faults = run.shared.probes.storeFaults(.attempt_admission),
        } });
        if (started) selected = unit.selectedCount() else if (sweeping) home.abandoned.foundNone(now);
        return started;
    }

    pub fn pace(home: *const Home, busy: bool, can_start: bool, now_ns: u64) server_mcp.Pace {
        const relist = home.relist;
        const listing = if (relist) |owner| owner.listing() else false;
        return server_mcp.Pace.plan(busy, listing, can_start and home.link.unit.lane.available(), if (relist) |owner| owner.wakeAt() else null, now_ns / std.time.ns_per_ms);
    }

    fn pickCore(home: *Home, native: *NativeTurn) !bool {
        const unit = &home.link.unit;
        const capacity = native.dispatchCapacity();
        const lane = unit.lane;
        const found = lane.ready.answers(lane.admissionGate(), native.turnsPaused(), capacity).kept();
        if (!(found.core_call or found.mcp) or !coverNextCall(native.run)) return false;
        return unit.submit(.{ .pick_core = capacity });
    }

    fn picked(home: *Home, native: *NativeTurn, work: store_module.CoreWork) !void {
        const run = native.run;
        const unit = &home.link.unit;
        switch (work) {
            .action => |input| {
                std.debug.assert(unit.lane.homes(&input.binding.session));
                std.debug.assert(home.core_call == null);
                home.core_call = try run.shared.allocator.create(CoreCall);
                home.core_call.?.* = .{ .memory = .init(run.shared.allocator), .input = input };
                try home.core_call.?.read(native, home);
            },
            .auto_deny => |decision| {
                _ = try unit.submit(.{ .decline = .{ .decision = messageDecline(decision.action_id, decision.session.slice()), .faults = run.shared.probes.storeFaults(.action_result) } });
            },
            .unavailable_arguments => |call| {
                _ = try unit.submit(.{ .core_write = .{ .faults = run.shared.probes.storeFaults(.action_result), .input = .{ .unavailable = .{ .selected = call, .code = .spawn_failed, .text = store_module.unavailable_arguments_text } } } });
            },
            .mcp => |call| {
                return home.link.mcp.admit(native.attempts, toolResults(run), run.settings.mcp_servers, call);
            },
            inline .read_image, .github_pr_watch, .timer => |call, kind| {
                return home.link.local.admit(kind, native.attempts, toolResults(run), call, &home.link.unit, native.hosted);
            },
        }
    }

    fn executeCore(home: *Home, native: *NativeTurn) !void {
        const call = home.core_call.?;
        const run = native.run;
        switch (call.input.tool) {
            .list_mcp_servers, .configure_mcp_server => {
                defer home.clearCore();
                return home.link.mcp.manage(native.attempts, toolResults(run), run.settings.mcp_management, &call.input, if (call.bytes.len == call.input.arguments.reference.length) call.bytes else null);
            },
            else => {
                try call.execute(run, &home.link.unit);
                home.park();
            },
        }
    }

    fn clearCore(home: *Home) void {
        if (home.core_call) |call| call.deinit();
        home.core_call = null;
    }

    fn pickBash(home: *Home, native: *NativeTurn) !bool {
        const run = native.run;
        const lane = home.link.unit.lane;
        const capacity = native.dispatchCapacity().workInput();
        if (!lane.current() or !capacity.bash_open or !lane.ready.answers(lane.admissionGate(), native.turnsPaused(), capacity).kept().bash) return false;
        var free: [store_module.cohort_max]u8 = undefined;
        const buffers = reservedBashLanes(run, native.workspace, 1, &free);
        if (buffers.len == 0 or !coverNextCall(run)) return false;
        const token = run.slots.take() orelse return false;
        const buffer = buffers[0];
        defer if (home.link.bash == null) run.slots.giveBack(&.{token});
        if (!try home.link.unit.submit(.{ .bash = .{ .reservation = .{ .out = &native.workspace.bash_lanes.at(buffer).input, .capacity = capacity, .timeout_ms = run.settings.bash_timeout_ms }, .faults = run.shared.probes.storeFaults(.attempt_admission) } })) return false;
        home.link.bash = .{ .token = token, .buffer = buffer };
        return true;
    }

    fn prepare(home: *Home, native: *NativeTurn) !bool {
        const run = native.run;
        if (home.round == null) {
            const allowance = native.modelPreparationAllowance();
            switch (beginLaneAdvance(run, home.link.unit.lane.index, &home.scratch.model_preparation, allowance.bytes, allowance.items)) {
                .idle => return false,
                .done => return true,
                .advance => |round| home.round = round,
            }
        }
        const round = &home.round.?;
        std.debug.assert(std.meta.eql(round.slot.model_preparing.binding, round.owner.binding));
        if (round.progress == .read) {
            const page = &round.preparation.page;
            std.debug.assert(std.meta.eql(page.binding, round.owner.binding));
            run.shared.probes.traceOperation("model_page_start", round.owner.binding);
            _ = try home.link.unit.submit(.{ .page = page });
        } else home.finishPreparation(native);
        return true;
    }

    fn finishPreparation(home: *Home, native: *NativeTurn) void {
        finishLaneAdvance(native.run, native.reactor, .{ .lanes = native.workspace }, &native.workspace.listings, home.round.?);
        home.round = null;
    }

    pub fn advanceUnit(home: *Home, native: *NativeTurn, sweep: *independent.Sweep) !void {
        const unit = &home.link.unit;
        if (unit.idle()) return;
        const run = native.run;
        const more = !home.hostedResult() and unit.failures.first == null and canGroup(run.slots.status().occupied, run.slots.freeSlots(), run.execution.facts().scratch_used_bytes, run.settings.limits.request_scratch_limit_bytes);
        const started = switch (unit.continuation(more)) {
            .advance => false,
            .mutation => unit.receive(home.othersReady()),
            .completion => try home.complete(native),
        };
        if (started) {
            sweep.note(true);
            sweep.pending(unit);
            return;
        }
        if (!unit.advanceGrouped(more)) {
            try home.consume(native, false);
            return sweep.pending(unit);
        }
        sweep.note(true);
        try home.finish(native, false);
    }

    fn othersReady(home: *const Home) bool {
        return home.link.ready.first != null;
    }

    fn nextLoan(home: *Home) *SettlementLoan {
        const unit = &home.link.unit;
        return &home.loans[if (unit.held()) unit.retained.members().len else 0];
    }

    fn complete(home: *Home, native: *NativeTurn) !bool {
        const node = home.link.ready.first orelse return false;
        const item: *Slots.Completed = @fieldParentPtr("node", node);
        const run = native.run;
        const slot = run.slots.at(item.slot);
        std.debug.assert(run.slots.indexOf(slot) == item.slot);
        const unit = &home.link.unit;
        const loan = home.nextLoan();
        if (slot.* == .bash) {
            _ = home.link.ready.popFirst();
            return home.settleBash(native, slot, loan);
        }
        _ = home.link.ready.popFirst();
        const completion = slot.provider.completion.?;
        std.debug.assert(completion.transfer == &slot.provider.transfer);
        const binding = slot.provider.owner.binding;
        slot.provider.completion = null;
        loan.* = .{ .model = null };
        completeTransfer(run, native.workspace, slot, completion, &loan.model);
        const entry = if (loan.model) |*entry| entry else {
            if (unit.failures.first == null) {
                std.debug.assert(slot.* != .provider);
                return home.complete(native);
            }
            return if (unit.held()) false else unit.startFailure(home.othersReady());
        };
        const output = settleItemOf(run, native.workspace, entry);
        std.debug.assert(std.meta.eql(binding, output.binding));
        errdefer {
            entry.withdrawBash(&run.slots);
            entry.close();
            run.release(slot);
        }
        try home.link.unit.settleModel(output, home.othersReady());
        return true;
    }

    fn settleBash(home: *Home, native: *NativeTurn, slot: *ExecutionSlot, loan: *SettlementLoan) !bool {
        const run = native.run;
        const active = &slot.bash;
        const binding = active.attempt.binding;
        run.shared.probes.traceAction("bash_retired", binding);
        const result = toolResults(run).create(binding.action_id, tool_record.Runner.bash.resultProfile(true)) catch |err| {
            _ = failBash(run, slot, "Bash result allocation", err);
            return err;
        };
        var parked = false;
        defer if (!parked) result.destroy();
        const saved = materializeBashResult(run, slot, result) orelse return true;
        loan.* = .{ .action = .{ .slot = active.attempt.token.index, .result = result, .instructions = .init(run.shared.allocator) } };
        defer if (!parked) loan.action.instructions.deinit();
        const reached = reachedAgentsMd(run, &loan.action.instructions, &active.execution.named);
        errdefer {
            result.settleRetention(false);
            closeBashDelivery(run, slot);
        }
        if (!run.slots.claimTerminalDelivery(active.attempt.token)) return error.DuplicateTerminalDelivery;
        try home.link.unit.settleAction(.{
            .binding = binding,
            .code = saved.code,
            .faults = run.shared.probes.storeFaults(.action_result),
            .reached = reached,
            .result = .{ .value = saved.value, .evidence = bashResultEvidence(saved.code) },
        }, home.othersReady());
        parked = true;
        return true;
    }

    fn stopResult(result: @FieldType(store_module.LaneUnit.Result, "stopped")) !stop_tool.Next {
        const outcome = result catch |err| return if (err == error.StaleActionAttemptBinding) .done else err;
        return stop_tool.afterStop(outcome);
    }

    fn abandonRound(home: *Home, slot: *const ExecutionSlot) void {
        if (home.preparing(slot)) home.round = null;
    }

    fn preparing(home: *const Home, slot: *const ExecutionSlot) bool {
        return if (home.round) |*round| round.slot == slot else false;
    }

    fn revocation(slot: *const ExecutionSlot, stopped: bool) enum { already_stopping, stop, cancel, claim, keep, unlink, release } {
        if (comptime test_pause.enabled) {
            const held = switch (slot.*) {
                .provider => |active| active.gate == .holding_result or active.gate == .holding_handoff or active.gate == .holding_leased_handoff,
                .bash => |active| active.gate == .holding_result,
                else => false,
            };
            if (held) return .keep;
        }
        return switch (slot.*) {
            .bash => if (slot.bash.stop_accepted) .already_stopping else .stop,
            .bash_preparing => if (stopped) .cancel else .claim,
            .provider => if (slot.provider.completion != null) .unlink else .release,
            else => .release,
        };
    }

    fn answerOwner(facts: struct { draining: bool, core_call: bool, local_pending: bool }) enum { dropped_core, local, home } {
        if (facts.draining and facts.core_call) return .dropped_core;
        return if (facts.local_pending) .local else .home;
    }

    fn promoted(outcome: @typeInfo(@FieldType(store_module.LaneUnit.Result, "promote")).error_union.payload) !void {
        switch (outcome) {
            .infrastructure_failure, .session_damaged, .conflict => return error.ActionPromotionFailed,
            else => {},
        }
    }

    fn survival(lost: bool) error{StoreFenced}!void {
        if (lost) return error.StoreFenced;
    }

    const StandingResult = @typeInfo(@FieldType(@FieldType(store_module.LaneUnit.Result, "standing"), "result")).error_union.payload;

    fn launchVerdict(result: StandingResult, draining: bool) union(enum) { keep, promote, revoke: bool } {
        if (draining) return .keep;
        return switch (result) {
            .current => .keep,
            .promote => .promote,
            .retired => .{ .revoke = false },
            .stopped => .{ .revoke = true },
        };
    }

    fn finishFailure(run: *Run, answer: @FieldType(store_module.LaneUnit.Result, "failure")) !void {
        defer releaseFailure(run, answer.binding);
        answer.result catch |err| if (err != error.SupersededByControl and err != error.SessionDamaged) return err;
    }

    fn finishClaim(run: *Run, answer: @FieldType(store_module.LaneUnit.Result, "claim")) !void {
        const binding: execution.CustodyBinding = .{ .model = answer.binding };
        const claimed = answer.result catch |err| {
            if (run.slots.find(.{ .saving_failure = binding }) orelse run.slots.find(.{ .binding = binding })) |slot| run.release(slot);
            return if (err != error.SupersededByControl and err != error.SessionDamaged) err;
        };
        if (run.slots.find(.{ .saving_failure = binding })) |slot| {
            if (claimed) run.release(slot);
            return;
        }
        const slot = run.slots.find(.{ .binding = binding }) orelse return;
        const active = &slot.model_refreshing;
        if (claimed) {
            if (launchTicket(run, &answer.binding.session, "credential refresh claim", false)) |ticket| {
                active.claim_ticket = ticket;
                active.claim_saving = false;
                return;
            }
        }
        if (!run.slots.claimTerminalDelivery(active.owner.token)) return error.DuplicateTerminalDelivery;
        run.slots.retire(slot, run);
    }

    fn releaseFailure(run: *Run, binding: execution.CustodyBinding) void {
        if (run.slots.find(.{ .saving_failure = binding })) |slot| run.release(slot);
    }

    fn consume(home: *Home, native: *NativeTurn, draining: bool) !void {
        if (home.hostedResult()) return;
        const unit = &home.link.unit;
        var failure: ?anyerror = null;
        while (unit.nextDelivery()) |delivery| {
            home.loans[delivery.index].finish(native, delivery, draining or native.run.shared.store.isFenced()) catch |err| {
                if (failure == null or failure.? == error.StoreFenced) failure = err;
            };
        }
        if (failure) |err| return err;
    }

    fn park(home: *Home) void {
        const call = home.core_call orelse return;
        if (call.parked_on == null) return;
        const lane = home.link.unit.lane;
        lane.parkTranscript(&call.parked, &call.input);
        home.core_call = null;
    }

    fn takeParked(home: *Home) ?*CoreCall {
        const lane = home.link.unit.lane;
        const entry = lane.returnedTranscript(struct {
            fn returned(node: *Parked) bool {
                const call: *CoreCall = @alignCast(@fieldParentPtr("parked", node));
                return call.parked_on.?.returned();
            }
        }.returned) orelse return null;
        return @alignCast(@fieldParentPtr("parked", entry));
    }

    fn drainPending(homes: []Home, sweep: *const independent.Sweep) bool {
        if (sweep.busy()) return true;
        for (homes) |*home| {
            while (home.takeParked()) |call| call.deinit();
            if (home.link.unit.lane.ready.parked != null) return true;
        }
        return false;
    }

    fn failurePhase(home: *const Home) ?[]const u8 {
        const unit = &home.link.unit;
        return if (home.hostedResult() or unit.saving_failure) null else unit.failurePhase();
    }

    fn hostedResult(home: *const Home) bool {
        return home.link.local.pending != null or home.link.mcp.delivering();
    }

    fn grouped(home: *const Home) bool {
        const unit = &home.link.unit;
        return !unit.saving_failure and !home.hostedResult() and unit.retained.len != 0;
    }

    pub fn finish(home: *Home, native: *NativeTurn, draining: bool) !void {
        const phase = home.failurePhase();
        home.finishCompleted(native, draining) catch |err| {
            if (phase) |name| native.run.storeFailure(name, err);
            return err;
        };
    }

    fn finishCompleted(home: *Home, native: *NativeTurn, draining: bool) !void {
        const run = native.run;
        const unit = &home.link.unit;
        const lane = unit.lane;
        if (home.grouped()) {
            try home.consume(native, draining);
            return survival(unit.lost());
        }
        const completed = unit.completion();
        switch (answerOwner(.{ .draining = draining, .core_call = home.core_call != null, .local_pending = home.link.local.pending != null })) {
            .dropped_core => return home.clearCore(),
            .local => return home.link.local.finish(unit, &completed, native.attempts, toolResults(run), native.hosted, draining),
            .home => {},
        }
        switch (completed) {
            .client => return,
            .recovery => |answer| {
                if (try answer) run.shared.probes.retryRecovered();
                return;
            },
            .promote => |answer| return promoted(try answer),
            .standing => |checked| {
                const verdict = launchVerdict(try checked.result, draining);
                const binding = checked.check.binding;
                if (!draining) lane.checkedLaunch(checked.check);
                const stopped = switch (verdict) {
                    .keep => return,
                    .promote => return unit.promote(binding.action),
                    .revoke => |stopped| stopped,
                };
                switch (try home.link.revoke(native.attempts, toolResults(run), binding, stopped)) {
                    .absent => {},
                    .retired => return lane.finishAttempt(binding, null),
                    .settling => return,
                }
                const slot = run.slots.find(.{ .binding = binding }) orelse return error.MissingLaunchAuthority;
                if (checked.control) |*key| run.shared.probes.traceOperationControl("effect_stop_requested", key.slice(), binding.model);
                switch (revocation(slot, stopped)) {
                    .already_stopping => return,
                    .stop => {
                        slot.bash.stop_accepted = true;
                        _ = run.slots.changeBash(slot, bash.Execution.requestStop, .{native.now()});
                        return;
                    },
                    .cancel => {
                        home.nextLoan().* = .{ .stopping = slot };
                        return unit.settleAction(.{ .binding = binding.action, .code = .cancelled, .result = .{ .value = .{ .text = "Bash was stopped before launch." } }, .faults = .{} }, home.othersReady());
                    },
                    .claim => if (!run.slots.claimTerminalDelivery(slot.bash_preparing.attempt.token)) return error.DuplicateTerminalDelivery,
                    .keep => {
                        if (supersedeHeldHandoff(slot)) lane.finishAttempt(binding, null);
                        return;
                    },
                    .unlink => home.link.ready.remove(&slot.provider.completed.node),
                    .release => {},
                }
                home.abandonRound(slot);
                lane.finishAttempt(binding, null);
                _ = releaseSlot(run, native.workspace, slot, .superseded);
                return;
            },
            .failure => |answer| {
                try finishFailure(run, answer);
                return;
            },
            .claim => |answer| return finishClaim(run, answer),
            .survey, .preparation => |answer| return answer,
            .core_pick => |result| {
                if (try CoreCall.selected(result, draining)) |work| try home.picked(native, work);
                return;
            },
            .core_done => |result| {
                defer home.clearCore();
                return CoreCall.settled(result);
            },
            .stopped => |result| {
                const call = home.core_call.?;
                const arena = call.memory.allocator();
                switch (try stopResult(result)) {
                    .done => home.clearCore(),
                    .refused => |reason| return call.resolve(run, unit, false, try stop_tool.refusal(arena, reason)),
                    .read => {
                        call.result = try arena.create(action_page.Read);
                        _ = try unit.submit(.{ .action_read = .{ .arena = arena, .request = call.target, .out = call.result } });
                    },
                }
                return;
            },
            .action_read => |result| {
                try result;
                const call = home.core_call.?;
                return call.resolve(run, unit, true, try stop_tool.render(call.memory.allocator(), call.result));
            },
            .transcript, .parts => {
                try home.core_call.?.resumeTranscript(run, unit, completed);
                return home.park();
            },
            .skill_context => |result| {
                const call = home.core_call.?;
                const context = try result;
                if (call.input.tool == .start_agent) {
                    try call.birthAgent(run, context.workspace);
                    return home.park();
                }
                const capture = try session_skills.captureFrom(call.memory.allocator(), run.shared.allocator, run.shared.io, context.workspace, context.catalog, &call.skill, run.settings.bash_facts.home, .{ .latest = context.latest });
                return call.settleSkill(run, unit, capture);
            },
            .catalog => |result| {
                const call = home.core_call.?;
                if (call.input.tool == .start_agent) {
                    const spawn = call.spawn.?;
                    return call.chooseModel(run, unit, .{ .lookup = .{ .saved = spawn.savedProvider(), .candidates = call.snapshot.observeModel(try result, run.shared.usage, &spawn.candidates) } });
                }
                const text = try ListModels.render(run, call.memory.allocator(), call.snapshot, try result);
                return call.resolve(run, unit, true, text);
            },
            .arguments => |a| {
                if (home.core_call) |call| {
                    std.debug.assert(a.reader == &call.reader.?);
                    if (call.transcript != null) {
                        try call.resumeTranscript(run, unit, completed);
                        return home.park();
                    }
                    return call.advanceArguments(native, home, @intCast(a.start + a.length), a.result);
                }
                try a.result;
                bash.Preparation.acceptWindow(a.reader, a.start, a.length);
                return;
            },
            else => {},
        }
        const kept = survival(unit.lost());
        switch (completed) {
            .survey, .client, .arguments, .standing, .promote, .failure, .claim, .preparation, .recovery => unreachable,
            .admission => |slot| {
                const saved = slot.saved;
                for (saved) |*answer| std.debug.assert(lane.homes(&answer.permit.binding.session));
                home.tokens.settle(run, saved, &home.scratch.model_preparation, if (draining) .retire else .prepare);
                _ = try slot.result;
            },
            .page => {
                const round = &home.round.?;
                std.debug.assert(std.meta.eql(round.slot.model_preparing.binding, round.owner.binding));
                round.pageRead(run.shared.probes, unit.finishPage(&round.preparation.page), draining);
                if (round.progress != .read) home.finishPreparation(native);
            },
            .model, .publish, .core_pick, .core_done, .stopped, .action_read, .transcript, .parts, .skill_context, .catalog => unreachable,
            .app_wait, .expire, .cut_off => try home.timers.finish(&completed),
            .catalog_source => |answer| native.catalog.source(native, answer, draining) catch |err| native.catalog.fail(native, err),
            .catalog_save => |answer| if (answer) |_| native.catalog.finish(native) else |err| native.catalog.fail(native, err),
            .mcp_catalog => |answer| return home.relist.?.catalogSaved(try answer, server_host.nowNs(run.shared.io) / std.time.ns_per_ms),
            .action, .mcp_refuse, .hosted_admit, .mcp_input, .mcp_hand, .hosted_check, .mcp_tasks => return home.link.mcp.finish(unit, native.attempts, toolResults(run), run.settings.mcp_servers, completed, draining),
            .bash => |bash_answer| {
                const held = home.link.bash.?;
                home.link.bash = null;
                if (draining) {
                    run.slots.giveBack(&.{held.token});
                    _ = try bash_answer;
                    return;
                }
                if (try action_attempt.attachSettled(native.attempts, held.token, bash_labels, bash_answer)) |attempt| queueBashAttempt(run, held.buffer, attempt);
            },
        }
        return kept;
    }
};

fn drainHomes(native: *NativeTurn, homes: []Home) void {
    const run = native.run;
    for (homes) |*home| home.link.unit.stop();
    while (true) {
        run.shared.lifecycle.resetDispatchWake();
        var sweep: independent.Sweep = .{};
        for (homes) |*home| {
            const unit = &home.link.unit;
            if (!unit.idle()) {
                const result = if (sweep.resumeUnit(unit)) home.finish(native, true) else home.consume(native, true);
                result catch |err| {
                    run.shared.lifecycle.fenceDispatch("lane shutdown", err);
                };
            }
            while (sweep.canFinish(unit)) {
                const decision = unit.drainFailure() catch |err| {
                    run.shared.lifecycle.fenceDispatch("terminal shutdown", err);
                    break;
                };
                switch (decision) {
                    .done => break,
                    .started => sweep.pending(unit),
                    .retired => |binding| Home.releaseFailure(run, binding),
                }
            }
        }
        var drained = true;
        for (homes) |*home| if (home.mail) |mail| {
            if (store_module.MailLoop.drain(mail)) home.mail = null else drained = false;
        };
        if (Home.drainPending(homes, &sweep)) drained = false;
        if (drained) break;
        sweep.wait(run.shared.lifecycle, 1000);
    }
    for (homes) |*home| {
        while (home.link.ready.popFirst()) |node| {
            const item: *Slots.Completed = @fieldParentPtr("node", node);
            const slot = run.slots.at(item.slot);
            if (slot.* == .bash) slot.bash.completed = null;
        }
        home.link.mcp.shutdown(toolResults(run));
        home.clearCore();
        home.link.local.shutdown(native.attempts, toolResults(run));
        home.link.unit.detach();
        home.messages.deinit();
        home.continuations.deinit();
    }
    heap_unfilled.freeUnfilled(run.shared.allocator, Home, homes);
    run.homes = &.{};
}

fn serveHomes(native: *NativeTurn, owned: []store_module.Store.WaitingLane, schedule: anytype) !void {
    const run = native.run;
    const lifecycle = run.shared.lifecycle;
    native.workspace.lane0.idle();
    const homes = try heap_unfilled.allocUnfilled(run.shared.allocator, Home, owned.len);
    var links: [store_module.max_lanes]*LaneLink = undefined;
    for (homes, owned, 0..) |*home, *lane, i| {
        const scratch = laneScratch(native.workspace, lane.index, false) orelse {
            heap_unfilled.freeUnfilled(run.shared.allocator, Home, homes);
            return error.OutOfMemory;
        };
        home.init(lane, scratch);
        links[i] = &home.link;
    }
    var discovery: server_mcp.Discovery = .{};
    for (homes) |*home| home.link.mcp.register(&discovery);
    homes[0].relist = run.execution.relist;
    run.homes = links[0..homes.len];
    for (homes) |*home| {
        home.link.unit.attach(lifecycle.dispatchSender());
        home.startMail(run.shared.store, run.shared.probes.storeFaults(.action_result));
    }
    lifecycle.finishHomeStartup();
    defer drainHomes(native, homes);
    independent.dispatch(native, homes, schedule) catch |err| {
        lifecycle.fenceDispatch("execution lanes", err);
        if (comptime @TypeOf(schedule) != @TypeOf(null)) return err;
    };
}

test "starting a connection leaves most of its block unwritten" {
    const page = 4096;
    const homes = try heap_unfilled.allocUnfilled(std.testing.allocator, Home, 1);
    defer heap_unfilled.freeUnfilled(std.testing.allocator, Home, homes);
    const bytes = std.mem.sliceAsBytes(homes);
    @memset(bytes, 0x5a);
    homes[0].init(undefined, undefined);
    homes[0].startMail(undefined, .{});
    var written: usize = 0;
    var chunks = std.mem.window(u8, bytes, page, page);
    while (chunks.next()) |chunk| written += @intFromBool(!std.mem.allEqual(u8, chunk, 0x5a));
    try std.testing.expect(bytes.len > 30 * page);
    try std.testing.expect(written < 10);
}

test "home turns give a sparse retry the next first pick with one shared credit" {
    const TurnHome = struct {
        turns: execution_turn.HomeTurns = .{},
        hot: bool = false,
        due: bool = false,
        picked: ?execution_turn.Kind = null,

        pub fn startClass(_: *@This(), _: *DispatchCapacity, _: execution_turn.HomeTurns.Class) !bool {
            return false;
        }

        pub fn startAdmission(home: *@This(), credit: *DispatchCapacity, class: execution_turn.Kind, _: ?u64) !bool {
            if (!credit.hasCredit()) return false;
            switch (class) {
                .message, .bash => if (!home.hot) return false,
                .retry => if (!home.due) return false,
                else => return false,
            }
            home.picked = class;
            credit.* = .fromFree(0, false);
            return true;
        }
    };
    var homes = [_]TurnHome{ .{ .hot = true }, .{} };
    var rotation: independent.CreditRotation = .{};
    for (0..32) |pass| {
        homes[1].due = pass > 0;
        const free = 1 - pass % 2;
        var credit: DispatchCapacity = .fromFree(free, false);
        const first = rotation.first;
        for (0..homes.len) |offset| {
            const index = (first + offset) % homes.len;
            const home = &homes[index];
            home.picked = null;
            const before: usize = @intFromBool(credit.hasCredit());
            _ = try home.turns.start(home, &credit, 0);
            rotation.spent(index, homes.len, before, @intFromBool(credit.hasCredit()));
        }
        try std.testing.expect((homes[1].picked == .retry) == (pass % 4 == 2));
        try std.testing.expect((homes[0].picked != null) == (pass % 4 == 0));
    }
}

fn traceStop(run: *Run, measurement: *lifecycle_measurement.Measurement) void {
    const stop = measurement.stopped(std.Io.Clock.Timestamp.now(run.shared.io, .awake));
    if (stop.boundary) |boundary| run.shared.probes.traceServiceBoundary(boundary.start_ns, boundary.end_ns, boundary.wait_ns);
    run.shared.probes.traceLifecycleService(stop.lifecycle_gap_ns);
}

fn catchUpCorpus(run: *Run, pace: *corpus_pace.Pace) corpus_pace.Step {
    return indexCorpus(run.shared.store, pace) catch |err| {
        run.shared.lifecycle.fenceDispatch("session search indexing", err);
        return pace.failed();
    };
}

fn indexCorpus(storage: *store_module.Store, pace: *corpus_pace.Pace) !corpus_pace.Step {
    const step = pace.step(server_host.nowNs(storage.io), storage.commitGeneration());
    if (step != .index) return step;
    return pace.finished(try storage.catchUpCorpus());
}

pub fn finishCorpus(storage: *store_module.Store, served: anyerror!server_host.Stop) !void {
    const stop = try served;
    if (stop != .normal or storage.isFenced()) return;
    drainCorpus(storage, server_host.nowNs(storage.io) +| std.time.ns_per_s) catch |err|
        stderr.print("rui: session search indexing at shutdown failed: {s}\n", .{@errorName(err)});
}

pub fn drainCorpus(storage: *store_module.Store, until: u64) !void {
    var pace: corpus_pace.Pace = .{};
    while (try indexCorpus(storage, &pace) == .index) {
        if (server_host.nowNs(storage.io) >= until) return;
    }
}

fn watchDrain(run: *Run, drain: *host_drain.Watch, outlook: host_drain.RetryOutlook, native: *NativeTurn, busy: bool) ?u64 {
    const until = run.shared.lifecycle.drainUntil() orelse return std.math.maxInt(u64);
    const decision = drain.observe(.{
        .now_ns = server_host.nowNs(run.shared.io),
        .until_ns = until,
        .idle = !busy and !native.workInFlight(),
        .running = run.slots.running(),
        .retry = if (native.dispatchFenced()) .none else outlook,
    });
    switch (decision) {
        .wait_at_most_ns => |ns| return std.math.divCeil(u64, ns, std.time.ns_per_ms) catch unreachable,
        .stop => |ended| {
            if (run.shared.lifecycle.finishDrain(ended)) run.shared.lifecycle.wakeListener();
            return null;
        },
    }
}

const NativeTurn = struct {
    run: *Run,
    reactor: ?*provider.Reactor,
    workspace: *Workspace,
    measurement: *lifecycle_measurement.Measurement,
    hosted: *HostedActions,
    attempts: action_attempt.Parts,
    catalog: CatalogWork = .{},
    crossings: store_module.LaneUnit.Crossings = .{},

    drain: host_drain.Watch = .{},
    index_pace: corpus_pace.Pace = .{},
    heap_release: HeapRelease = .{},
    corpus: corpus_pace.Step = .current,

    pub fn nowNs(native: *const NativeTurn) u64 {
        return server_host.nowNs(native.run.shared.io);
    }

    pub fn collectCompletions(native: *NativeTurn) !bool {
        const reactor = native.reactor orelse return false;
        const run = native.run;
        try native.driveTransport();
        var progress = native.serviceListing();
        for (0..store_module.cohort_max) |_| {
            const completion = try reactor.nextCompletion(run.shared.probes.fails(.response_seal)) orelse break;
            const slot = run.slots.find(.{ .transfer = completion.transfer }) orelse return error.UnknownTransportCompletion;
            const active = &slot.provider;
            const home = run.homeOf(&active.owner.binding.session);
            std.debug.assert(active.completion == null);
            if (active.transfer.routedTurn()) |key| {
                const response = classifyArrival(run, native.workspace, active, completion);
                observePause(run, .arrival, key.provider.slice(), execution.transferDecision(completion.outcome, response, active.transfer.rateLimit()));
            }
            active.completion = completion;
            active.completed = .{ .slot = active.owner.token.index };
            progress = true;
            if (comptime test_pause.enabled) {
                if (holdResult(run, native.workspace, slot, completion)) continue;
            }
            home.ready.append(&active.completed.node);
        }
        return progress;
    }

    pub fn serviceWorkers(native: *NativeTurn, sweep: *independent.Sweep, cleanup: *std.Io.Clock.Timestamp, relist: ?*server_mcp_relist.Relist, primary: *store_module.Store.WaitingLane) !std.Io.Clock.Timestamp {
        const run = native.run;
        const lifecycle = run.shared.lifecycle;
        {
            const can_start = lifecycle.beginSharedLaunch();
            defer if (can_start) lifecycle.endLaunch();
            sweep.note(serviceSignIns(run, can_start));
            if (relist) |owner| sweep.note(try owner.serviceShared(server_host.nowNs(run.shared.io) / std.time.ns_per_ms, can_start));
        }
        if (run.auth_worker) |worker| if (native.reactor) |reactor| {
            sweep.note(advanceCredentialWork(run, reactor, worker, .{ .lanes = native.workspace }, &native.workspace.listings));
        };
        sweep.note(native.advanceDurableLaunches());
        sweep.note(native.advanceBashPreparation());
        sweep.note(advanceBash(run, native.workspace, native.now()));
        const scanned = native.now();
        sweep.note(native.advanceRetainedCleanup(scanned, cleanup));
        native.corpus = if (run.shared.store.kind() == .sqlite and primary.available()) catchUpCorpus(run, &native.index_pace) else .current;
        return scanned;
    }

    pub fn waitLimit(native: *NativeTurn, outlook: host_drain.RetryOutlook, busy: bool, progress: bool, relist: ?*server_mcp_relist.Relist) ?u64 {
        const run = native.run;
        const lifecycle = run.shared.lifecycle;
        const limit = watchDrain(run, &native.drain, outlook, native, busy) orelse return null;
        const listing = (if (relist) |owner| owner.listing() else false) or (if (native.reactor) |reactor| reactor.listingPending() else false);
        if (progress) native.heap_release.worked = true;
        if (!busy and native.heap_release.due(&run.slots, listing, native.corpus != .current)) {
            process.releaseFreeHeap();
            native.heap_release.releases +|= @intFromBool(@import("os").glibc_malloc);
        }
        lifecycle.publishDispatch(.{ .occupied = @intCast(run.slots.status().occupied), .listing = listing, .indexing = native.corpus != .current, .releases = native.heap_release.releases });
        return limit;
    }

    pub fn idleWait(native: *NativeTurn, sweep: *const independent.Sweep, scanned: std.Io.Clock.Timestamp, limit: u64) void {
        const bounded = @min(limit, transportWaitMs(&native.run.slots));
        const started = native.now();
        const delay = native.attempts.custody.backgroundWaitMs(scanned, started, bounded);
        sweep.wait(native.run.shared.lifecycle, native.corpus.waitMs(delay) orelse return);
        native.measurement.waited(started, native.now());
    }

    fn init(run: *Run, workspace: *Workspace, reactor: ?*provider.Reactor, measurement: *lifecycle_measurement.Measurement, hosted: *HostedActions, attempts: action_attempt.Parts) NativeTurn {
        return .{ .run = run, .workspace = workspace, .reactor = reactor, .measurement = measurement, .hosted = hosted, .attempts = attempts };
    }

    pub fn now(self: *NativeTurn) std.Io.Clock.Timestamp {
        return std.Io.Clock.Timestamp.now(self.run.shared.io, .awake);
    }

    pub fn noteLifecycleOpportunity(self: *NativeTurn) void {
        self.run.history_memos.maintain(self.run.shared.io, self.nowNs());
        serviceProviderRequests(self.run, self.reactor, self.workspace, self.run.shared.model_lists.takeWork(), &self.catalog);
        const service = self.measurement.serviced(self.now());
        if (service.boundary) |boundary| self.run.shared.probes.traceServiceBoundary(boundary.start_ns, boundary.end_ns, boundary.wait_ns);
        if (service.lifecycle_gap_ns) |gap| self.run.shared.probes.traceLifecycleService(gap);
    }

    pub fn releasePauses(self: *const NativeTurn) u64 {
        const pauses = self.run.shared.store.connectionPauses();
        if (pauses.nextEnd() != null) {
            if (store_module.readUnixMilliseconds(self.run.shared.io)) |now_ms| self.run.shared.store.changePauses(.{ .release = now_ms }) else |_| {}
        }
        return pauses.pacing;
    }

    pub noinline fn advanceDurableLaunches(self: *NativeTurn) bool {
        return callAdvanceDurableLaunches(self.run, self.reactor);
    }

    pub noinline fn advanceBashPreparation(self: *NativeTurn) bool {
        return callAdvanceBashPreparation(self.run, self.workspace);
    }

    pub noinline fn advanceRetainedCleanup(self: *NativeTurn, observed: std.Io.Clock.Timestamp, retry_at: *std.Io.Clock.Timestamp) bool {
        return callAdvanceRetainedCleanup(self.run, observed, retry_at);
    }

    pub fn executionEnding(self: *const NativeTurn) bool {
        return self.run.shared.lifecycle.executionEnding();
    }

    pub fn dispatchFenced(self: *const NativeTurn) bool {
        return !self.run.shared.lifecycle.launchAllowed();
    }

    pub fn providerConfigured(self: *const NativeTurn) bool {
        return self.run.settings.providers.any();
    }

    pub fn dispatchCapacity(self: *const NativeTurn) DispatchCapacity {
        return self.run.dispatchCapacity();
    }

    pub fn workInFlight(self: *const NativeTurn) bool {
        for (self.run.homes) |link| if (link.local.any() or link.mcp.busy()) return true;
        return self.run.slots.status().occupied != 0 or self.hosted.any();
    }

    pub noinline fn pollMail(self: *NativeTurn) error{Fence}!bool {
        const store = self.run.shared.store;
        return store.pollMail(bindMail, self.run.shared.probes.storeFaults(.action_result)) catch |err| {
            try self.run.shared.lifecycle.mailRoundFailed(store, err);
            return false;
        };
    }

    fn activeOperations(self: *const NativeTurn) store_module.ActiveOperationFilter {
        return .{
            .context = self,
            .containsFn = activeOperationContains,
            .maximum_exclusions = self.run.slots.status().len,
        };
    }

    fn activeActions(self: *const NativeTurn) store_module.ActiveOperationFilter {
        return .{
            .context = self,
            .containsFn = activeActionContains,
            .maximum_exclusions = self.run.slots.capacity(),
        };
    }

    pub fn unixMilliseconds(self: *const NativeTurn) ?u64 {
        return std.math.cast(u64, store_module.readUnixMilliseconds(self.run.shared.io) catch return null);
    }

    pub fn turnsPaused(self: *const NativeTurn) bool {
        return self.run.shared.lifecycle.turnsHeld();
    }

    pub fn driveTransport(self: *NativeTurn) error{Fence}!void {
        if (self.reactor.?.failed()) |err| {
            self.run.shared.lifecycle.fenceDispatch("transport reactor", err);
            return error.Fence;
        }
        self.run.shared.probes.observeUnprocessedCompletions(self.reactor.?);
    }

    fn serviceListing(self: *NativeTurn) bool {
        const reactor = self.reactor orelse return false;
        for (listing_slot.ListingSlot.all) |kind| {
            if (kind == .catalog or reactor.finishedListing(kind) == null) continue;
            finishListing(self.run, reactor, kind, self.workspace.listings.getPtr(kind));
            return true;
        }
        return false;
    }

    pub fn modelPreparationAllowance(self: *const NativeTurn) execution_turn.Allowance {
        return .{
            .bytes = self.run.settings.limits.request_preparation_byte_allowance,
            .items = self.run.settings.limits.request_preparation_item_allowance,
        };
    }
};

const max_catalog_response_bytes = 16 * 1024 * 1024;

fn serviceProviderRequests(run: *Run, reactor: ?*provider.Reactor, workspace: *Workspace, work: ?bool, live: *CatalogWork) void {
    if (work) |catalog| {
        if (catalog) live.advance(.requested);
        startListings(run, reactor, &workspace.listings);
    }
    if (run.shared.usage_asks.take()) startUsageReads(run, reactor, &workspace.listings);
}

noinline fn startListings(run: *Run, reactor: ?*provider.Reactor, works: *listing_slot.ListingArray(ListingWork)) void {
    for (listing_slot.ListingSlot.all) |kind| {
        const work = works.getPtr(kind);
        if (kind == .catalog) continue;
        if (run.settings.providers.listed(kind) == null) continue;
        const active = reactor orelse {
            if (run.settings.providers.listed(kind)) |found| {
                if (run.shared.model_lists.startRefresh(found.name)) |generation|
                    listingFailed(run, kind, generation, error.ListingUnavailable);
            }
            continue;
        };
        if (!(credential_queue.Slot{ .in_flight = active.listings.get(kind) != null, .auth = work.auth }).idle()) continue;
        if (run.settings.providers.listed(kind)) |found| {
            work.generation = run.shared.model_lists.startRefresh(found.name) orelse continue;
        }
        if (active.listing_endpoints.get(kind) == null) {
            listingFailed(run, kind, work.generation, error.ListingUnavailable);
            work.generation = null;
            continue;
        }
        if (slotConnection(run, kind)) |found| if (found.served.credential.leased()) {
            work.auth = .waiting;
            continue;
        };
        startLeasedListing(run, active, kind, work, null);
    }
}

fn slotConnection(run: *Run, kind: listing_slot.ListingSlot) ?providers.Providers.Listed {
    return run.settings.providers.listed(kind) orelse usageRead(run.settings.providers, kind);
}

fn usageRead(served: *const providers.Providers, kind: listing_slot.ListingSlot) ?providers.Providers.Listed {
    const index = kind.connectionIndex() orelse return null;
    if (index >= served.table.len) return null;
    const entry = &served.table.values[index];
    if (entry.credential != .chatgpt_device or entry.list != null) return null;
    var buffer: [providers.Connected.max_url_bytes]u8 = undefined;
    _ = usage_fetch.url(&buffer, entry.formats.url(.responses) orelse return null) orelse return null;
    return .{ .name = served.table.names[index], .served = entry };
}

noinline fn startUsageReads(run: *Run, reactor: ?*provider.Reactor, works: *listing_slot.ListingArray(ListingWork)) void {
    const active = reactor orelse return;
    const now: u64 = @intCast(@max(std.Io.Clock.real.now(run.shared.io).toSeconds(), 0));
    for (listing_slot.ListingSlot.all) |kind| {
        const found = usageRead(run.settings.providers, kind) orelse continue;
        const work = works.getPtr(kind);
        switch (credential_queue.usageRead(.{
            .slot = .{ .in_flight = active.listings.get(kind) != null, .auth = work.auth },
            .endpoint_known = active.listing_endpoints.get(kind) != null,
            .stale = usage_fetch.stale(run.shared.usage.fact(found.name).reading, now),
            .leased = found.served.credential.leased(),
        })) {
            .skip => {},
            .wait_for_lease => work.auth = .waiting,
            .start => startLeasedListing(run, active, kind, work, null),
        }
    }
}

fn startLeasedListing(run: *Run, reactor: *provider.Reactor, kind: listing_slot.ListingSlot, work: *ListingWork, lease: ?*const providers.Lease) void {
    startListing(run, reactor, kind, work, lease, null) catch |err| {
        listingFailed(run, kind, work.generation, err);
        endListing(run, reactor, kind, work);
    };
}

noinline fn startListing(run: *Run, reactor: *provider.Reactor, kind: listing_slot.ListingSlot, work: *ListingWork, lease: ?*const providers.Lease, known: ?store_module.ModelCatalogSource) !void {
    var headers: providers.Headers = .{};
    defer headers.deinit();
    var fields: [1]http.Field = undefined;
    const request_fields: []const http.Field = if (slotConnection(run, kind)) |found| fields: {
        try found.served.listingHeaders(work.url.?, run.settings.providers.ca_file, lease, &run.credentials, &headers);
        work.credential = headers.takeCredential();
        break :fields headers.fields();
    } else fields: {
        if (known) |*saved| if (catalogValidator(work.url.?, saved)) |etag| {
            work.generation = saved.generation;
            fields[0] = http.Field{ .name = "if-none-match", .value = etag };
            break :fields &fields;
        };
        break :fields &.{};
    };
    if (usageRead(run.settings.providers, kind)) |found| {
        work.usage_epoch = reactor.bindOwner(found.name, found.served.credential.routingOwner(lease));
        work.usage_account = provider.AccountEmail.of(if (lease) |held| held.accountEmail() else "");
    }
    const usage_read = usageRead(run.settings.providers, kind) != null;
    const response_limit: usize = if (kind == .catalog) max_catalog_response_bytes else if (usage_read) usage_fetch.max_response_bytes else model_list.max_response_bytes;
    work.response = try pages.mapZeroed(u8, response_limit + @as(usize, if (usage_read) usage_fetch.parse_scratch_bytes else 0));
    try reactor.startListing(kind, &work.fetch, request_fields, work.response.?[0..response_limit]);
}

fn listingFailed(run: *Run, kind: listing_slot.ListingSlot, generation: ?u64, err: anyerror) void {
    if (run.settings.providers.listed(kind)) |found| return run.shared.model_lists.finish(.{ .live = .{ .name = found.name, .generation = generation, .body = err } });
    if (kind != .catalog) return;
    run.shared.model_lists.finish(.{ .catalog = .failed });
    if (err != error.ListingCancelled) catalogUnavailable(err);
}

fn catalogUnavailable(err: anyerror) void {
    stderr.print("rui: models.dev catalog unavailable ({s}); the saved catalog stands\n", .{@errorName(err)});
}

noinline fn finishListing(run: *Run, reactor: *provider.Reactor, kind: listing_slot.ListingSlot, work: *ListingWork) void {
    defer endListing(run, reactor, kind, work);
    const fetch = reactor.finishedListing(kind).?;
    const body = fetch.answer(work.response.?, kind == .catalog) catch |err| return listingFailed(run, kind, work.generation, err);
    if (run.settings.providers.listed(kind)) |found| return run.shared.model_lists.finish(.{ .live = .{ .name = found.name, .generation = work.generation, .body = body } });
    if (usageRead(run.settings.providers, kind)) |found| return recordUsage(run, found.name, work.usage_epoch, work.usage_account, body, work.response.?[usage_fetch.max_response_bytes..][0..usage_fetch.parse_scratch_bytes]);
    unreachable;
}

fn recordUsage(run: *Run, name: @import("connection.zig").Name, epoch: u64, account: provider.AccountEmail, body: []const u8, scratch: *[usage_fetch.parse_scratch_bytes]u8) void {
    const windows = usage_fetch.parse(body, scratch);
    run.shared.usage.nameAccount(name, epoch, account.slice() orelse "");
    const now = std.Io.Clock.real.now(run.shared.io).toSeconds();
    const seen = std.Io.Clock.awake.now(run.shared.io).nanoseconds;
    run.shared.usage.record(.{ .device = .{
        .name = name,
        .epoch = epoch,
        .seen = @intCast(seen),
        .reading = .{ .observed_at = @intCast(@max(now, 0)), .primary = windows.primary, .secondary = windows.secondary },
    } });
}

fn catalogOrigin(url: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(url, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn catalogValidator(url: []const u8, saved: *const store_module.ModelCatalogSource) ?[]const u8 {
    const origin = if (saved.origin) |*value| value.slice() else return null;
    if (!std.mem.eql(u8, origin, &catalogOrigin(url))) return null;
    const etag = if (saved.etag) |*value| value.slice() else return null;
    return if (etag.len == 0) null else etag;
}

const CatalogWork = struct {
    const Phase = enum { idle, requested, fetching, validating, saving };
    phase: Phase = .idle,
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    origin: [64]u8 = undefined,

    fn advance(self: *CatalogWork, next: Phase) void {
        std.debug.assert(switch (self.phase) {
            .idle => next == .requested,
            .requested => next == .fetching,
            .fetching => next == .validating or next == .saving,
            .validating, .saving => false,
        });
        self.phase = next;
    }

    fn start(self: *CatalogWork, native: *NativeTurn, unit: *store_module.LaneUnit) !bool {
        if (unit.lane.index != 0) return false;
        const work = native.workspace.listings.getPtr(.catalog);
        switch (self.phase) {
            .idle, .validating, .saving => return false,
            .requested => {
                if (native.reactor == null or native.reactor.?.listing_endpoints.get(.catalog) == null) {
                    native.run.shared.model_lists.finish(.{ .catalog = .failed });
                    self.* = .{};
                    return true;
                }
                return unit.submit(.catalog_source);
            },
            .fetching => {
                const fetch = native.reactor.?.finishedListing(.catalog) orelse return false;
                self.save(unit, work, fetch) catch |err| self.fail(native, err);
                return true;
            },
        }
    }

    fn save(self: *CatalogWork, unit: *store_module.LaneUnit, work: *ListingWork, fetch: *const provider.ListingFetch) !void {
        const body = try fetch.answer(work.response.?, true);
        if (fetch.stream.status().? == 304) {
            self.advance(.validating);
            _ = try unit.submit(.catalog_source);
            return;
        }
        const entries = try models_dev.parse(self.arena.allocator(), body);
        self.origin = catalogOrigin(work.url.?);
        self.advance(.saving);
        _ = try unit.submit(.{ .catalog_save = .{ .entries = entries, .etag = if (work.fetch.etag) |*etag| etag.slice() else null, .origin = &self.origin } });
    }

    fn source(self: *CatalogWork, native: *NativeTurn, answer: anyerror!?store_module.ModelCatalogSource, draining: bool) !void {
        const saved = try answer;
        const work = native.workspace.listings.getPtr(.catalog);
        if (self.phase == .validating) {
            try checkCatalogGeneration(work, saved);
            return self.finish(native);
        }
        if (draining) return error.ListingCancelled;
        try startListing(native.run, native.reactor.?, .catalog, work, null, saved);
        self.advance(.fetching);
    }

    fn finish(self: *CatalogWork, native: *NativeTurn) void {
        native.run.shared.model_lists.finish(.{ .catalog = .validated });
        self.close(native);
    }

    fn fail(self: *CatalogWork, native: *NativeTurn, err: anyerror) void {
        listingFailed(native.run, .catalog, null, err);
        self.close(native);
    }

    fn close(self: *CatalogWork, native: *NativeTurn) void {
        endListing(native.run, native.reactor.?, .catalog, native.workspace.listings.getPtr(.catalog));
        self.arena.deinit();
        self.* = .{};
    }
};

fn checkCatalogGeneration(work: *ListingWork, current: ?store_module.ModelCatalogSource) !void {
    const generation = work.generation orelse return error.UnexpectedNotModified;
    const saved = current orelse return error.UnexpectedNotModified;
    if (saved.generation != generation or catalogValidator(work.url.?, &saved) == null) return error.UnexpectedNotModified;
}

noinline fn saveCatalogAnswer(store: *store_module.Store, work: *ListingWork, status: u16, body: []const u8) !void {
    if (status == 304) return checkCatalogGeneration(work, try store.readModelCatalogSource());
    std.debug.assert(status == 200);
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const entries = try models_dev.parse(arena.allocator(), body);
    pages.unmapZeroed(work.response.?);
    work.response = null;
    try store.saveModelFacts(entries, if (work.fetch.etag) |*etag| etag.slice() else null, &catalogOrigin(work.url.?));
}

fn endListing(run: *Run, reactor: *provider.Reactor, kind: listing_slot.ListingSlot, work: *ListingWork) void {
    reactor.endListing(kind);
    work.auth = .none;
    work.generation = null;
    if (work.credential) |shared| run.credentials.release(shared);
    work.credential = null;
    if (work.response) |response| pages.unmapZeroed(response);
    work.response = null;
}

const callAdvanceBashPreparation = advanceBashPreparation;
const callAdvanceDurableLaunches = advanceDurableLaunches;
const callAdvanceRetainedCleanup = advanceRetainedCleanup;

const HeapRelease = struct {
    releases: u32 = 0,
    worked: bool = false,

    fn due(self: *HeapRelease, slots: *const Slots, listing_pending: bool, indexing: bool) bool {
        if (indexing or listing_pending or !self.worked or slots.status().occupied != 0) return false;
        self.worked = false;
        return true;
    }
};

fn completeTransferNow(run: *Run, workspace: *Workspace, slot: *ExecutionSlot, completion: provider.Completion) void {
    var pending: ?SettleEntry = null;
    completeTransfer(run, workspace, slot, completion, &pending);
    if (pending) |*entry| {
        const item = settleItemOf(run, workspace, entry);
        const result = settleSuccess(run.shared.store, item);
        finishSettled(run, workspace, entry, result);
    }
}

fn settleSuccess(store: *store_module.Store, item: store_module.Store.SettleItem) store_module.BashAdmissions.Answer {
    if (item.bash) |offer| return store.settleModelSuccessForBash(item.binding, item.output, item.faults, offer.capacity, offer.timeout_ms, offer.out, offer.head);
    try store.settleModelSuccess(item.binding, item.output, item.faults);
    return null;
}

fn entryOf(slot: *const ExecutionSlot) []const Slots.Entry {
    comptime std.debug.assert(@import("builtin").is_test);
    const entry: *const Slots.Entry = @alignCast(@fieldParentPtr("slot", slot));
    return entry[0..1];
}

test "call state covers every token custody hands out as both grow, after a partly failed growth too" {
    var custody = try execution.CustodyPool.growing(2 * execution.CustodyPool.growth_step + 1);
    defer custody.deinit();
    var run: Run = .{ .shared = undefined, .settings = .{}, .execution = undefined, .slots = .{ .pool = &custody } };
    const names = [_]connection.Name{connection.Name.parse("work").?};
    const calls = custody.capacity();
    _ = try run.slots.reserve();
    defer run.slots.deinit();
    run.history_memos = try .reserve(calls, "");
    defer run.history_memos.deinit(std.testing.io);
    try run.turn_states.init(&names, null, calls);
    defer run.turn_states.deinit();
    _ = try run.slots.grow();
    const first_slot = run.slots.at(0);
    for (0..calls) |_| {
        try std.testing.expect(coverNextCall(&run));
        try std.testing.expectEqual(first_slot, run.slots.at(0));
        const grown = custody.grown();
        for ([_]usize{ run.slots.status().len, run.history_memos.entries().len, run.turn_states.get(names[0]).entries().len }) |len| {
            try std.testing.expectEqual(grown, len);
        }
        const token = custody.reserve().?;
        try std.testing.expect(run.slots.at(token.index).* == .free);
    }
    try std.testing.expect(coverNextCall(&run));
    try std.testing.expectEqual(custody.capacity(), run.history_memos.entries().len);
    try std.testing.expect(custody.capacity() > execution.CustodyPool.growth_step);
    for (run.history_memos.entries()) |entry| try std.testing.expectEqual(model_adapter.HistoryMemos.Place.free, entry.place);
}

test "heap release is due once per return to all slots free" {
    var entries: [2]Slots.Entry = undefined;
    var slots: Slots = .{ .pool = undefined, .table = Slots.testSlots(&entries, &.{}) };
    var release: HeapRelease = .{};
    try std.testing.expect(!release.due(&slots, false, false));
    release.worked = true;
    slots.table.set(slots.at(0), .{ .provider = .{ .owner = .{} } });
    for (0..3) |_| {
        try std.testing.expect(!release.due(&slots, false, false));
        release.worked = true;
    }
    slots.table.set(slots.at(0), .free);
    try std.testing.expect(release.due(&slots, false, false));
    try std.testing.expect(!release.due(&slots, false, false));
    try std.testing.expect(!release.due(&slots, false, false));
    release.worked = true;
    try std.testing.expect(!release.due(&slots, true, false));
    try std.testing.expect(!release.due(&slots, false, true));
    try std.testing.expect(release.due(&slots, false, false));
    try std.testing.expect(!release.due(&slots, false, false));
}

fn serviceRelist(run: *Run) bool {
    const owner = run.execution.relist orelse return false;
    var failure: ?anyerror = null;
    const progress = owner.service(run.shared.store, server_host.nowNs(run.shared.io) / std.time.ns_per_ms, &failure);
    if (failure) |err| run.storeFailure("MCP tool set publication", err);
    return progress;
}

fn awaitDispatchWake(run: *Run, timeout_ms: u32) void {
    run.shared.lifecycle.awaitDispatchWake(timeout_ms, &.{});
}

fn serviceSignIns(run: *Run, can_start: bool) bool {
    const worker = run.sign_in_worker orelse return false;
    var progress = false;
    if (worker.takeMcp()) |done| {
        run.settings.mcp_servers.refreshEnded(done.server, done.ended);
        progress = true;
    }
    return (can_start and worker.requestMcp(run.settings.mcp_servers)) or progress;
}

fn transportWaitMs(slots: *const Slots) u32 {
    return if (slots.status().has_bash) 25 else 100;
}

test "a refused MCP sign-in is refreshed on the auth worker and the next request carries the new token" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const auth_file = @import("mcp/auth_file.zig");
    const auth_record = @import("mcp/auth_record.zig");
    const Script = @import("mcp/test_server.zig");
    const poll = @import("test_poll");
    const answer = Script.jsonReply("{\"access_token\":\"access.two\",\"token_type\":\"Bearer\",\"expires_in\":600}");
    const again = [_][]const u8{answer};
    var token_server: Script = .{ .reply = answer, .more = &again };
    try token_server.start();
    defer token_server.stop();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(io, "mcp", .{ .permissions = .fromMode(0o700) });
    private.close(io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var directory: [std.Io.Dir.max_path_bytes]u8 = undefined;

    var transport: @import("mcp/Transport.zig") = undefined;
    try transport.init(gpa, io, .{});
    defer transport.deinit();
    var servers = [_]server_mcp_settings.Server{try .testingHttp(&transport, "docs", "https://mcp.example.test/mcp", "", 1_000)};
    const scratch = try gpa.create(auth_file.Scratch);
    defer gpa.destroy(scratch);
    var signed: server_mcp_settings.Server.SignedIn = .{ .state = undefined, .scratch = scratch, .io = io };
    try signed.state.init(try std.fmt.bufPrint(&directory, "{s}/mcp", .{root[0..root_len]}), "https://mcp.example.test/mcp");
    defer signed.state.deinit();
    servers[0].transport.http.sign_in = &signed;

    var endpoint: [64]u8 = undefined;
    var record = try auth_record.testing("access.one", "refresh-one", 0, try std.fmt.bufPrint(&endpoint, "http://127.0.0.1:{d}/token", .{token_server.port}));
    _ = try auth_file.signIn(signed.state.path.slice(), scratch, &record);
    const first = servers[0].httpTarget().?.ready;
    first.auth.?.report();
    try std.testing.expectEqual(server_mcp_settings.Server.HttpTarget.hold, servers[0].httpTarget().?);

    var worker: AuthWorker = .{ .io = io };
    var run: Run = undefined;
    run.sign_in_worker = &worker;
    run.settings.mcp_servers = .{ .servers = &servers, .scratch = scratch };
    var waiting = signed;
    defer waiting.state.deinit();
    var other = servers;
    other[0].transport.http.sign_in = &waiting;
    try std.testing.expect(!serviceSignIns(&run, false));
    try std.testing.expect(serviceSignIns(&run, true));
    try std.testing.expect(!worker.requestMcp(.{ .servers = &other }));
    try std.testing.expectEqual(first.auth.?.generation, waiting.state.takeRefresh());
    const thread = try std.Thread.spawn(.{}, AuthWorker.run, .{&worker});
    defer worker.stop(thread);
    const Drive = struct {
        run: *Run,
        fn step(self: *@This()) !bool {
            _ = serviceSignIns(self.run, true);
            const target = self.run.settings.mcp_servers.servers[0].httpTarget().?;
            return target == .ready and std.mem.eql(u8, target.ready.bearer_token, "access.two");
        }
    };
    var drive: Drive = .{ .run = &run };
    try poll.waitUntil(io, poll.after(io, .fromSeconds(10)), &drive, Drive.step);
    try std.testing.expect(std.mem.indexOf(u8, token_server.seen[0..token_server.seen_len], "refresh_token=refresh-one") != null);
}

test "model settlement offers Bash only for one call with credit, a free Bash lane and launch permission" {
    var lifecycle: server_host.Lifecycle = .{ .io = std.testing.io, .lease = undefined };
    var probes: server_host.Probes = .{};
    var records: [2]execution.CustodyRecord = @splat(.{});
    var custody = execution.CustodyPool.initialize(&records);
    var entries: [store_module.cohort_max + 1]Slots.Entry = undefined;
    var run: Run = .{ .shared = undefined, .settings = .{}, .execution = undefined, .slots = .{ .pool = &custody, .table = Slots.testSlots(&entries, &.{}) } };
    run.shared.lifecycle = &lifecycle;
    run.shared.probes = &probes;
    const provider_token = custody.reserve().?;
    defer custody.releaseUnused(provider_token) catch unreachable;
    try std.testing.expect(run.settlementBashCapacity(0) == .bash_not_single);
    try std.testing.expect(run.settlementBashCapacity(2) == .bash_not_single);
    try std.testing.expect(run.settlementBashCapacity(1).offer.free_credit == .one);
    const token = custody.reserve().?;
    try std.testing.expect(run.settlementBashCapacity(1) == .bash_no_credit);
    try custody.releaseUnused(token);
    for (1..store_module.cohort_max) |lane| run.slots.table.set(run.slots.at(lane), .{ .bash_preparing = undefined });
    try std.testing.expect(run.settlementBashCapacity(1).offer.bash_open);
    run.slots.table.set(run.slots.at(store_module.cohort_max), .{ .bash_preparing = undefined });
    try std.testing.expect(run.settlementBashCapacity(1) == .bash_preparation_busy);
    for (1..store_module.cohort_max + 1) |lane| run.slots.table.set(run.slots.at(lane), .free);
    probes.hooks.failures.insert(.attempt_before_commit);
    try std.testing.expect(run.settlementBashCapacity(1) == .bash_fault);
    probes.hooks.failures.remove(.attempt_before_commit);
    try std.testing.expect(run.settlementBashCapacity(1) == .offer);
    _ = lifecycle.advance(.fenced);
    try std.testing.expect(run.settlementBashCapacity(1) == .bash_launch_closed);
}

test "transport waits at the idle cadence unless Bash runs" {
    var entries: [2]Slots.Entry = undefined;
    var slots: Slots = .{ .pool = undefined, .table = Slots.testSlots(&entries, &.{}) };
    try std.testing.expectEqual(@as(u32, 100), transportWaitMs(&slots));
    slots.table.set(slots.at(0), .{ .provider = .{ .owner = .{} } });
    try std.testing.expectEqual(@as(u32, 100), transportWaitMs(&slots));
    slots.table.set(slots.at(1), .{ .bash_preparing = undefined });
    try std.testing.expectEqual(@as(u32, 25), transportWaitMs(&slots));
}

test "a waiting model call's records fit half the per-agent memory budget" {
    const records = @sizeOf(execution.CustodyRecord) + @sizeOf(Slots.Entry) + @sizeOf(model_adapter.HistoryMemos.Entry) +
        @sizeOf(turn_states_module.TurnStates.Entry);
    try std.testing.expect(records <= memory_budget.per_agent / 2);
}

test "zeroed pages are free slots and empty Turn and history memo entries" {
    const slots = try mapZeroed(Slots.Entry, 3);
    defer unmapZeroed(slots);
    const table: Slots = .{ .pool = undefined, .table = .of(slots) };
    try std.testing.expectEqual(@as(usize, 0), table.status().occupied);
    try std.testing.expect(@sizeOf(turn_states_module.TurnStates.Entry) < 64);
    const entries = try mapZeroed(turn_states_module.TurnStates.Entry, 2);
    defer unmapZeroed(entries);
    for (entries) |entry| {
        try std.testing.expectEqual(@as(?turn_states_module.TurnStates.Held, null), entry.held);
    }
    var states: turn_states_module.TurnStates = .of(entries);
    defer states.deinit();
    try std.testing.expectEqualStrings("", states.replay(7, @splat(1)).value);
    const memos = try mapZeroed(model_adapter.HistoryMemos.Entry, 2);
    defer unmapZeroed(memos);
    for (memos) |entry| {
        try std.testing.expect(entry.memo == null);
        try std.testing.expectEqual(@as(u64, 0), entry.file_bytes);
        try std.testing.expectEqual(model_adapter.HistoryMemos.Place.free, entry.place);
    }
    try std.testing.expectEqual(@as(usize, 0), (try mapZeroed(ExecutionSlot, 0)).len);
}

fn activeOperationContains(context: *const anyopaque, operation_id: u64) bool {
    const active: *const NativeTurn = @ptrCast(@alignCast(context));
    return active.run.slots.find(.{ .operation = operation_id }) != null;
}

fn activeActionContains(context: *const anyopaque, action_id: u64) bool {
    const active: *const NativeTurn = @ptrCast(@alignCast(context));
    for (active.run.homes) |link| {
        if (link.local.contains(action_id) or link.mcp.contains(action_id)) return true;
    }
    return active.hosted.contains(action_id) or active.run.slots.find(.{ .action = action_id }) != null;
}

fn bashScratch(run: *Run) bash.Scratch {
    return .{
        .io = run.shared.io,
        .path = run.shared.lease.paths.scratch.slice(),
        .budget = run.shared.retention.sharedBudget().narrowed(run.settings.limits.bash_scratch_limit_bytes),
    };
}

fn advanceBash(run: *Run, workspace: *Workspace, now: std.Io.Clock.Timestamp) bool {
    var made_progress = takeBashGroupAnswers(run);
    var checks: BashGroupChecks = .{};
    var walk = run.slots.each(.bash);
    while (walk.next()) |slot| made_progress = serviceBashGathering(run, slot, workspace, &checks) or made_progress;
    made_progress = serviceDueBash(run, workspace, now, &checks) or made_progress;
    var buffer: [256]u32 = undefined;
    const ready: ?[]u32 = if (run.bash_ready) |set| set.take(&buffer) else &.{};
    if (ready) |tokens| {
        std.mem.sortUnstable(u32, tokens, {}, std.sort.asc(u32));
        var last: ?u32 = null;
        for (tokens) |token| {
            if (last == token) continue;
            last = token;
            const slot = run.slots.find(.{ .quiet = token }) orelse continue;
            if (slot.bash.execution.due(now)) continue;
            made_progress = serviceBashGathering(run, slot, workspace, &checks) or made_progress;
        }
    } else {
        var quiet_walk = run.slots.each(.bash_quiet);
        while (quiet_walk.next()) |slot| {
            if (slot.bash.execution.due(now)) continue;
            made_progress = serviceBashGathering(run, slot, workspace, &checks) or made_progress;
        }
    }
    return checks.answer(run) or made_progress;
}

fn serviceDueBash(run: *Run, workspace: *Workspace, now: std.Io.Clock.Timestamp, checks: *BashGroupChecks) bool {
    var walk = run.slots.dueBash(now) orelse return false;
    var made_progress = false;
    while (walk.next()) |slot| made_progress = serviceBashGathering(run, slot, workspace, checks) or made_progress;
    return made_progress;
}

fn startBashGroupScan(run: *Run, wake: DispatchWake.Sender) ?std.Thread {
    const scanner = run.shared.allocator.create(bash_group_scan.Scanner) catch return null;
    scanner.* = .{ .io = run.shared.io, .wake = wake };
    const thread = signal_stack.spawn(.{}, bash_group_scan.Scanner.run, .{scanner}) catch {
        run.shared.allocator.destroy(scanner);
        return null;
    };
    run.bash_groups = scanner;
    return thread;
}

fn takeBashGroupAnswers(run: *Run) bool {
    const scanner = run.bash_groups orelse return false;
    var into: [bash_group_scan.capacity]bash_group_scan.Answer = undefined;
    var made_progress = false;
    for (scanner.take(&into)) |answer| {
        const slot = run.slots.at(answer.token);
        if (slot.* != .bash) continue;
        const awaited = slot.bash.execution.awaitedGroupCheck() orelse continue;
        if (!std.meta.eql(awaited, answer.check)) continue;
        made_progress = run.slots.changeBash(slot, bash.Execution.answerGroupCheck, .{ answer.alone, std.Io.Clock.Timestamp.now(run.shared.io, .awake) }) or made_progress;
    }
    return made_progress;
}

fn serviceBashGathering(run: *Run, slot: *ExecutionSlot, workspace: *Workspace, checks: *BashGroupChecks) bool {
    var made_progress = serviceBash(run, slot, workspace);
    if (slot.* != .bash) return made_progress;
    const check = slot.bash.execution.owedGroupCheck() orelse return made_progress;
    if (run.bash_groups) |scanner| if (scanner.ask(@intCast(run.slots.indexOf(slot)), check)) {
        run.slots.changeBash(slot, bash.Execution.askedGroupCheck, .{});
        return made_progress;
    };
    if (checks.len == checks.checks.len) made_progress = checks.answer(run) or made_progress;
    checks.add(slot, check);
    return made_progress;
}

const BashGroupChecks = struct {
    checks: [bash.group_check_batch]bash.GroupCheck = undefined,
    owners: [bash.group_check_batch]*ExecutionSlot = undefined,
    len: usize = 0,

    fn add(self: *BashGroupChecks, slot: *ExecutionSlot, check: bash.GroupCheck) void {
        self.checks[self.len] = check;
        self.owners[self.len] = slot;
        self.len += 1;
    }

    fn answer(self: *BashGroupChecks, run: *Run) bool {
        defer self.len = 0;
        if (self.len == 0) return false;
        var alone: [bash.group_check_batch]bool = undefined;
        bash.groupsAlone(self.checks[0..self.len], alone[0..self.len]);
        const answered = std.Io.Clock.Timestamp.now(run.shared.io, .awake);
        var made_progress = false;
        for (self.owners[0..self.len], alone[0..self.len]) |owner, is_alone| {
            made_progress = run.slots.changeBash(owner, bash.Execution.answerGroupCheck, .{ is_alone, answered }) or made_progress;
        }
        return made_progress;
    }
};

fn serviceBash(run: *Run, slot: *ExecutionSlot, workspace: *Workspace) bool {
    var made_progress = false;
    switch (slot.*) {
        .bash => |*active| {
            if (active.completed != null) return false;
            if (comptime test_pause.enabled) {
                if (active.gate == .holding_exit) {
                    if (actionHeld(run, .action_bash_exit_observed, active.attempt.binding)) return false;
                    active.gate = .unpassed;
                }
            }
            const service = run.slots.changeBash(slot, bash.Execution.service, .{ bashScratch(run), @as([]u8, &workspace.bash_window) });
            made_progress = made_progress or service.made_progress;
            if (service.cleanup) |cutoff| {
                @import("stderr.zig").diagnostic("rui: Bash cleanup unconfirmed action={d} original_pid={d} original_pgid={d} reason={t} phase={t} signal_failed={}\n", .{
                    active.attempt.binding.action_id, cutoff.spawn_pgid, cutoff.spawn_pgid, cutoff.reason, cutoff.phase, cutoff.signal_failed,
                });
            }
            if (service.timeout_action) |action| {
                run.shared.probes.traceActionDeadline("bash_deadline_serviced", action.deadline_ns, action.signal_failed, active.attempt.binding);
            }
            run.shared.probes.traceBashExit(service.leader_observed, active.attempt.binding);
            if (comptime test_pause.enabled) {
                if (service.leader_observed == .open_pipes and actionHeld(run, .action_bash_exit_observed, active.attempt.binding)) {
                    active.gate = .holding_exit;
                    return true;
                }
            }
            if (service.fault) |err| {
                made_progress = failBash(run, slot, "Bash process service", err) or made_progress;
            }
            if (active.delivery == .open and service.retired) {
                if (run.homes.len != 0) {
                    if (comptime test_pause.enabled) {
                        if (holdBashResult(run, active)) return made_progress;
                    }
                    const binding = active.attempt.binding;
                    const home = run.homeOf(&binding.session);
                    active.completed = .{ .slot = active.attempt.token.index };
                    home.ready.append(&active.completed.?.node);
                } else completeBash(run, slot);
                made_progress = true;
            }
            if (active.delivery == .closed and service.retired) {
                if (comptime test_pause.enabled) {
                    if (active.gate == .holding_result) {
                        if (actionHeld(run, .action_result_committed, active.attempt.binding)) return made_progress;
                        active.gate = .result_passed;
                    }
                }
                const closed = &active.delivery.closed;
                const now = std.Io.Clock.Timestamp.now(run.shared.io, .awake);
                if (now.raw.nanoseconds >= closed.reclaim_at.raw.nanoseconds) {
                    made_progress = reclaimBash(run, slot, now) or made_progress;
                }
            }
        },
        else => {},
    }
    return made_progress;
}

noinline fn offlineCoreAdmission(run: *Run, capacity: DispatchCapacity, attempts: action_attempt.Parts, hosted: *HostedActions) execution_turn.Admission {
    if (!coverNextCall(run)) return .retry_later;
    const work = (run.shared.store.nextCoreWork(capacity) catch |err| {
        run.storeFailure("core tool selection", err);
        return .retry_later;
    }) orelse return .no_work;
    return switch (work) {
        inline .mcp, .read_image, .github_pr_watch, .timer => |call, kind| hosted.admit(kind, call, attempts, toolResults(run), run.settings.mcp_servers, run.settings.mcp_management),
        .auto_deny => |decision| runMessageDecline(run, decision.action_id, decision.session.slice()),
        .unavailable_arguments => |call| runUnavailableArguments(run, call),
        .action => |*input| switch (input.tool) {
            .find_tools => runFindTools(run, input),
            .message_agent => runMessageAgent(run, input),
            .stop_action => runStopAction(run, input),
            .read_transcript => runCoreRead(run, input, run.shared.store, read_transcript),
            .search_sessions => runCoreRead(run, input, run.shared.store, search_sessions),
            .list_mcp_servers, .configure_mcp_server => hosted.admit(.action, input, attempts, toolResults(run), run.settings.mcp_servers, run.settings.mcp_management),
            .list_models => runCoreRead(run, input, run, ListModels),
            .curr_time => runCoreRead(run, input, run, CurrentTime),
            .start_agent => runStartAgent(run, input),
            .skill => runSkill(run, input),
        },
    };
}

noinline fn runUnavailableArguments(run: *Run, call: store_module.ReadyAction) execution_turn.Admission {
    run.shared.store.resolveAction(call, .spawn_failed, store_module.unavailable_arguments_text, run.shared.probes.storeFaults(.action_result)) catch |err| {
        run.storeFailure("unavailable call arguments", err);
        return .retry_later;
    };
    return .admitted;
}

fn messageDecline(action_id: u64, session: []const u8) protocol.PermissionDecisionCommand {
    var command: protocol.PermissionDecisionCommand = .{ .action_id = action_id, .decision = .deny };
    command.session.set(session) catch unreachable;
    const key = std.fmt.bufPrint(&command.key.bytes, "rui.core/message-decline/{d}", .{action_id}) catch unreachable;
    command.key.len = key.len;
    return command;
}

noinline fn runMessageDecline(run: *Run, action_id: u64, session: []const u8) execution_turn.Admission {
    const command = messageDecline(action_id, session);
    switch (run.shared.store.declineForMessage(&command, run.shared.probes.storeFaults(.action_result))) {
        .accepted, .rejected, .conflict => return .admitted,
        .session_damaged => {
            run.shared.store.leaveDamaged(session[0..@sizeOf(change_ring.Id)].*, "Message approval decline") catch |err|
                run.storeFailure("Message approval decline", err);
            return .retry_later;
        },
        .infrastructure_failure => {
            run.storeFailure("Message approval decline", error.CanonicalStoreFailure);
            return .retry_later;
        },
    }
}

fn bindMail(arena: std.mem.Allocator, store: *store_module.Store, target: []const u8, binding: store_module.Store.MailBinding) !?store_module.MessageCapture {
    return session_skills.bindTo(arena, store.io, store, target, switch (binding) {
        .workspace_only => .{ .bytes = "" },
        .stored => |reference| .{ .stored = .{ .store = store, .session = target, .reference = reference } },
    });
}

noinline fn runMessageAgent(run: *Run, input: *const store_module.CoreActionInput) execution_turn.Admission {
    var arena: std.heap.ArenaAllocator = .init(run.shared.allocator);
    defer arena.deinit();
    const store = run.shared.store;
    const message = store.decodeAgentMessage(arena.allocator(), input.session.slice(), input.arguments) catch |err| {
        if (err != error.OutOfMemory) run.storeFailure("core tool input", err);
        return .retry_later;
    };
    _ = store.postAgentMessage(input.binding, message.id.slice(), message.text, run.shared.probes.storeFaults(.action_result)) catch |err| switch (err) {
        error.StaleActionAttemptBinding => return .admitted,
        else => {
            run.storeFailure("core tool command", err);
            return .retry_later;
        },
    };
    return .admitted;
}

noinline fn runFindTools(run: *Run, input: *const store_module.CoreActionInput) execution_turn.Admission {
    var arena: std.heap.ArenaAllocator = .init(run.shared.allocator);
    defer arena.deinit();
    const call = find_tools.read(run.shared.store, arena.allocator(), input) catch |err| switch (err) {
        error.OutOfMemory => return .retry_later,
        else => {
            run.storeFailure("find_tools core command", err);
            return .retry_later;
        },
    };
    const report: ?[]const u8 = if (call.reloads()) findToolsReload(run, arena.allocator()) catch return .retry_later else null;
    find_tools.settle(run.shared.store, input, &call, report, arena.allocator(), run.shared.probes.storeFaults(.action_result)) catch |err| switch (err) {
        error.OutOfMemory => return .retry_later,
        error.StaleActionAttemptBinding => return .admitted,
        else => {
            run.storeFailure("find_tools core command", err);
            return .retry_later;
        },
    };
    return .admitted;
}

fn findToolsReload(run: *Run, arena: std.mem.Allocator) ![]const u8 {
    const asked = try run.execution.askMcpLists(arena, null);
    defer arena.free(asked);
    var out: std.Io.Writer.Allocating = .init(arena);
    try find_tools.writeReload(&out.writer, asked);
    return out.written();
}

noinline fn runCoreRead(run: *Run, input: *const store_module.CoreActionInput, context: anytype, comptime reader: type) execution_turn.Admission {
    var arena: std.heap.ArenaAllocator = .init(run.shared.allocator);
    defer arena.deinit();
    const faults = run.shared.probes.storeFaults(.action_result);
    reader.run(context, arena.allocator(), input, faults) catch |err| switch (err) {
        error.OutOfMemory => return .retry_later,
        error.StaleActionAttemptBinding => return .admitted,
        else => {
            run.storeFailure(@tagName(input.tool), err);
            return .retry_later;
        },
    };
    return .admitted;
}

const CurrentTime = struct {
    const refusal = "Expected an empty object.";

    fn valid(arena: std.mem.Allocator, bytes: []const u8) !bool {
        _ = std.json.parseFromSliceLeaky(struct {}, arena, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        return true;
    }

    fn run(state: *Run, arena: std.mem.Allocator, input: *const store_module.CoreActionInput, faults: store_module.Faults) !void {
        const storage = state.shared.store;
        if (input.arguments.reference.length > 256) return invalid(storage, input, faults);
        const args = try arena.alloc(u8, @intCast(input.arguments.reference.length));
        try storage.readCoreArguments(input, args);
        if (!try valid(arena, args)) return invalid(storage, input, faults);
        var buf: [64]u8 = undefined;
        const now = std.Io.Clock.real.now(state.shared.io).toSeconds();
        const result = @import("codecs/responses_clock.zig").answer(now, &buf);
        _ = try storage.succeedCoreCall(input.binding, result, faults);
    }

    fn invalid(storage: *store_module.Store, input: *const store_module.CoreActionInput, faults: store_module.Faults) !void {
        _ = try storage.failCoreCall(input.binding, refusal, faults);
    }
};

const ListModels = struct {
    const refusal = "Use an optional connection name or model ID, and an optional boolean refresh.";

    fn run(run_state: *Run, arena: std.mem.Allocator, input: *const store_module.CoreActionInput, faults: store_module.Faults) !void {
        const store = run_state.shared.store;
        const request = (try read(store, arena, input)) orelse {
            _ = try store.failCoreCall(input.binding, refusal, faults);
            return;
        };
        const snapshot = try snapshotFor(run_state, arena, input, request);
        const facts = try store.readModelCatalog(arena, try snapshot.selection(arena));
        _ = try store.succeedCoreCall(input.binding, try render(run_state, arena, snapshot, facts), faults);
    }

    fn snapshotFor(run_state: *Run, arena: std.mem.Allocator, input: *const store_module.CoreActionInput, request: Request) !ModelLists.Snapshot {
        const query: ModelLists.Query = if (request.model) |id| .{ .model = id } else .{ .connection = request.connection orelse input.calling_connection };
        const lists = run_state.shared.model_lists;
        const receipt = lists.request(if (request.refresh) .{ .manual = switch (query) {
            .connection => |name| name,
            .model => null,
        } } else .use);
        if (receipt.wake) run_state.shared.lifecycle.wakeDispatch();
        return lists.capture(arena, .{ .discovery = query });
    }

    fn render(run_state: *Run, arena: std.mem.Allocator, snapshot: ModelLists.Snapshot, facts: []const @import("model_catalog.zig").Entry) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("{");
        _ = try snapshot.write(&out.writer, facts, run_state.shared.usage);
        try out.writer.writeAll(",\"presets\":[");
        for (run_state.settings.presets, 0..) |preset, index| {
            if (index != 0) try out.writer.writeByte(',');
            try std.json.Stringify.encodeJsonString(preset.name, .{}, &out.writer);
        }
        try out.writer.writeAll("]}");
        return out.written();
    }

    const Request = struct {
        connection: ?connection.Name = null,
        model: ?[]const u8 = null,
        refresh: bool = false,
    };

    fn read(store: *store_module.Store, arena: std.mem.Allocator, input: *const store_module.CoreActionInput) !?Request {
        if (input.arguments.reference.length > 4096) return null;
        const bytes = try arena.alloc(u8, @intCast(input.arguments.reference.length));
        try store.readCoreArguments(input, bytes);
        return parse(arena, bytes);
    }

    fn parse(arena: std.mem.Allocator, bytes: []const u8) !?Request {
        const Parsed = struct { connection: ?[]const u8 = null, model: ?[]const u8 = null, refresh: bool = false };
        const parsed = std.json.parseFromSliceLeaky(Parsed, arena, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        if (parsed.connection != null and parsed.model != null) return null;
        if (parsed.model) |id| if (!@import("model_capability.zig").validModelSyntax(id)) return null;
        return .{
            .connection = if (parsed.connection) |name| connection.Name.parse(name) orelse return null else null,
            .model = parsed.model,
            .refresh = parsed.refresh,
        };
    }
};

noinline fn runStopAction(run: *Run, input: *const store_module.CoreActionInput) execution_turn.Admission {
    var arena: std.heap.ArenaAllocator = .init(run.shared.allocator);
    defer arena.deinit();
    @import("stop_action_tool.zig").run(run.shared.store, arena.allocator(), input, run.shared.probes.storeFaults(.action_result)) catch |err| switch (err) {
        error.OutOfMemory => return .retry_later,
        error.StaleActionAttemptBinding => return .admitted,
        else => {
            run.storeFailure("stop_action core command", err);
            return .retry_later;
        },
    };
    return .admitted;
}

noinline fn runSkill(run: *Run, input: *const store_module.CoreActionInput) execution_turn.Admission {
    var memory: std.heap.ArenaAllocator = .init(run.shared.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var request: protocol.SkillRequest = .{};
    const check: tools.core_tools.StartAgentCheck = if (input.arguments.reference.length > tools.core_tools.skill_max_argument_bytes)
        .{ .rejected = "the arguments take more than 4096 bytes" }
    else checked: {
        const bytes = arena.alloc(u8, @intCast(input.arguments.reference.length)) catch return .retry_later;
        run.shared.store.readCoreArguments(input, bytes) catch |err| {
            run.storeFailure("skill core input", err);
            return .retry_later;
        };
        break :checked tools.core_tools.checkSkill(arena, bytes, &request) catch return .retry_later;
    };
    const captured: store_module.CapturedSkill = if (check == .rejected)
        .{ .failed = .{ .code = .skills_unavailable, .bytes = check.rejected } }
    else
        session_skills.capture(arena, run.shared.allocator, run.shared.io, run.shared.store, input.session.slice(), &request, run.settings.bash_facts.home) catch |err| {
            if (err != error.OutOfMemory) run.storeFailure("skill capture", err);
            return .retry_later;
        };
    _ = run.shared.store.settleSkillTool(input.binding, arena, &captured, run.shared.probes.storeFaults(.action_result)) catch |err| switch (err) {
        error.StaleActionAttemptBinding => return .admitted,
        error.OutOfMemory => return .retry_later,
        else => {
            run.storeFailure("skill core settlement", err);
            return .retry_later;
        },
    };
    return .admitted;
}

noinline fn runStartAgent(run: *Run, input: *const store_module.CoreActionInput) execution_turn.Admission {
    var arena_state: std.heap.ArenaAllocator = .init(run.shared.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const start = arena.create(tools.core_tools.StartAgent) catch return .retry_later;
    const check: tools.core_tools.StartAgentCheck = if (input.arguments.reference.length > tools.core_tools.start_agent_max_argument_bytes)
        .{ .rejected = std.fmt.comptimePrint("the arguments take more than {d} bytes", .{tools.core_tools.start_agent_max_argument_bytes}) }
    else check: {
        const bytes = arena.alloc(u8, @intCast(input.arguments.reference.length)) catch return .retry_later;
        run.shared.store.readCoreArguments(input, bytes) catch |err| {
            run.storeFailure("core tool input", err);
            return .retry_later;
        };
        break :check tools.core_tools.checkStartAgentWithPresets(arena, bytes, run.settings.presets, start) catch return .retry_later;
    };
    switch (check) {
        .accepted => {},
        .rejected => |reason| return failStartAgent(run, input, arena, reason),
    }
    start.inheritCallingRoute(input.calling_model.slice(), input.calling_connection) catch return .retry_later;
    const model = start.configuration.model.value.slice();
    const configured = if (start.configuration.provider.state == .value)
        connection.Name.parse(start.configuration.provider.value.slice()).?
    else
        null;
    var buffer: [connection.max_served]model_observation.Availability = undefined;
    const request: child_model_choice.Request = if (!start.explicit_model)
        .{ .inherited_or_preset = configured orelse input.calling_connection }
    else if (configured) |name|
        .{ .explicit = name }
    else lookup: {
        const saved = run.shared.store.modelConnectionChoice(input.session.slice(), model) catch |err| return startAgentReadFailure(run, err);
        if (run.shared.model_lists.request(.use).wake) run.shared.lifecycle.wakeDispatch();
        const snapshot = run.shared.model_lists.capture(arena, .{ .discovery = .{ .model = model } }) catch return .retry_later;
        const need = snapshot.selection(arena) catch return .retry_later;
        const facts = run.shared.store.readModelCatalog(arena, need) catch |err| return startAgentReadFailure(run, err);
        break :lookup .{ .lookup = .{
            .saved = saved,
            .candidates = snapshot.observeModel(facts, run.shared.usage, &buffer),
        } };
    };
    const transition = child_model_choice.transition(request, model, run.shared.usage);
    const accepted = switch (transition) {
        .start => |accepted| accepted,
        .fail => |*failure| {
            if (failure.refresh) |*refresh| {
                for (refresh.connections()) |name| _ = run.shared.model_lists.request(.{ .live = name });
                run.shared.lifecycle.wakeDispatch();
            }
            return failStartAgent(run, input, arena, failure.kind.reason());
        },
    };
    const choice: ?store_module.Store.ModelConnectionChoice = if (accepted.remember) |name| choice: {
        start.configuration.provider.state = .value;
        start.configuration.provider.value.set(name.slice()) catch return .retry_later;
        break :choice .{ .model = model, .connection = start.configuration.provider.value.slice() };
    } else null;
    var inheritance = child_environment.Inheritance.init(run.shared.environments, input.session.slice(), run.shared.allocator, arena) catch return .retry_later;
    defer inheritance.deinit(run.shared.allocator);
    const committed = inheritance.messageCallback();
    const parent_skills = run.shared.store.readSkills(arena, input.session.slice()) catch |err| return startAgentReadFailure(run, err);
    const prepared = session_skills.prepareCreation(arena, run.shared.allocator, run.shared.io, parent_skills.workspace.slice(), run.settings.bash_facts.home, .{ .bytes = start.task }) catch return .retry_later;
    _ = run.shared.store.startAgentWithChoice(input.binding, input.session.slice(), start.task, start.attached, &start.configuration, committed, prepared.initial, if (prepared.captured) |*value| value else null, choice, run.shared.probes.storeFaults(.action_result)) catch |err| switch (err) {
        error.StaleActionAttemptBinding => return .admitted,
        else => {
            run.storeFailure("core tool command", err);
            return .retry_later;
        },
    };
    return .admitted;
}

fn startAgentReadFailure(run: *Run, err: anyerror) execution_turn.Admission {
    switch (err) {
        error.OutOfMemory, error.SessionNotFound => {},
        else => run.storeFailure("start_agent input", err),
    }
    return .retry_later;
}

test "start_agent retries allocation failure and missing parent without fencing dispatch" {
    var parts: TestParts = undefined;
    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = undefined, .store = undefined };
    parts.attach(&host, undefined);
    var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .slots = .{ .pool = undefined } };
    for ([_]anyerror{ error.OutOfMemory, error.SessionNotFound }) |err| {
        try std.testing.expectEqual(.retry_later, startAgentReadFailure(&dispatch, err));
        try std.testing.expect(host.lifecycle.launchAllowed());
    }
}

test "start_agent preserves the first canonical read fault" {
    const testing = store_module.testing;
    const HostDiagnostics = @import("HostDiagnostics.zig");
    const Read = enum { skills, choice, catalog };
    const io = std.testing.io;
    inline for (std.enums.values(Read)) |read| {
        errdefer std.debug.print("failed read: {s}\n", .{@tagName(read)});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store_module.Store = undefined;
        try testing.testingSqliteStore(&storage, &tmp, io);
        defer storage.close() catch unreachable;
        var workspace: [protocol.max_workspace_bytes]u8 = undefined;
        var config = try store_module.testingCompleteConfiguration("parent", "", workspace[0..try tmp.dir.realPath(io, &workspace)], "model-a");
        config.configuration.tools = try .of(&.{"start_agent"});
        const parent = (try storage.configure(&config, .{})).accepted.session;
        try testing.submitTestMessage(&storage, &tmp, "task", "task", parent.slice(), "delegate");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        const arguments = if (read == .skills) "{\"task\":\"read\",\"attached\":true}" else "{\"task\":\"read\",\"attached\":true,\"spec\":{\"model\":\"model-b\"}}";
        const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, arguments, .{});
        defer std.testing.allocator.free(encoded);
        try store_module.settleCallsForTesting(&storage, &tmp, model, "call", &.{.{
            .item_id = "item",
            .name = "start_agent",
            .encoded_call_id = "call",
            .decoded_call_id = "call",
            .encoded_arguments = encoded[1 .. encoded.len - 1],
            .decoded_arguments = arguments,
        }});
        const action = (try storage.nextCoreWork(.fromFree(1, true))).?.action;
        switch (read) {
            .skills => try testing.failReadsOf(&storage, "conversation_entry"),
            .choice => try testing.failReadsExcept(&storage, "session_model_choice", "model"),
            .catalog => try testing.failReadsExcept(&storage, "provider_model_fact", "model_id"),
        }
        var served: providers.Providers = .{};
        try served.table.set(provider_route.nameOf(.codex), .{ .formats = .testingResponses("https://example.test/v1/responses"), .credential = .none });
        var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage, .model_lists = .init(io, std.testing.allocator, &served) };
        defer host.model_lists.deinit();
        var parts: TestParts = undefined;
        parts.attach(&host, undefined);
        var writer = try HostDiagnostics.open(io, tmp.dir, HostDiagnostics.default_cap_bytes);
        defer writer.close();
        host.lifecycle.attachDiagnostics(&writer);
        var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .slots = .{ .pool = undefined } };
        try std.testing.expectEqual(.retry_later, runStartAgent(&dispatch, &action));
        try std.testing.expect(storage.isFenced());
        try std.testing.expect(host.lifecycle.stopping());
        var buffer: [4096]u8 = undefined;
        const line = try tmp.dir.readFile(io, "diagnostics/host-1.jsonl", &buffer);
        const expected = if (read == .skills) error.StatementFailed else error.StatementPrepareFailed;
        try std.testing.expect(std.mem.indexOf(u8, line, "\"detail\":\"" ++ @errorName(expected) ++ "\"") != null);
    }
}

fn failStartAgent(run: *Run, input: *const store_module.CoreActionInput, arena: std.mem.Allocator, reason: []const u8) execution_turn.Admission {
    const result = std.fmt.allocPrint(arena, "Rui could not start the agent: {s}. Nothing was started.", .{reason}) catch return .retry_later;
    _ = run.shared.store.failCoreCall(input.binding, result, run.shared.probes.storeFaults(.action_result)) catch |err| switch (err) {
        error.StaleActionAttemptBinding => {},
        else => run.storeFailure("core tool command", err),
    };
    return .admitted;
}

fn offlineBashAdmission(
    run: *Run,
    capacity: DispatchCapacity,
    parts: action_attempt.Parts,
    workspace: *Workspace,
) execution_turn.Admission {
    var free: [store_module.cohort_max]u8 = undefined;
    const lanes = reservedBashLanes(run, workspace, run.shared.store.bashDemand(capacity, store_module.cohort_max), &free);
    var tokens: [store_module.cohort_max]execution.CustodyToken = undefined;
    var outs: [store_module.cohort_max]*store_module.ActionExecutionInput = undefined;
    var width: usize = 0;
    for (lanes) |lane| {
        if (!coverNextCall(run)) break;
        tokens[width] = run.slots.take() orelse break;
        outs[width] = &workspace.bash_lanes.at(lane).input;
        width += 1;
    }
    if (width == 0) return if (lanes.len != 0 and run.slots.freeSlots() != 0) .retry_later else .no_work;
    var admissions: [store_module.cohort_max]action_attempt.Admission = undefined;
    action_attempt.admitBash(parts, capacity, run.settings.bash_timeout_ms, bash_labels, tokens[0..width], outs[0..width], admissions[0..width]);
    var answer: execution_turn.Admission = .no_work;
    for (admissions[0..width], lanes[0..width]) |admission, lane| switch (admission) {
        .attempt => |attempt| {
            queueBashAttempt(run, lane, attempt);
            answer = .admitted;
        },
        .declined => |declined| if (answer != .admitted) {
            const own = declined.answer(.bash);
            if (own != .no_work) answer = own;
        },
    };
    _ = startOldestBash(run, workspace);
    return answer;
}

fn queueBashAttempt(run: *Run, lane: u8, attempt: action_attempt.Attempt) void {
    const slot = run.slots.at(attempt.token.index);
    std.debug.assert(slot.* == .free);
    run.slots.moveSlot(run.shared.lifecycle, slot, .bash_preparing, .{ .attempt = attempt, .lane = lane });
}

fn startOldestBash(run: *Run, workspace: *Workspace) bool {
    const found = BashLaneUses.of(run);
    if (run.homes.len == 0) for (found.uses[0..found.len]) |use| {
        if (use.stage == .preparing) return false;
    };
    var eligible = found.uses;
    for (eligible[0..found.len], found.slots[0..found.len]) |*use, slot| {
        use.available = run.canPrepareBash(slot.bash_preparing.attempt.binding);
        if (comptime test_pause.enabled) {
            if (actionHeld(run, .action_attempt_committed, slot.bash_preparing.attempt.binding)) use.available = false;
        }
    }
    const next = BashLanes.nextToPrepare(eligible[0..found.len]) orelse return false;
    prepareBashAttempt(run, workspace, found.slots[next]);
    return true;
}

fn prepareBashAttempt(run: *Run, workspace: *Workspace, slot: *ExecutionSlot) void {
    const active = &slot.bash_preparing;
    active.stage = .preparing;
    const buffer = workspace.bash_lanes.at(active.lane);
    const input = &buffer.input;
    const head = workspace.bash_lanes.head(active.lane);
    const action_binding = active.attempt.binding;
    run.shared.probes.traceAction("bash_prepare_start", action_binding);
    const arguments = run.shared.store.locate(run.shared.store.bindToRef(input.session.slice()), input.runner.bash.arguments);
    const known = if (head) |kept| kept.of(input.runner.bash.arguments) else &.{};
    const seed = if (run.homes.len == 0) known else bash.Preparation.completeHead(known, input.arguments.length);
    if (buffer.preparation.start(
        bashScratch(run),
        run.shared.allocator,
        arguments,
        seed,
        input,
        run.shared.lease.paths.selector(),
        run.settings.bash_path,
        action_binding.action_id,
        run.shared.probes.bashFaults(),
    )) |failure| {
        var owned = failure;
        finishBashPreparationFailure(run, slot, &owned);
    }
}

fn advanceBashPreparation(run: *Run, workspace: *Workspace) bool {
    var progressed = false;
    var walk = run.slots.each(.bash_preparing);
    while (walk.next()) |slot| progressed = advanceBashLane(run, workspace, slot) or progressed;
    if (run.shared.lifecycle.launchAllowed()) progressed = startOldestBash(run, workspace) or progressed;
    var free: [store_module.cohort_max]u8 = undefined;
    workspace.bash_lanes.release(freeBashLanes(run, &workspace.bash_lanes, &free));
    return progressed;
}

fn advanceBashLane(run: *Run, workspace: *Workspace, slot: *ExecutionSlot) bool {
    const active = &slot.bash_preparing;
    if (!run.canPrepareBash(active.attempt.binding)) return false;
    const buffer = workspace.bash_lanes.at(active.lane);
    const prepared = &buffer.prepared;
    if (!run.mayPrepare()) {
        discardBashResources(run, slot, takeBashPreparing(slot, workspace));
        return true;
    }
    switch (active.stage) {
        .queued => return false,
        .parked => {
            const ticket = active.awaiting_sync orelse unreachable;
            switch (bashLaunchStep(run, slot, ticket)) {
                .wait => return false,
                .launch => startDurableBash(run, slot, prepared, ticket),
                .discard => discardBashResources(run, slot, takeBashPreparing(slot, workspace)),
            }
        },
        .preparing => {
            if (run.homes.len != 0) if (buffer.preparation.windowRequest()) |request| {
                const home = run.homeOf(&active.attempt.binding.session);
                _ = home.unit.submit(request) catch |err| {
                    run.shared.lifecycle.fenceDispatch("Bash argument window", err);
                    return true;
                };
                return true;
            };
            var progress = buffer.preparation.advance(prepared, &workspace.bash_window);
            switch (progress) {
                .pending => {},
                .failed => |*failure| finishBashPreparationFailure(run, slot, failure),
                .prepared => launchPreparedBash(run, slot, prepared),
            }
        },
    }
    return true;
}

fn finishBashPreparationFailure(run: *Run, slot: *ExecutionSlot, failure: *bash.PreparationFailure) void {
    const canonical_failure = failure.cause == error.InvalidCanonicalBashDescriptor or
        failure.cause == error.ShortCanonicalRead;
    if (failure.cause == error.BashCommandTooLong) {
        settleActionFailure(run, slot, .prepare, std.fmt.comptimePrint(
            "Bash was not started: the decoded command exceeds {d} bytes. Split long content across several smaller commands.",
            .{tools.bash_max_command_bytes},
        ));
    } else if (failure.cause == error.BashStdinTooLong) {
        settleActionFailure(run, slot, .prepare, std.fmt.comptimePrint(
            "Bash was not started: decoded stdin exceeds {d} bytes. Split the input across smaller calls or read an existing file.",
            .{tools.bash_max_stdin_bytes},
        ));
    } else if (!canonical_failure) {
        settleActionFailure(run, slot, .storage_failed, "Bash preparation failed.");
    }
    if (failure.cleanup.reclaim(bashScratch(run))) |failed| {
        retainBashPreparedCleanup(run, slot, failure.cleanup, failed);
        return;
    }
    if (canonical_failure or run.shared.store.isFenced()) {
        run.shared.lifecycle.fenceDispatch("Bash canonical preparation", failure.cause);
    }
    run.release(slot);
}

fn discardBashResources(
    run: *Run,
    slot: *ExecutionSlot,
    resources: bash.PreparedCleanup,
) void {
    var cleanup = resources;
    if (cleanup.reclaim(bashScratch(run))) |failed| {
        retainBashPreparedCleanup(run, slot, cleanup, failed);
        return;
    }
    run.release(slot);
}

fn launchPreparedBash(run: *Run, slot: *ExecutionSlot, prepared: *bash.Prepared) void {
    const action_binding = slot.bash_preparing.attempt.binding;
    run.shared.probes.traceAction("bash_prepared", action_binding);
    run.shared.probes.holdAt(.{ .action_launch = action_binding });
    if (!run.mayPrepare()) {
        discardBashResources(run, slot, prepared.takeCleanup());
        return;
    }
    prepared.copyEnvironment(run.shared.environments) catch {
        settleActionFailure(run, slot, .prepare, "Bash was not started: the Host could not copy the Session's environment.");
        discardBashResources(run, slot, prepared.takeCleanup());
        return;
    };
    const ticket = launchTicket(run, &action_binding.session, "Bash dispatch handoff", run.shared.probes.hooks.observation_plan == .mixed_timing) orelse {
        discardBashResources(run, slot, prepared.takeCleanup());
        return;
    };
    switch (bashLaunchStep(run, slot, ticket)) {
        .wait => {
            slot.bash_preparing.awaiting_sync = ticket;
            slot.bash_preparing.stage = .parked;
            run.shared.probes.traceAction("bash_parked", action_binding);
        },
        .launch => startDurableBash(run, slot, prepared, ticket),
        .discard => discardBashResources(run, slot, prepared.takeCleanup()),
    }
}

fn launchTicket(run: *Run, session: *const change_ring.Id, phase: []const u8, timed: bool) ?store_module.Ticket {
    return run.shared.store.durableTicketFor(session, timed) catch |err| {
        run.storeFailure(phase, err);
        return null;
    };
}

const ParkedStep = enum { launch, wait, discard };

fn bashLaunchStep(run: *Run, slot: *ExecutionSlot, ticket: store_module.Ticket) ParkedStep {
    var ready: ?store_module.TicketTiming = null;
    const probes = run.shared.probes;
    const step = gatedBashLaunch(run, slot, parkedLaunch(run, ticket, "Bash dispatch handoff", if (probes.hooks.observation_plan == .mixed_timing) &ready else null));
    if (ready) |at| {
        if (slot.bash_preparing.awaiting_sync != null) probes.traceTicketReady(slot.bash_preparing.attempt.binding, at);
    }
    return step;
}

fn parkedLaunch(run: *Run, ticket: store_module.Ticket, phase: []const u8, ready: ?*?store_module.TicketTiming) ParkedStep {
    if (run.homes.len != 0 and run.shared.store.redoPending()) return .wait;
    const allowed = run.shared.lifecycle.launchAllowed();
    const state = run.shared.store.ticketStateWithTiming(ticket, ready);
    if (allowed and state == .lost) run.shared.lifecycle.fenceDispatch(phase, error.StoreFenced);
    return parkedStep(allowed, state);
}

fn parkedStep(allowed: bool, state: store_module.TicketState) ParkedStep {
    if (!allowed) return .discard;
    return switch (state) {
        .durable => .launch,
        .pending => .wait,
        .lost, .redone => .discard,
    };
}

test "a parked launch starts only while launching is allowed and its ticket is durable" {
    const cases = .{
        .{ true, .durable, .launch },
        .{ true, .pending, .wait },
        .{ true, .lost, .discard },
        .{ true, .redone, .discard },
        .{ false, .durable, .discard },
        .{ false, .pending, .discard },
        .{ false, .lost, .discard },
        .{ false, .redone, .discard },
    };
    inline for (cases) |case| try std.testing.expectEqual(@as(ParkedStep, case[2]), parkedStep(case[0], case[1]));
}

fn startDurableBash(run: *Run, slot: *ExecutionSlot, prepared: *bash.Prepared, ticket: store_module.Ticket) void {
    const action_binding = slot.bash_preparing.attempt.binding;
    run.shared.probes.traceAction("bash_durable", action_binding);
    var arena = std.heap.ArenaAllocator.init(run.shared.allocator);
    defer arena.deinit();
    var plan = prepared.planSpawn(arena.allocator(), run.settings.bash_facts, run.shared.lease.paths.runtimeHint(), &run.bash_scan.usable()[0]) catch {
        settleActionFailure(run, slot, .spawn, "Bash process creation failed.");
        discardBashResources(run, slot, prepared.takeCleanup());
        return;
    };
    defer plan.deinit();
    const created = run.shared.allocator.create(bash.Execution) catch {
        settleActionFailure(run, slot, .spawn, "Bash process creation failed.");
        discardBashResources(run, slot, prepared.takeCleanup());
        return;
    };
    var refused: bash.ArgumentSizes = .{};
    switch (slot.bash_preparing.attempt.launchDurable(.effect, std.Io.Clock.Timestamp.now(run.shared.io, .awake), ticket, .{
        .plan = &plan,
        .created = created,
        .pad = &run.bash_pad,
        .refused = &refused,
    }, startBash)) {
        .started => {},
        .authority => |err| {
            run.shared.allocator.destroy(created);
            run.shared.lifecycle.fenceDispatch("Bash launch authority", err);
            discardBashResources(run, slot, prepared.takeCleanup());
            return;
        },
        .handoff => |err| {
            run.shared.allocator.destroy(created);
            if (run.shared.lifecycle.retryLaunch(err)) {
                slot.bash_preparing.awaiting_sync = ticket;
                slot.bash_preparing.stage = .parked;
                return;
            }
            switch (err) {
                error.BashSpawnFailed => settleActionFailure(run, slot, .spawn, "Bash process creation failed."),
                error.BashArgumentsTooLarge => settleArgumentsTooLarge(run, slot, refused),
                else => switch (result_fault.storeFailure(run.shared.store.isFenced(), err)) {
                    .fence, .unproven => run.storeFailure("Bash dispatch handoff", err),
                    .unsettled => {},
                    .stopped => settleActionFailure(run, slot, .cancelled, "Bash was stopped before launch."),
                },
            }
            discardBashResources(run, slot, prepared.takeCleanup());
            return;
        },
    }
    run.slots.startBash(run.shared.lifecycle, slot, created, run.bash_ready);
    run.shared.probes.traceAction("bash_handoff_committed", action_binding);
    const deadline_ns = slot.bash.execution.deadlineNs();
    run.shared.probes.traceActionDeadline("bash_deadline_established", deadline_ns, false, action_binding);
}

fn startBash(context: anytype) !void {
    context.created.* = try context.plan.spawn(context.refused, context.pad);
}

noinline fn completeBash(run: *Run, slot: *ExecutionSlot) void {
    const active = &slot.bash;
    const binding = active.attempt.binding;
    run.shared.probes.traceAction("bash_retired", binding);
    const profile = tool_record.Runner.bash.resultProfile(true);
    const result = toolResults(run).create(binding.action_id, profile) catch |err| {
        _ = failBash(run, slot, "Bash result allocation", err);
        return;
    };
    defer result.destroy();
    const materialized = materializeBashResult(run, slot, result) orelse return;
    const code = materialized.code;
    const value = materialized.value;
    var instructions = agents_md.Unshown.init(run.shared.allocator);
    defer instructions.deinit();
    const reached = if (reachedAgentsMd(run, &instructions, &active.execution.named) != null)
        instructions.collect(run.shared.store, active.execution.session.slice()) catch &.{}
    else
        &.{};
    run.shared.probes.holdAt(.{ .action_result = binding });
    if (comptime test_pause.enabled) reachAction(run, .action_result_ready, binding);
    const resolution: action_attempt.Resolution = .{ .result = .{ .code = code, .value = value, .retained = result, .agents_md = reached, .evidence = bashResultEvidence(code) } };
    const delivered = active.attempt.settle(resolution);
    run.shared.probes.traceAction("bash_result_returned", binding);
    switch (delivered) {
        .delivered, .session_stop => if (comptime test_pause.enabled) reachAction(run, .action_result_committed, binding),
        .lost, .fenced => {},
    }
    closeBashDelivery(run, slot);
}

fn reachedAgentsMd(run: *Run, instructions: *agents_md.Unshown, named: *const bash_paths.Named) ?*store_module.ReachedAgentsMd {
    var out: [bash_paths.max_paths][]const u8 = undefined;
    const places = named.list(&out);
    if (places.len == 0 or !run.mayPrepare()) return null;
    const io = run.shared.io;
    return instructions.prepare(io, places, agents_md.bashLimits(io)) catch null;
}

const MaterializedBashResult = struct {
    code: store_module.ActionResolutionCode,
    value: @import("tool_result.zig").Value,
};

noinline fn materializeBashResult(run: *Run, slot: *ExecutionSlot, result: *@import("tool_result.zig").Result) ?MaterializedBashResult {
    const code = slot.bash.execution.writeResult(bashScratch(run), run.shared.retention, result) catch |err| {
        _ = failBash(run, slot, "Bash outcome materialization", err);
        return null;
    };
    return switch (result.finish()) {
        .value => |value| .{ .code = code, .value = value },
        .failed => |failure| {
            _ = slot.bash.attempt.settle(.{ .fence = .{ .phase = "Bash result finalization", .fault = failure.failure } });
            closeBashDelivery(run, slot);
            return null;
        },
    };
}

fn failBash(run: *Run, slot: *ExecutionSlot, phase: []const u8, err: anyerror) bool {
    _ = slot.bash.attempt.settle(.{ .fence = .{ .phase = phase, .fault = .{ .capture = err } } });
    if (slot.bash.delivery != .open) return false;
    closeBashDelivery(run, slot);
    return true;
}

fn closeBashDelivery(run: *Run, slot: *ExecutionSlot) void {
    var closed = slot.bash;
    std.debug.assert(closed.delivery == .open);
    closed.completed = null;
    closed.delivery = .{ .closed = .{ .closing = closed.attempt.close(), .reclaim_at = .now(run.shared.io, .awake) } };
    run.slots.moveSlot(run.shared.lifecycle, slot, .bash, closed);
    run.shared.probes.traceAction("cleanup_started", closed.attempt.binding);
}

fn reclaimBash(run: *Run, slot: *ExecutionSlot, now: std.Io.Clock.Timestamp) bool {
    const active = &slot.bash;
    const closed = &active.delivery.closed;
    const retry_at = now.addDuration(.{ .raw = .fromMilliseconds(100), .clock = .awake });
    if (run.shared.probes.bashReclaimHeld(active.attempt.binding, closed.reclaim_failed)) {
        closed.reclaim_at = retry_at;
        return false;
    }
    if (active.execution.reclaimCaptures(bashScratch(run), run.shared.allocator)) |failed| {
        const first_failure = !closed.reclaim_failed;
        closed.reclaim_failed = true;
        closed.reclaim_at = retry_at;
        if (first_failure) retainBashFailure(run, "Bash resource reclamation", failed);
        return first_failure;
    }
    const binding = active.attempt.binding;
    const closing = closed.closing;
    const bash_execution = active.execution;
    run.slots.moveSlot(run.shared.lifecycle, slot, .free, {});
    run.shared.allocator.destroy(bash_execution);
    closing.finish();
    run.shared.probes.traceAction("cleanup_completed", binding);
    return true;
}

fn retainBashFailure(run: *Run, phase: []const u8, failure: bash.CleanupFailure) void {
    var buffer: [144]u8 = undefined;
    run.shared.lifecycle.retainFailure(phase, failure.err, failure.describe(&buffer));
}

fn retainBashPreparedCleanup(
    run: *Run,
    slot: *ExecutionSlot,
    cleanup: bash.PreparedCleanup,
    failure: bash.CleanupFailure,
) void {
    retainBashFailure(run, "Bash preparation cleanup", failure);
    const closing = slot.bash_preparing.attempt.close();
    run.slots.moveSlot(run.shared.lifecycle, slot, .bash_prepared_cleanup, .{
        .binding = slot.bash_preparing.attempt.binding,
        .closing = closing,
        .cleanup = cleanup,
    });
}

noinline fn settleArgumentsTooLarge(run: *Run, slot: *ExecutionSlot, sizes: bash.ArgumentSizes) void {
    var message: [bash.arguments_message_bytes]u8 = undefined;
    settleActionFailure(run, slot, .prepare, bash.argumentsTooLargeMessage(&message, sizes));
}

const BashBeforeLaunch = enum { prepare, spawn, storage_failed, cancelled };

fn settleActionFailure(run: *Run, slot: *ExecutionSlot, failure: BashBeforeLaunch, result: []const u8) void {
    const code: store_module.ActionResolutionCode = switch (failure) {
        .prepare, .spawn => .spawn_failed,
        .storage_failed => .storage_failed,
        .cancelled => .cancelled,
    };
    if (run.homes.len != 0) {
        const attempt = &slot.bash_preparing.attempt;
        if (!run.slots.claimTerminalDelivery(attempt.token)) return;
        const unit = &run.homeOf(&attempt.binding.session).unit;
        unit.queueFailure(run.shared.allocator, .{ .action = .{
            .binding = attempt.binding,
            .code = code,
            .result = .{ .value = .{ .text = result }, .evidence = bashBeforeLaunch(failure) },
            .faults = run.shared.probes.storeFaults(.action_result),
        } }) catch |err| run.storeFailure("Bash failure delivery", err);
        return;
    }
    _ = slot.bash_preparing.attempt.settle(.{ .text = .{ .code = code, .text = result, .evidence = bashBeforeLaunch(failure) } });
}

fn bashBeforeLaunch(failure: BashBeforeLaunch) @import("diagnostic.zig").Evidence {
    return .{ .primary = .{ .effect = .excluded, .cause = switch (failure) {
        .prepare, .storage_failed => .{ .tool = .prepare },
        .spawn => .{ .tool = .spawn },
        .cancelled => .interrupted,
    } }, .capture = .inapplicable };
}

fn bashResultEvidence(code: store_module.ActionResolutionCode) ?@import("diagnostic.zig").Evidence {
    return switch (code) {
        .storage_failed => .{ .primary = .{ .cause = .{ .tool = .capture }, .effect = .possible }, .capture = .failed },
        .failed => .{ .primary = .{ .effect = .answered } },
        else => null,
    };
}

test "Action diagnostics distinguish Bash preparation from lost output after launch" {
    try std.testing.expectEqual(.spawn, bashBeforeLaunch(.spawn).primary.cause.tool);
    const before = bashBeforeLaunch(.storage_failed);
    try std.testing.expectEqual(.excluded, before.primary.effect);
    try std.testing.expectEqual(.prepare, before.primary.cause.tool);
    const after = bashResultEvidence(.storage_failed).?;
    try std.testing.expectEqual(.possible, after.primary.effect);
    try std.testing.expectEqual(.capture, after.primary.cause.tool);
    try std.testing.expectEqual(.failed, after.capture);
}

fn offlineModelAdmission(
    run: *Run,
    kind: store_module.ModelAdmissionKind,
    preparation: *model_adapter.Preparation,
    pending: *store_module.ModelAdmissionPreparation,
) execution_turn.Admission {
    if (!run.shared.lifecycle.launchAllowed()) {
        pending.deinit();
        return .no_work;
    }
    if (pending.pending() and !pending.pendingReady()) return .progress;
    const lanes: AdmissionLanes = .reserve(run);
    if (lanes.width == 0) return lanes.idle(run);
    const width = lanes.width;
    var timing: store_module.Faults.AdmissionTiming = undefined;
    var faults = run.shared.probes.storeFaults(.attempt_admission);
    if (run.shared.probes.hooks.phase_trace) faults.admission_timing = &timing;
    const start = if (run.slots.status().preparing == 0) startOf(run, preparation) else null;
    var admissions: [store_module.cohort_max]store_module.AttemptAdmission = undefined;
    var batch: store_module.Store.ModelAdmissions = .{ .out = admissions[0..width] };
    const admitted = run.shared.store.admitModelBatch(kind, faults, start, pending, &batch) catch |err| {
        pending.deinit();
        run.storeFailure("Attempt admission", err);
        lanes.settle(run, batch.items(), preparation, .retire);
        return .retry_later;
    };
    if (faults.admission_timing) |sample| for (admissions[0..admitted]) |*admission| run.shared.probes.traceAdmission(admission.permit.binding, sample.*);
    lanes.settle(run, batch.items(), preparation, .prepare);
    if (admitted == 0) return if (pending.pending()) .progress else .no_work;
    return .admitted;
}

const AdmissionLanes = struct {
    open: usize,
    tokens: [store_module.cohort_max]execution.CustodyToken = undefined,
    width: usize = 0,

    fn reserve(run: *Run) AdmissionLanes {
        return reserveWidth(run, store_module.cohort_max -| run.slots.status().preparing);
    }

    fn reserveWidth(run: *Run, width: usize) AdmissionLanes {
        var lanes: AdmissionLanes = .{ .open = width };
        while (lanes.width < lanes.open) : (lanes.width += 1) {
            if (!coverNextCall(run)) break;
            lanes.tokens[lanes.width] = run.slots.take() orelse break;
        }
        return lanes;
    }

    fn keep(lanes: *AdmissionLanes, slots: *Slots, selected: usize) void {
        slots.giveBack(lanes.tokens[selected..lanes.width]);
        lanes.width = selected;
    }

    const Disposition = enum { prepare, retire };

    fn settle(lanes: *const AdmissionLanes, run: *Run, admissions: []store_module.AttemptAdmission, preparation: *model_adapter.Preparation, disposition: Disposition) void {
        run.slots.giveBack(lanes.tokens[admissions.len..lanes.width]);
        for (admissions, lanes.tokens[0..admissions.len]) |*admission, token| beginAdmittedAttempt(run, token, admission, preparation, disposition);
        if (disposition == .retire) return;
        const owner = run.execution.relist orelse return;
        for (admissions) |*admission| {
            if (admission.opened_turn) return owner.access(server_mcp_settings.nowMs(run.shared.io));
        }
    }

    fn idle(lanes: *const AdmissionLanes, run: *Run) execution_turn.Admission {
        return if (lanes.open != 0 and run.slots.freeSlots() != 0) .retry_later else .no_work;
    }
};

fn startOf(run: *Run, preparation: *model_adapter.Preparation) store_module.HistoricalStart {
    return .{ .view = &preparation.page, .settings = &preparation.settings, .remembered = model_adapter.remembered(&run.history_memos) };
}

fn offlineRetryAdmission(
    run: *Run,
    preparation: *model_adapter.Preparation,
) execution_turn.Admission {
    var due_ms: ?u64 = null;
    const lanes: AdmissionLanes = .reserve(run);
    if (lanes.width == 0) return lanes.idle(run);
    const width = lanes.width;
    var admissions: [store_module.cohort_max]store_module.AttemptAdmission = undefined;
    var batch: store_module.Store.ModelAdmissions = .{ .out = admissions[0..width] };
    const admitted = run.shared.store.admitRetryBatch(store_module.ActiveOperationFilter.empty(), run.shared.probes.storeFaults(.attempt_admission), &due_ms, &batch) catch |err| {
        run.storeFailure("retry Attempt admission", err);
        lanes.settle(run, batch.items(), preparation, .retire);
        return .retry_later;
    };
    lanes.settle(run, batch.items(), preparation, .prepare);
    if (admitted == 0) return .no_work;
    return .admitted;
}

fn beginAdmittedAttempt(
    run: *Run,
    token: execution.CustodyToken,
    admission: *store_module.AttemptAdmission,
    preparation: *model_adapter.Preparation,
    disposition: AdmissionLanes.Disposition,
) void {
    const slot = run.slots.attachSlot(token, &admission.permit) catch |err| {
        closeStarted(admission, preparation);
        run.shared.lifecycle.fenceDispatch("custody attachment", err);
        return;
    };
    switch (admissionStep(disposition, run.mayPrepare(), admission.request_started)) {
        .release => {
            closeStarted(admission, preparation);
            run.release(slot);
        },
        .queue => {
            slot.model_preparing.watch = admission.watch;
            slot.model_preparing.queued = true;
            slot.model_preparing.session = admission.session;
        },
        .prepare => {
            slot.model_preparing.watch = admission.watch;
            initModelPreparation(run, slot, slot.model_preparing.binding, preparation);
        },
    }
}

fn closeStarted(admission: *const store_module.AttemptAdmission, preparation: *model_adapter.Preparation) void {
    if (admission.request_started) preparation.page.close();
}

const AdmissionStep = enum { release, queue, prepare };

fn admissionStep(disposition: AdmissionLanes.Disposition, may_prepare: bool, started: bool) AdmissionStep {
    if (disposition == .retire or !may_prepare) return .release;
    return if (started) .prepare else .queue;
}

test "an admitted call prepares only while the Host may, and waits in line until its request starts" {
    for ([_]bool{ false, true }) |started| {
        try std.testing.expectEqual(AdmissionStep.release, admissionStep(.retire, true, started));
        try std.testing.expectEqual(AdmissionStep.release, admissionStep(.prepare, false, started));
        try std.testing.expectEqual(if (started) AdmissionStep.prepare else .queue, admissionStep(.prepare, true, started));
    }
}

const lane_zero: u8 = 0;

fn laneOf(run: *Run, binding: store_module.AttemptBinding) u8 {
    return store_slice.home(&binding.session, run.lane_count);
}

fn scratchOf(run: *Run, workspace: *Workspace, binding: store_module.AttemptBinding) ?*LaneScratch {
    return laneScratch(workspace, laneOf(run, binding), run.shared.probes.fails(.lane_scratch_map));
}

fn startedModel(run: *Run, lane: u8) ?*ExecutionSlot {
    var walk = run.slots.each(.model_preparing);
    while (walk.next()) |slot| {
        if (!slot.model_preparing.queued and laneOf(run, slot.model_preparing.binding) == lane) return slot;
    }
    return null;
}

fn oldestLaneModel(run: *Run, lane: u8) ?*ExecutionSlot {
    var walk = run.slots.each(.model_preparing);
    while (walk.next()) |slot| {
        if (laneOf(run, slot.model_preparing.binding) == lane) return slot;
    }
    return null;
}

fn modelLaneBusy(run: *Run, lane: u8) bool {
    if (startedModel(run, lane) != null) return true;
    var walk = run.slots.each(.model_authenticating);
    while (walk.next()) |slot| {
        if (laneOf(run, slot.model_authenticating.owner.binding) == lane) return true;
    }
    return false;
}

const LaneState = struct {
    mapped: bool,
    preparation_busy: bool,
    settling_armed: bool,
};

fn laneReclaimable(state: LaneState) bool {
    return state.mapped and !state.preparation_busy and !state.settling_armed;
}

fn releaseIdleLanes(run: *Run, workspace: *Workspace) void {
    if (run.homes.len != 0) return;
    for (1..store_module.max_lanes) |lane| {
        const index: u8 = @intCast(lane);
        const state: LaneState = .{
            .mapped = workspace.extra.mapped(index),
            .preparation_busy = modelLaneBusy(run, index),
            .settling_armed = workspace.extra.settlingArmed(index),
        };
        if (!laneReclaimable(state)) continue;
        workspace.extra.release(index);
    }
}

fn initModelPreparation(run: *Run, slot: *ExecutionSlot, binding: store_module.AttemptBinding, preparation: *model_adapter.Preparation) void {
    var retained_scratch: ?named_scratch.Owner = null;
    preparation.init(
        run.shared.io,
        run.shared.lease.paths.scratch.slice(),
        run.scratch_budget.?,
        run.settings.providers.served(),
        &run.history_memos,
        run.shared.probes.preparationFaults(),
        &retained_scratch,
    ) catch |err| {
        finishModelPreparationFailure(run, slot, slot.model_preparing, err, model_adapter.preparationEvidence(err, null), retained_scratch);
        return;
    };
    run.shared.probes.traceOperation("preparation_started", binding);
}

const LaneRound = struct {
    preparation: *model_adapter.Preparation,
    slot: *ExecutionSlot,
    owner: ModelPreparingSlot,
    progress: model_adapter.PreparationProgress,

    fn readPages(round: *LaneRound, store: *store_module.Store, probes: *server_host.Probes) void {
        while (round.progress == .read) {
            probes.traceOperation("model_page_start", round.owner.binding);
            round.pageRead(probes, store.readRequestPage(&round.preparation.page), false);
        }
    }

    fn pageRead(round: *LaneRound, probes: *server_host.Probes, result: anyerror!void, draining: bool) void {
        result catch |err| {
            round.progress = .{ .failed = err };
            return;
        };
        probes.traceOperation("model_page_end", round.owner.binding);
        if (!draining) round.progress = round.preparation.proceed();
    }
};

const LaneBegin = union(enum) { idle, done, advance: LaneRound };

fn advanceOfflineModelPreparation(
    run: *Run,
    reactor: ?*provider.Reactor,
    lane: u8,
    preparation: *model_adapter.Preparation,
    requests: Requests,
    listings: *listing_slot.ListingArray(ListingWork),
    byte_allowance: usize,
    item_allowance: usize,
) bool {
    var round = switch (beginLaneAdvance(run, lane, preparation, byte_allowance, item_allowance)) {
        .idle => return false,
        .done => return true,
        .advance => |next| next,
    };
    round.readPages(run.shared.store, run.shared.probes);
    finishLaneAdvance(run, reactor, requests, listings, round);
    return true;
}

fn beginLaneAdvance(run: *Run, lane: u8, preparation: *model_adapter.Preparation, byte_allowance: usize, item_allowance: usize) LaneBegin {
    const slot = startedModel(run, lane) orelse {
        if (modelLaneBusy(run, lane)) return .idle;
        const queued = oldestLaneModel(run, lane) orelse return .idle;
        queued.model_preparing.queued = false;
        const binding = queued.model_preparing.binding;
        preparation.page.open(binding);
        startOf(run, preparation).resumeFor(&queued.model_preparing.session);
        initModelPreparation(run, queued, binding, preparation);
        return .done;
    };
    const owner = slot.model_preparing;
    if (execution.modelDecision(.{ .preparing = .{ .launch_allowed = run.mayPrepare() } }) == .abandon) {
        preparation.cancel();
        run.release(slot);
        return .done;
    }
    if (comptime test_pause.enabled) {
        if (owner.gate == .holding_result) {
            if (modelHeld(run, .model_preparation_advanced, owner.binding)) return .idle;
            slot.model_preparing.gate = .result_passed;
        }
    }
    run.shared.probes.traceOperation("preparation_advance_started", owner.binding);
    return .{ .advance = .{
        .preparation = preparation,
        .slot = slot,
        .owner = owner,
        .progress = preparation.advance(byte_allowance, item_allowance),
    } };
}

fn finishLaneAdvance(run: *Run, reactor: ?*provider.Reactor, requests: Requests, listings: *listing_slot.ListingArray(ListingWork), round: LaneRound) void {
    const slot = round.slot;
    var owner = round.owner;
    const preparation = round.preparation;
    const stats = preparation.advanceStats();
    switch (round.progress) {
        .read => unreachable,
        .pending => {
            run.shared.probes.tracePreparationAdvance("preparation_advance_completed", stats, owner.binding);
            if (comptime test_pause.enabled) {
                if (modelHeld(run, .model_preparation_advanced, owner.binding)) slot.model_preparing.gate = .holding_result;
            }
        },
        .failed => |err| {
            run.shared.probes.tracePreparationAdvanceError("preparation_advance_failed", err, stats, owner.binding);
            const evidence = model_adapter.preparationEvidence(err, preparation);
            preparation.cancel();
            finishModelPreparationFailure(run, slot, owner, err, evidence, null);
        },
        .prepared => |request| {
            owner.purpose = preparation.settings.operation;
            owner.decoded = preparation.settings.decodedAs();
            owner.model = preparation.settings.model;
            run.shared.probes.tracePreparationAdvance("preparation_advance_completed", stats, owner.binding);
            run.shared.probes.traceOperation("preparation_completed", owner.binding);
            const served = run.settings.providers.serving(request.provider, request.codec) catch |err| {
                request.deinit(run.shared.io, run.scratch_budget.?);
                return finishModelPreparationFailure(run, slot, owner, err, model_adapter.preparationEvidence(err, null), null);
            };
            switch (execution.modelDecision(.{ .prepared = .{ .authentication_required = served.credential.leased() } })) {
                .authenticate => {
                    run.shared.probes.traceOperation("model_auth_start", owner.binding);
                    run.slots.moveSlot(run.shared.lifecycle, slot, .model_authenticating, .{ .owner = owner });
                    _ = advanceCredentialWork(run, reactor.?, run.auth_worker.?, requests, listings);
                },
                .launch => launchPreparedRequest(run, reactor.?, slot, owner, request, null),
                else => unreachable,
            }
        },
    }
}

const AuthenticationClaim = auth.AuthenticationClaim(ExecutionSlot);
const RefreshClaim = auth.RefreshClaim(ExecutionSlot);

const Requests = union(enum) {
    lanes: *Workspace,
    fixed: *provider.PreparedRequest,

    fn of(self: Requests, run: *Run, claim: AuthenticationClaim) *provider.PreparedRequest {
        return switch (self) {
            .lanes => |workspace| &scratchOf(run, workspace, claim.active.owner.binding).?.model_preparation.request,
            .fixed => |request| request,
        };
    }
};

fn advanceCredentialWork(run: *Run, reactor: *provider.Reactor, worker: *AuthWorker, requests: Requests, listings: *listing_slot.ListingArray(ListingWork)) bool {
    var queue: credential_queue.Queue(AuthenticationClaim, RefreshClaim) = .{};
    var authenticating = run.slots.each(.model_authenticating);
    while (authenticating.next()) |slot| {
        const active = &slot.model_authenticating;
        queue.offerAuthentication(.{ .slot = slot, .active = active }, .{ .requested = active.requested, .cancelled = active.cancelled });
    }
    var refreshing = run.slots.each(.model_refreshing);
    while (refreshing.next()) |slot| {
        const active = &slot.model_refreshing;
        if (active.claim_saving) continue;
        queue.offerRefresh(.{ .slot = slot, .active = active }, .{ .requested = active.requested, .cancelled = active.cancelled });
    }
    for (&listings.values, listing_slot.ListingSlot.all) |*work, kind| queue.offerListing(kind, work.auth);
    switch (queue.step()) {
        .wait => return false,
        .take_authentication => |claim| return advanceAuthentication(run, reactor, claim, requests.of(run, claim)),
        .take_refresh => |claim| return advanceRefresh(run, reactor, claim),
        .take_listing => |kind| return advanceListingAuthentication(run, reactor, worker, kind, listings.getPtr(kind)),
        .request_sign_in => |claim| {
            const source = run.settings.providers.get(requests.of(run, claim).provider).?.credential.signIn().?;
            if (!worker.admit(.{ .job = .{ .acquire = source } })) return false;
            claim.active.requested = true;
        },
        .request_refresh => |claim| {
            if (claim.active.claim_ticket) |ticket| switch (parkedLaunch(run, ticket, "credential refresh claim", null)) {
                .wait => return false,
                .discard => {
                    run.release(claim.slot);
                    return true;
                },
                .launch => {},
            };
            if (!worker.admit(.{ .job = .{ .refresh = claim.active.refresh } })) return false;
            claim.active.requested = true;
        },
        .request_listing_sign_in => |kind| {
            const source = slotConnection(run, kind).?.served.credential.signIn().?;
            if (!worker.admit(.{ .job = .{ .acquire = source } })) return false;
            listings.getPtr(kind).auth = .requested;
        },
        .abandon_authentication => |claim| {
            if (!worker.admit(.abandon)) return false;
            requests.of(run, claim).deinit(run.shared.io, run.scratch_budget.?);
            run.release(claim.slot);
        },
        .abandon_refresh => |claim| {
            if (!worker.admit(.abandon)) return false;
            run.release(claim.slot);
        },
    }
    return true;
}

fn takeAuthentication(worker: *AuthWorker, reactor: *provider.Reactor, name: ?connection.Name) ?AuthWorker.Result {
    const result = worker.take() orelse return null;
    if (result == .failed) if (name) |selected| {
        if (providers.Credential.routingOwnerAfterLeaseFailure(result.failed.err)) |owner| _ = reactor.bindOwner(selected, owner);
    };
    return result;
}

noinline fn advanceListingAuthentication(run: *Run, reactor: *provider.Reactor, worker: *AuthWorker, kind: listing_slot.ListingSlot, work: *ListingWork) bool {
    const result = takeAuthentication(worker, reactor, slotConnection(run, kind).?.name) orelse return false;
    work.auth = .none;
    switch (result) {
        .ready => |lease| {
            defer worker.finish();
            startLeasedListing(run, reactor, kind, work, lease);
        },
        .failed => |failure| {
            listingFailed(run, kind, work.generation, failure.err);
            work.generation = null;
        },
        .refreshed => unreachable,
    }
    return true;
}

fn advanceRefresh(run: *Run, reactor: *provider.Reactor, claim: RefreshClaim) bool {
    const result = takeAuthentication(run.auth_worker.?, reactor, claim.active.name) orelse return false;
    const active = claim.active.*;
    if (!active.cancelled) {
        const rejected: store_module.ModelFailure = .{ .correlated = .{
            .code = switch (result) {
                .refreshed => "provider_http_401",
                .failed => |failure| providers.leaseFailureCode(failure.err),
                .ready => unreachable,
            },
            .request_id = active.request_id,
            .report = active.report.restore(),
            .evidence = afterRefresh(active.evidence, switch (result) {
                .refreshed => |refreshed| refreshed.evidence,
                .failed => |failure| failure.evidence,
                .ready => unreachable,
            }),
        } };
        settleFailure(run, active.owner.token, active.owner.binding, rejected, if (result == .refreshed and result.refreshed.changed) .refreshed else .ordinary);
    }
    run.release(claim.slot);
    return true;
}

fn afterRefresh(claim: diagnostics.Evidence, result: diagnostics.Evidence) diagnostics.Evidence {
    var evidence = result;
    evidence.primary = claim.primary;
    evidence.capture = claim.capture;
    evidence.dropped +|= claim.dropped;
    return evidence;
}

test "renewal failure keeps the original 401 and its capture" {
    const claim: diagnostics.Evidence = .{ .primary = provider_facts.answered(401), .capture = .complete };
    const settlement = afterRefresh(claim, .{ .renewal = provider_facts.answered(503), .capture = .inapplicable });
    try std.testing.expectEqualDeep(diagnostics.Evidence{
        .primary = .{ .cause = .{ .http = 401 }, .effect = .answered },
        .renewal = .{ .cause = .{ .http = 503 }, .effect = .answered },
        .capture = .complete,
    }, settlement);
}

fn retireAnsweredResponse(response: *?provider.SealedResponse) void {
    if (response.*) |*sealed| sealed.deinit();
    response.* = null;
}

fn beginForcedRefresh(run: *Run, slot: *ExecutionSlot, answered: *const AnsweredAttempt, report: failure_report.Report, refresh: providers.Credential.Refresh, response: *?provider.SealedResponse, evidence: diagnostics.Evidence, unclaimed: store_module.ModelFailure, disposition: store_module.ModelFailureClass) bool {
    const owner = answered.owner;
    var claim = evidence;
    if (claim.renewal != null) {
        claim.renewal = null;
        claim.dropped +|= 1;
    }
    const queued = run.homes.len != 0;
    if (queued) {
        if (!store_module.validAuthClaim(claim)) return false;
        run.homeOf(&owner.binding.session).unit.queueFailure(run.shared.allocator, .{ .refresh = .{
            .binding = owner.binding,
            .evidence = claim,
            .failure = unclaimed,
            .disposition = disposition,
            .faults = run.shared.probes.storeFaults(.model_failure),
        } }) catch |err| {
            run.storeFailure("credential refresh claim", err);
            return false;
        };
    } else {
        const claimed = run.shared.store.claimModelAuthRefreshObserved(owner.binding, claim) catch |err| {
            run.callUnsaved(&owner.binding.session, "credential refresh claim", err);
            slot.provider.transfer.deinit();
            retireAnsweredResponse(response);
            run.release(slot);
            return true;
        };
        if (!claimed) return false;
    }
    const name = if (slot.provider.transfer.routedTurn()) |key| key.provider else null;
    slot.provider.transfer.deinit();
    retireAnsweredResponse(response);
    const ticket = if (queued) null else launchTicket(run, &owner.binding.session, "credential refresh claim", false) orelse {
        run.release(slot);
        return true;
    };
    run.slots.moveSlot(run.shared.lifecycle, slot, .model_refreshing, .{
        .claim_ticket = ticket,
        .claim_saving = queued,
        .owner = .{ .token = owner.token, .binding = owner.binding, .watch = owner.watch },
        .name = name,
        .refresh = refresh,
        .evidence = claim,
        .request_id = answered.request_id,
        .report = .init(&report),
    });
    return true;
}

fn advanceAuthentication(run: *Run, reactor: *provider.Reactor, claim: AuthenticationClaim, request: *provider.PreparedRequest) bool {
    const worker = run.auth_worker.?;
    const active = claim.active;
    if (run.homes.len != 0 and !active.cancelled and run.shared.lifecycle.launchAllowed() and !run.shared.store.bindTo(&active.owner.binding.session).available()) return false;
    const result = takeAuthentication(worker, reactor, request.provider);
    const slot = claim.slot;
    const decision = execution.modelDecision(.{ .authenticating = .{
        .cancelled = active.cancelled,
        .launch_allowed = run.shared.lifecycle.launchAllowed(),
        .result = if (result) |value| (if (value == .ready) .ready else .failed) else .pending,
    } });
    if (decision == .wait) return false;
    defer if (result.? == .ready and !keepLease(slot)) worker.finish();
    const owner = active.owner;
    switch (decision) {
        .launch => launchPreparedRequest(run, reactor, slot, owner, request, result.?.ready),
        .abandon, .settle_authentication_failure => {
            request.deinit(run.shared.io, run.scratch_budget.?);
            if (decision == .settle_authentication_failure)
                settleUnansweredFailure(run, owner.token, owner.binding, providers.leaseFailureCode(result.?.failed.err), result.?.failed.evidence, .ordinary);
            run.release(slot);
        },
        else => unreachable,
    }
    return true;
}

fn finishModelPreparationFailure(
    run: *Run,
    slot: *ExecutionSlot,
    owner: ModelPreparingSlot,
    err: anyerror,
    evidence: diagnostics.Evidence,
    retained_scratch: ?named_scratch.Owner,
) void {
    switch (execution.modelDecision(.{ .preparation_failed = .{
        .retained_scratch = retained_scratch != null,
        .canonical_fenced = retained_scratch == null and run.shared.store.isFenced(),
        .superseded = err == error.SupersededByControl,
    } })) {
        .retain_cleanup => {
            run.slots.moveSlot(run.shared.lifecycle, slot, .named_scratch, .{ .token = owner.token, .owner = retained_scratch.? });
            run.shared.lifecycle.retainDispatchFence("request scratch unlink", err);
            return;
        },
        .fence => run.storeFailure("canonical request read", err),
        .settle_preparation_failure => settleUnansweredFailure(run, owner.token, owner.binding, model_adapter.preparationFailureCode(err), evidence, .ordinary),
        .abandon => {},
        else => unreachable,
    }
    run.release(slot);
}

fn launchPreparedRequest(
    run: *Run,
    reactor: *provider.Reactor,
    slot: *ExecutionSlot,
    owner: ModelPreparingSlot,
    request: *provider.PreparedRequest,
    lease: ?*const providers.Lease,
) void {
    const token = owner.token;
    const binding = owner.binding;
    if (!run.mayPrepare()) {
        request.deinit(run.shared.io, run.scratch_budget.?);
        run.release(slot);
        return;
    }
    var retained_response: ?named_scratch.Owner = null;
    const renewal = if (lease) |held| held.renewal else null;
    if (failedAtProviderPrepare(run, slot, token, binding, request, renewal)) return;
    const served = run.settings.providers.get(request.provider).?;
    var headers: providers.Headers = .{};
    defer headers.deinit();
    served.requestHeaders(request.codec, run.settings.providers.ca_file, lease, &run.credentials, &headers) catch |err| {
        request.deinit(run.shared.io, run.scratch_budget.?);
        run.shared.lifecycle.fenceDispatch("provider preparation", err);
        run.release(slot);
        return;
    };
    run.slots.moveSlot(run.shared.lifecycle, slot, .provider, .{
        .owner = .{ .token = token, .binding = binding, .watch = owner.watch, .purpose = owner.purpose.?, .decoded = owner.decoded, .model = owner.model, .renewal = renewal },
        .rejection = served.credential.rejection(lease),
        .refusals = if (served.policy) |own| own.refusals else &.{},
    });
    run.shared.probes.traceOperation("model_preparation_released", binding);
    const active = &slot.provider;
    active.transfer.start(reactor, request, binding, .{
        .fields = headers.fields(),
        .observe_allowance = served.credential.signIn() != null,
        .timing = run.slots.modelTiming(token) catch unreachable,
        .credential = headers.takeCredential(),
        .routing = .{ .turn_id = binding.turn_id, .owner = served.credential.routingOwner(lease) },
        .faults = run.shared.probes.transferFaults(),
        .response_workspace_bytes = if (owner.purpose == .compaction) @sizeOf(PendingFailure) else 0,
    }, &retained_response) catch |err| {
        request.deinit(run.shared.io, run.scratch_budget.?);
        if (retained_response) |retained| {
            run.slots.moveSlot(run.shared.lifecycle, slot, .named_scratch, .{
                .token = token,
                .owner = retained,
            });
            run.shared.lifecycle.retainDispatchFence("response scratch unlink", err);
            return;
        }
        stderr.print("rui: provider preparation failed for operation {d}: {s}\n", .{ binding.operation_id, @errorName(err) });
        if (err == error.ResponseCaptureAcquisitionFailed) {
            settleUnansweredFailure(run, token, binding, "response_capture_failed", .{ .renewal = renewal, .primary = .{ .cause = .{ .storage = .unavailable }, .effect = .excluded }, .capture = .failed }, .ordinary);
        } else {
            run.shared.lifecycle.fenceDispatch("provider preparation", err);
        }
        run.release(slot);
        return;
    };
    if (lease) |held| if (active.transfer.allowanceEpoch()) |epoch| run.shared.usage.nameAccount(request.provider, epoch, held.accountEmail());
    run.shared.probes.noteTransferStarted();
    run.shared.probes.holdAt(.{ .model_launch = binding });
    const ticket = launchTicket(run, &binding.session, "dispatch handoff", false) orelse {
        active.transfer.deinit();
        run.release(slot);
        return;
    };
    switch (gatedLaunch(run, slot, parkedLaunch(run, ticket, "dispatch handoff", null))) {
        .wait => {
            run.slots.setLaunchTicket(slot, ticket);
            run.shared.probes.traceOperation("model_parked", binding);
        },
        .launch => _ = handOffRequest(run, reactor, slot, ticket),
        .discard => {
            active.transfer.deinit();
            run.release(slot);
        },
    }
}

fn advanceDurableLaunches(run: *Run, reactor: ?*provider.Reactor) bool {
    var moved = false;
    if (comptime test_pause.enabled) moved = releaseHeldResults(run);
    var walk = run.slots.each(.launching);
    while (walk.next()) |slot| {
        if (run.homes.len != 0 and !run.shared.store.bindTo(&slot.provider.owner.binding.session).available()) continue;
        const ticket = slot.provider.awaiting_sync.?;
        switch (gatedLaunch(run, slot, parkedLaunch(run, ticket, "dispatch handoff", null))) {
            .wait => {},
            .launch => moved = handOffRequest(run, reactor.?, slot, ticket) or moved,
            .discard => {
                slot.provider.transfer.deinit();
                run.release(slot);
                moved = true;
            },
        }
    }
    return moved;
}

fn submitRequest(run: *Run, reactor: *provider.Reactor, slot: *ExecutionSlot, ticket: store_module.Ticket) !void {
    const lifecycle = run.shared.lifecycle;
    const independent_home = run.homes.len != 0;
    if (independent_home) try lifecycle.tryLaunch();
    defer if (independent_home) lifecycle.endLaunch();
    const owner = &slot.provider.owner;
    try run.shared.store.withDispatchHandoff(owner.binding, owner.watch, ticket, .{ .run = run, .reactor = reactor, .slot = slot }, struct {
        fn handoff(context: anytype) !void {
            if (context.run.homes.len != 0) return context.reactor.submit(&context.slot.provider.transfer, context, consume);
            try context.run.shared.lifecycle.withEffectLaunch(context, launch);
        }

        fn consume(context: anytype) !void {
            try context.run.slots.authorizeLaunch(context.slot, .now(context.run.shared.io, .awake));
        }

        fn launch(context: anytype) !void {
            try consume(context);
            context.reactor.launch(&context.slot.provider.transfer);
        }
    }.handoff);
}

fn handOffRequest(run: *Run, reactor: *provider.Reactor, slot: *ExecutionSlot, ticket: store_module.Ticket) bool {
    const active = &slot.provider;
    const binding = active.owner.binding;
    run.shared.probes.traceOperation("model_durable", binding);
    submitRequest(run, reactor, slot, ticket) catch |err| {
        if (run.shared.lifecycle.retryLaunch(err)) {
            if (active.awaiting_sync == null) run.slots.setLaunchTicket(slot, ticket);
            return false;
        }
        active.transfer.deinit();
        switch (execution.modelDecision(.{ .handoff_failed = if (err == error.HostDispatchSuppressed)
            .suppressed
        else if (err == error.SupersededByControl)
            .superseded
        else
            .unexpected })) {
            .abandon => if (err == error.SupersededByControl) {
                run.shared.probes.traceOperation("canonical_handoff_superseded", binding);
            },
            .fence => {
                stderr.print("rui: provider launch failed for operation {d}: {s}\n", .{ binding.operation_id, @errorName(err) });
                run.callUnsaved(&binding.session, "dispatch handoff", err);
            },
            else => unreachable,
        }
        run.release(slot);
        return true;
    };
    if (active.awaiting_sync != null) run.slots.setLaunchTicket(slot, null);
    run.shared.probes.traceOperation("transport_handoff_committed", binding);
    return true;
}

fn completeTransfer(
    run: *Run,
    workspace: *Workspace,
    slot: *ExecutionSlot,
    completion: provider.Completion,
    pending: *?SettleEntry,
) void {
    const active = &slot.provider;
    const owner = active.owner;
    const error_response = classifyArrival(run, workspace, active, completion);
    if (error_response == .unreadable) stderr.print("rui: provider error capture unreadable for operation {d}: {s}\n", .{ active.owner.binding.operation_id, @errorName(error_response.unreadable) });
    observeCompletion(run, active, completion);
    defer run.shared.probes.traceOperation("provider_completion_serviced", owner.binding);
    var answered_response: ?provider.SealedResponse = null;
    defer retireAnsweredResponse(&answered_response);
    const http_status: ?u16 = switch (completion.outcome) {
        .transport_finished => |evidence| status: {
            if (evidence.disposition.answered()) answered_response = active.transfer.takeResponse();
            break :status evidence.http_status;
        },
        else => null,
    };
    const decision = execution.transferDecision(completion.outcome, error_response, active.transfer.rateLimit());
    var code_buffer: [96]u8 = undefined;
    var diagnostic_buffer: [512]u8 = undefined;
    const diagnostic = execution.quotaDetail(decision, &diagnostic_buffer);
    var evidence: diagnostics.Evidence = .{ .renewal = owner.renewal, .primary = provider_facts.classify(completion.fact, error_response), .capture = if (completion.outcome == .response_capture_failed) .failed else .empty };
    if (answered_response) |*response| {
        evidence.capture = retainFailedResponse(run, .{ .file = response.file, .length = response.length, .transfer = .complete }, .{
            .binding = owner.binding,
            .code = transferFailureCode(active.rejection, decision.fail, &code_buffer),
            .diagnostic = diagnostic,
            .http_status = http_status,
            .request_id = active.transfer.requestId(),
        });
    }
    const routed = active.transfer.routedTurn();
    switch (decision) {
        .interpret_output => return interpretTransfer(run, workspace, slot, routed, http_status.?, pending),
        .fence_request_source => run.shared.lifecycle.fenceDispatch("request scratch read", error.RequestScratchReadFailed),
        .fail => |failure| {
            switch (failTransfer(run, workspace.provider_failure.report, slot, completion.outcome, failure, routed, diagnostic, &answered_response, &code_buffer, evidence)) {
                .moved_on => return,
                .retire => {
                    slot.provider.transfer.deinit();
                    retireAnsweredResponse(&answered_response);
                    run.release(slot);
                    return;
                },
            }
        },
    }
    active.transfer.deinit();
    retireAnsweredResponse(&answered_response);
    run.release(slot);
}

fn observeCompletion(run: *Run, active: *ProviderSlot, completion: provider.Completion) void {
    if (active.transfer.allowance) |observation| {
        run.shared.usage.record(.{ .headers = observation });
        if (run.shared.probes.hooks.observe_allowance) server_host.writeAllowance(run.shared.allowance_diagnostic, observation);
    }
    run.shared.probes.traceCompletionQueue(completion.queued_after, active.owner.binding);
    if (run.settings.providers.anySignIn()) run.shared.probes.traceTransfer(&active.transfer, active.owner.binding);
}

fn classifyArrival(run: *Run, workspace: *Workspace, active: *ProviderSlot, completion: provider.Completion) execution.ErrorResponse {
    const evidence = switch (completion.outcome) {
        .transport_finished => |evidence| evidence,
        else => return .ordinary,
    };
    if (!evidence.disposition.answered()) return .ordinary;
    const response = active.transfer.capturedResponse();
    return model_adapter.interpretErrorResponse(&workspace.decode, active.transfer.codec(), active.transfer.request.effort_input, run.shared.io, response.file, response.length, evidence.http_status, active.refusals, &workspace.provider_failure);
}

fn observePause(run: *Run, at: enum { arrival, service }, name: []const u8, decision: execution.TransferDecision) void {
    if ((run.homes.len != 0) != (at == .arrival)) return;
    switch (decision) {
        .interpret_output => run.shared.store.changePauses(.{ .lift = name }),
        .fail => |failure| {
            const plan = execution.failurePlan(failure, .{ .routed = name, .may_refresh = false, .words = null });
            if (plan.pause) |pause| pauseRateLimited(run, pause.connection, pause.delay);
        },
        .fence_request_source => {},
    }
}

fn interpretTransfer(run: *Run, workspace: *Workspace, slot: *ExecutionSlot, routed: ?provider.TurnStateKey, http_status: u16, pending: *?SettleEntry) void {
    switch (interpretCompletion(run, workspace, &slot.provider, http_status)) {
        .finished => |completed| finishTransfer(run, workspace, slot, routed, completed, http_status),
        .settle_on => |lane| pushSettlement(run, workspace, slot, routed, lane, pending),
    }
}

fn finishTransfer(run: *Run, workspace: *Workspace, slot: *ExecutionSlot, routed: ?provider.TurnStateKey, completed: SuccessfulCompletion, http_status: u16) void {
    const owner = slot.provider.owner;
    recordModelOutcome(run.shared, routed, owner.model, completed.model);
    if (routed) |key| observePause(run, .service, key.provider.slice(), .interpret_output);
    var next = completed.next;
    switch (next) {
        .cleanup => run.release(slot),
        .rejected => |*rejected| completeRejectedTransfer(run, workspace, slot, rejected, http_status),
        .named_scratch => |scratch| run.slots.moveSlot(run.shared.lifecycle, slot, .named_scratch, .{ .token = owner.token, .owner = scratch }),
    }
}

fn failTransfer(
    run: *Run,
    report: failure_report.Report,
    slot: *ExecutionSlot,
    outcome: transport_policy.TransferOutcome,
    failure: execution.TransferFailure,
    routed: ?provider.TurnStateKey,
    diagnostic: ?[]const u8,
    answered_response: *?provider.SealedResponse,
    code_buffer: *[96]u8,
    observation: diagnostics.Evidence,
) TransferEnd {
    const active = &slot.provider;
    const owner = active.owner;
    const code = transferFailureCode(active.rejection, failure, code_buffer);
    recordModelOutcome(run.shared, routed, owner.model, modelOutcome(code));
    const routed_name = if (routed) |key| key.provider.slice() else null;
    const plan = execution.failurePlan(failure, .{
        .routed = routed_name,
        .may_refresh = active.rejection == .refresh_once,
        .words = transport_policy.unansweredWords(outcome),
    });
    if (plan.pause) |pause| observePause(run, .service, pause.connection, .{ .fail = failure });
    const disposition = failureClass(run.settings.limits, failure.kind, failure.retry_after_ms, failure.retry_after_deadline_ms);
    const unanswered = switch (plan.settle) {
        .answered => |answered| return settleAnswered(run, report, slot, answered, code, diagnostic, disposition, answered_response, observation),
        .unanswered => |unanswered| unanswered,
    };
    var evidence = observation;
    const partial = active.transfer.capturedResponse();
    if (execution.partialEnding(partial.length, outcome == .response_capture_failed)) |ending| evidence.capture = retainFailedResponse(run, .{
        .file = partial.file,
        .length = partial.length,
        .transfer = ending,
    }, .{ .binding = owner.binding, .code = code, .request_id = active.transfer.requestId() });
    const record: store_module.ModelFailure = if (unanswered.words) |words|
        .{ .unanswered = .{ .code = code, .report = unansweredReport(routed_name, words) } }
    else
        .{ .uncorrelated = code };
    settleFailure(run, owner.token, owner.binding, record.withEvidence(evidence), disposition);
    return .retire;
}

const TransferEnd = enum { retire, moved_on };

fn settleAnswered(
    run: *Run,
    report: failure_report.Report,
    slot: *ExecutionSlot,
    plan: execution.FailurePlan.Answered,
    code: []const u8,
    diagnostic: ?[]const u8,
    disposition: store_module.ModelFailureClass,
    answered_response: *?provider.SealedResponse,
    evidence: diagnostics.Evidence,
) TransferEnd {
    const active = &slot.provider;
    const owner = active.owner;
    const answered: AnsweredAttempt = .init(owner, &active.transfer);
    const record: store_module.ModelFailure = if (plan.rejected)
        answered.rejection(code, diagnostic.?, report)
    else
        .{ .correlated = .{ .code = code, .request_id = answered.request_id, .report = report } };
    const observed = record.withEvidence(evidence);
    if (plan.refresh_first and beginForcedRefresh(run, slot, &answered, report, active.rejection.refresh_once, answered_response, evidence, observed, disposition)) return .moved_on;
    if (beginOverflowFailure(run, owner, observed, disposition, &answered_response.*.?)) |pending| {
        if (!pending) return .retire;
        const response = answered_response.*.?;
        answered_response.* = null;
        active.transfer.deinit();
        run.slots.moveSlot(run.shared.lifecycle, slot, .model_failure_preparing, .{ .owner = owner, .response = response });
        return .moved_on;
    }
    settleFailure(run, owner.token, owner.binding, observed, disposition);
    return .retire;
}

fn unansweredReport(connection_name: ?[]const u8, words: []const u8) failure_report.Report {
    var line: [@import("connection.zig").max_name_bytes + 2 + 64]u8 = undefined;
    const text = if (connection_name) |name| std.fmt.bufPrint(&line, "{s}: {s}", .{ name, words }) catch words else words;
    return .ofMessage(text);
}

test "an unanswered failure's report names the connection that failed" {
    try std.testing.expectEqualStrings("openai: connection refused", unansweredReport("openai", "connection refused").message.text.slice());
    try std.testing.expectEqualStrings("connection refused", unansweredReport(null, "connection refused").message.text.slice());
}

fn pauseRateLimited(run: *Run, name: []const u8, delay: provider.RetryDelay) void {
    const now_ms = store_module.readUnixMilliseconds(run.shared.io) catch return;
    const until = retry_policy.restUntil(.{
        .waits_ms = run.settings.limits.retry_waits_ms,
        .retry_after_ms = delay.ms,
        .retry_after_deadline_ms = delay.deadline_ms,
    }, now_ms);
    run.shared.store.changePauses(.{ .pause = .{ .name = name, .until_ms = until } });
}

fn failureClass(
    limits: Limits,
    kind: execution.FailureKind,
    retry_after_ms: ?u64,
    retry_after_deadline_ms: ?i64,
) store_module.ModelFailureClass {
    return switch (kind) {
        .permanent => .ordinary,
        .effort_change_refused => .effort_change_refused,
        .context_overflow => .context_overflow,
        .temporary => .{ .retryable = .{
            .waits_ms = limits.retry_waits_ms,
            .retry_after_ms = retry_after_ms,
            .retry_after_deadline_ms = retry_after_deadline_ms,
        } },
    };
}

const RejectedCompletion = struct {
    response: provider.SealedResponse,
    request_id: protocol.Bounded(256),
};

const SuccessfulCompletion = struct {
    model: ModelOutcome,
    next: union(enum) {
        cleanup,
        rejected: RejectedCompletion,
        named_scratch: named_scratch.Owner,
    },
};

fn retainedScratchNext(retained: named_scratch.Owner) @FieldType(SuccessfulCompletion, "next") {
    return @unionInit(@FieldType(SuccessfulCompletion, "next"), "named_scratch", retained);
}

noinline fn completeRejectedTransfer(run: *Run, workspace: *Workspace, slot: *ExecutionSlot, rejected: *RejectedCompletion, http_status: u16) void {
    const owner = slot.provider.owner;
    const answered: AnsweredAttempt = .{ .owner = owner, .request_id = rejected.request_id };
    const response = &rejected.response;
    var response_owned = true;
    defer if (response_owned) response.deinit();
    const rejection = &workspace.interpretation.rejected;
    run.shared.probes.traceOperation("validation_failed", owner.binding);
    stderr.print("rui: provider output rejected for operation {d}: {s}\n", .{ owner.binding.operation_id, @errorName(rejection.reason) });
    var detail: [512]u8 = undefined;
    const diagnostic = rejection.format(&detail);
    const capture = retainFailedResponse(run, .{ .file = response.file, .length = response.length, .transfer = .complete }, answered.retention(rejection.code, diagnostic, http_status));
    const disposition = failureClass(run.settings.limits, rejection.kind, null, null);
    const cause = if (workspace.provider_failure.refusal) |refusal| provider_facts.refusalCause(refusal) else output_decode.failureCause(rejection.reason);
    const record = answered.rejection(rejection.code, diagnostic, workspace.provider_failure.report).withEvidence(answered.outputEvidence(cause, http_status, capture));
    if (beginOverflowFailure(run, owner, record, disposition, response)) |pending| {
        if (pending) {
            response_owned = false;
            run.slots.moveSlot(run.shared.lifecycle, slot, .model_failure_preparing, .{ .owner = owner, .response = response.* });
            return;
        }
    } else settleFailure(run, owner.token, owner.binding, record, disposition);
    response.deinit();
    response_owned = false;
    run.release(slot);
}

const Interpreted = union(enum) {
    finished: SuccessfulCompletion,
    settle_on: u8,
};

noinline fn interpretCompletion(run: *Run, workspace: *Workspace, active: *ProviderSlot, http_status: u16) Interpreted {
    const owner = active.owner;
    const structured_output = active.transfer.hasStructuredOutput();
    const answered: AnsweredAttempt = .init(owner, &active.transfer);
    const models = active.transfer.modelHeaders();
    const codec = active.transfer.codec();
    var response = active.transfer.takeResponse();
    active.transfer.deinit();
    var response_owned = true;
    var armed = false;
    defer if (response_owned) response.deinit();
    const rejected: failed_responses.Source = .{ .file = response.file, .length = response.length, .transfer = .complete };
    if (model_adapter.outputSchemaRejection(structured_output, response.length)) |rejection| {
        rejectOutputSchema(run, rejected, &answered, rejection, http_status);
        return .{ .finished = .{ .model = .none, .next = .cleanup } };
    }

    var metadata_name_buffer: [96]u8 = undefined;
    const metadata_name = named_scratch.NumericName.@"response-metadata".format(
        &metadata_name_buffer,
        owner.binding.operation_id,
        owner.binding.attempt_ordinal,
    ) catch unreachable;
    var retained_metadata: ?named_scratch.Owner = null;
    const metadata_budget = run.shared.retention.sharedBudget().narrowed(run.settings.limits.request_scratch_limit_bytes);
    var lane = laneOf(run, owner.binding);
    const scratch = laneScratch(workspace, lane, run.shared.probes.fails(.lane_scratch_map)) orelse fallback: {
        lane = lane_zero;
        break :fallback laneScratch(workspace, lane_zero, true).?;
    };
    scratch.startMetadata(
        run.shared.io,
        run.shared.lease.paths.scratch.slice(),
        metadata_name,
        metadata_budget,
        .{
            .unlink = run.shared.probes.fails(.response_metadata_unlink),
            .writes = run.shared.probes.fails(.response_metadata),
        },
        &retained_metadata,
    ) catch |err| return .{ .finished = scratchUnavailable(run, &answered, rejected, http_status, retained_metadata, err, .metadata) };
    defer if (!armed) scratch.endMetadata();
    var data_name_buffer: [96]u8 = undefined;
    const data_name = named_scratch.NumericName.response.format(&data_name_buffer, owner.binding.operation_id, owner.binding.attempt_ordinal) catch unreachable;
    var retained_data: ?named_scratch.Owner = null;
    scratch.startEventData(run.shared.io, run.shared.lease.paths.scratch.slice(), data_name, metadata_budget, &retained_data) catch |err|
        return .{ .finished = scratchUnavailable(run, &answered, rejected, http_status, retained_data, err, .data) };
    defer if (!armed) scratch.endEventData();
    run.shared.probes.traceOperation("validation_started", owner.binding);
    const operation = owner.decoded;
    output_decode.interpret(&workspace.interpret, codec, run.shared.io, response.file, response.length, &scratch.metadata, &scratch.event_data, operation, .{
        .openai = models.openai.slice(),
        .alternate = models.alternate.slice(),
    }, &workspace.provider_failure, &workspace.interpretation);
    const accepted = switch (workspace.interpretation) {
        .accepted => |*value| value,
        .rejected => {
            response_owned = false;
            return .{ .finished = .{
                .model = modelOutcome(workspace.interpretation.rejected.code),
                .next = .{ .rejected = .{ .response = response, .request_id = answered.request_id } },
            } };
        },
    };
    const validated = &accepted.output;
    run.shared.probes.traceOperation("validation_completed", owner.binding);
    run.shared.probes.holdAt(.{ .model_result = owner.binding });
    if (!run.slots.claimTerminalDelivery(owner.token)) return .{ .finished = .{ .model = .served, .next = .cleanup } };
    scratch.settlement = .{
        .source = validated.source,
        .source_length = validated.source_length,
        .metadata = scratch.metadata.file,
        .item_count = validated.item_count,
        .call_count = validated.call_count,
        .returned_effort = validated.returned_effort,
        .answer_item_ordinal = validated.answer_item_ordinal,
        .answer_length = validated.answer_length,
        .answer_digest = validated.answer_digest,
        .ending = validated.ending,
        .response_id = validated.evidence.response_id,
        .model_evidence = accepted.model_evidence,
        .request_id = answered.request_id,
    };
    scratch.arm(.{ .answered = answered, .http_status = http_status, .response = response });
    response_owned = false;
    armed = true;
    return .{ .settle_on = lane };
}

const SettleEntry = struct {
    slot: usize,
    output: store_module.ValidatedOutput,
    settling: Settling,
    metadata: output_format.OutputMetadataWriter,
    event_data: output_decode.EventData,
    cache: *LaneFiles,
    owner: AttemptOwner,
    routed: ?provider.TurnStateKey,
    trace: SettlementTrace,
    bash: ?execution.CustodyToken = null,
    bash_lane: u8 = 0,

    fn withdrawBash(entry: *SettleEntry, slots: *Slots) void {
        const token = entry.bash orelse return;
        slots.giveBack(&.{token});
        entry.bash = null;
    }

    fn close(entry: *SettleEntry) void {
        recycle(&entry.metadata, &entry.cache.metadata);
        recycle(&entry.event_data, &entry.cache.event_data);
        entry.settling.response.deinit();
    }

    fn recycle(writer: anytype, cache: *?std.Io.File) void {
        if (cache.* != null) return writer.deinit();
        cache.* = writer.file;
        endReply(writer, cache);
    }
};

fn pushSettlement(run: *Run, workspace: *Workspace, slot: *ExecutionSlot, routed: ?provider.TurnStateKey, lane: u8, pending: *?SettleEntry) void {
    const owner = slot.provider.owner;
    std.debug.assert(pending.* == null);
    const scratch = laneScratch(workspace, lane, true).?;
    pending.* = .{
        .slot = run.slots.indexOf(slot),
        .output = scratch.settlement,
        .settling = scratch.settling.?,
        .metadata = scratch.metadata,
        .event_data = scratch.event_data,
        .cache = scratch.files,
        .owner = owner,
        .routed = routed,
        .trace = SettlementTrace.init(run.shared.probes, owner.binding),
    };
    scratch.files.* = .{};
    scratch.idle();
}

fn settleItemOf(run: *Run, workspace: *Workspace, entry: *SettleEntry) store_module.Store.SettleItem {
    return .{
        .binding = entry.owner.binding,
        .output = &entry.output,
        .faults = run.shared.probes.storeFaults(.{ .model_output = entry.trace.storeTrace() }),
        .bash = bashReservationOf(run, workspace, entry),
    };
}

fn bashReservationOf(run: *Run, workspace: *Workspace, entry: *SettleEntry) @FieldType(store_module.Store.SettleItem, "bash") {
    const probes = run.shared.probes;
    const binding = entry.owner.binding;
    const decision = run.settlementBashCapacity(entry.output.call_count);
    const capacity = switch (decision) {
        .offer => |value| value,
        else => {
            probes.traceOperation(@tagName(decision), binding);
            return null;
        },
    };
    var free: [store_module.cohort_max]u8 = undefined;
    const lanes = reservedBashLanes(run, workspace, 1, &free);
    if (lanes.len == 0) {
        probes.traceOperation("bash_lane_unavailable", binding);
        return null;
    }
    if (!coverNextCall(run)) {
        probes.traceOperation("bash_cover_failed", binding);
        return null;
    }
    const lane = lanes[0];
    entry.bash = run.slots.take() orelse {
        probes.traceOperation("bash_offer_declined", binding);
        return null;
    };
    entry.bash_lane = lane;
    return .{
        .capacity = capacity,
        .timeout_ms = run.settings.bash_timeout_ms,
        .out = &workspace.bash_lanes.at(lane).input,
        .head = workspace.bash_lanes.head(lane),
    };
}

fn finishSettled(run: *Run, workspace: *Workspace, entry: *SettleEntry, result: store_module.BashAdmissions.Answer) void {
    const outcome = settledOutcome(run, workspace, entry, result);
    entry.close();
    recordModelOutcome(run.shared, entry.routed, entry.owner.model, outcome);
    if (entry.routed) |key| observePause(run, .service, key.provider.slice(), .interpret_output);
    run.release(run.slots.at(entry.slot));
}

fn settledOutcome(run: *Run, workspace: *Workspace, entry: *SettleEntry, result: store_module.BashAdmissions.Answer) ModelOutcome {
    const attempt = bashSettled(run, entry, result) catch |err| return settlementFailed(run, entry, err);
    run.shared.probes.traceOperation("model_settlement_committed", entry.owner.binding);
    if (attempt) |queued| {
        queueBashAttempt(run, entry.bash_lane, queued);
        _ = startOldestBash(run, workspace);
    }
    return .served;
}

fn bashSettled(run: *Run, entry: *SettleEntry, result: store_module.BashAdmissions.Answer) !?action_attempt.Attempt {
    const token = entry.bash orelse {
        _ = try result;
        return null;
    };
    const attempt = try action_attempt.attachSettled(run.execution.attempts(run.shared.store, run.shared.probes, run.settings.background_after_ms), token, bash_labels, result);
    run.shared.probes.traceOperation(if (attempt != null) "bash_direct" else "bash_offer_declined", entry.owner.binding);
    return attempt;
}

fn settlementFailed(run: *Run, entry: *SettleEntry, err: anyerror) ModelOutcome {
    const settling = &entry.settling;
    const answered = &settling.answered;
    const rejected = settling.rejected();
    const failure = execution.SettlementFailure.of(err);
    switch (failure) {
        .superseded => run.shared.probes.traceOperation("model_settlement_superseded", entry.owner.binding),
        .contradictory => rejectContradictoryOutput(run, rejected, answered, err, settling.http_status),
        .ask_again => saveImmediateFailure(run, entry.owner.binding, answered.rejection("summary_called_tool", "the summary called a tool", .empty).withEvidence(answered.outputEvidence(.{ .provider = .unsupported_output }, settling.http_status, .inapplicable)), .{ .retryable = .{ .waits_ms = run.settings.limits.retry_waits_ms } }),
        .damaged => saveImmediateFailure(run, entry.owner.binding, answered.rejection(model_adapter.preparationFailureCode(error.SessionDamaged), "the Session's saved data is damaged", .empty).withEvidence(answered.outputEvidence(.{ .storage = .unavailable }, settling.http_status, .inapplicable)), .ordinary),
        .fence => run.storeFailure("model output import", err),
    }
    return if (failure.provesModel()) .served else .none;
}

const ResponseScratch = enum {
    metadata,
    data,

    fn unlinkFence(self: ResponseScratch) []const u8 {
        return switch (self) {
            .metadata => "response metadata unlink",
            .data => "response data unlink",
        };
    }

    fn exhausted(self: ResponseScratch) []const u8 {
        return switch (self) {
            .metadata => "response_metadata_exhausted",
            .data => "response_data_exhausted",
        };
    }
};

fn scratchUnavailable(
    run: *Run,
    answered: *const AnsweredAttempt,
    rejected: failed_responses.Source,
    http_status: u16,
    retained: ?named_scratch.Owner,
    err: anyerror,
    scratch: ResponseScratch,
) SuccessfulCompletion {
    if (retained) |owner| {
        run.shared.lifecycle.retainDispatchFence(scratch.unlinkFence(), err);
        return .{ .model = .none, .next = retainedScratchNext(owner) };
    }
    stderr.print("rui: response {t} acquisition failed for operation {d}: {s}\n", .{ scratch, answered.owner.binding.operation_id, @errorName(err) });
    const capture = retainFailedResponse(run, rejected, answered.retention(scratch.exhausted(), null, http_status));
    settleFailure(run, answered.owner.token, answered.owner.binding, .{ .correlated = .{
        .code = scratch.exhausted(),
        .request_id = answered.request_id,
        .report = .empty,
        .evidence = answered.outputEvidence(.{ .storage = .unavailable }, http_status, capture),
    } }, .ordinary);
    return .{ .model = .none, .next = .cleanup };
}

noinline fn rejectOutputSchema(
    run: *Run,
    rejected: failed_responses.Source,
    answered: *const AnsweredAttempt,
    rejection: output_decode.Rejected,
    http_status: u16,
) void {
    var detail: [512]u8 = undefined;
    const diagnostic = rejection.format(&detail);
    const capture = retainFailedResponse(run, rejected, answered.retention(rejection.code, diagnostic, http_status));
    const record = answered.rejection(rejection.code, diagnostic, .empty).withEvidence(answered.outputEvidence(output_decode.failureCause(rejection.reason), http_status, capture));
    settleFailure(run, answered.owner.token, answered.owner.binding, record, .ordinary);
}

noinline fn rejectContradictoryOutput(
    run: *Run,
    rejected: failed_responses.Source,
    answered: *const AnsweredAttempt,
    err: anyerror,
    http_status: u16,
) void {
    const rejection: output_decode.Rejection = .{ .stage = .response, .byte_offset = rejected.length };
    var detail: [512]u8 = undefined;
    const diagnostic = rejection.format(err, &detail);
    const capture = retainFailedResponse(run, rejected, answered.retention("contradictory_provider_output", diagnostic, http_status));
    saveImmediateFailure(run, answered.owner.binding, answered.rejection("contradictory_provider_output", diagnostic, .empty).withEvidence(answered.outputEvidence(.{ .provider = .malformed_output }, http_status, capture)), .ordinary);
}

fn advanceRetainedCleanup(
    run: *Run,
    now: std.Io.Clock.Timestamp,
    retry_at: *std.Io.Clock.Timestamp,
) bool {
    if (now.raw.nanoseconds < retry_at.raw.nanoseconds) return false;
    retry_at.* = now.addDuration(.{ .raw = .fromMilliseconds(100), .clock = .awake });
    var made_progress = false;
    inline for (.{ .bash_prepared_cleanup, .named_scratch }) |kind| {
        var walk = run.slots.each(kind);
        while (walk.next()) |slot| switch (slot.*) {
            .bash_prepared_cleanup => |*retained| {
                if (run.awaitingFailure(.of(retained.binding))) continue;
                retained.cleanup.cleanup(bashScratch(run)) catch continue;
                const closing = retained.closing;
                run.slots.moveSlot(run.shared.lifecycle, slot, .free, {});
                closing.finish();
                made_progress = true;
            },
            .named_scratch => |*retained| {
                _ = retained.owner.reclaim(run.shared.lease.paths.scratch.slice()) catch continue;
                run.slots.moveSlot(run.shared.lifecycle, slot, .free, {});
                made_progress = true;
            },
            else => {},
        };
    }
    return made_progress;
}

fn releaseSlots(run: *Run, workspace: *Workspace) void {
    var dropped: usize = 0;
    for (0..run.slots.status().len) |index| {
        if (releaseSlot(run, workspace, run.slots.at(index), .shutdown)) dropped += 1;
    }
    if (dropped != 0) reportDroppedStreams(run, dropped);
}

fn reportDroppedStreams(run: *Run, dropped: usize) void {
    if (run.shared.lifecycle.retainedCause()) |cause| {
        stderr.print("rui: dropped {d} live model streams on shutdown after {s} failure: {s}\n", .{ dropped, cause.phase.slice(), cause.detail.slice() });
        return;
    }
    stderr.print("rui: dropped {d} live model streams on shutdown\n", .{dropped});
}

fn releaseSlot(run: *Run, workspace: *Workspace, slot: *ExecutionSlot, why: Release) bool {
    const cleanup = run.slots.cancel(slot, why, &run.shared);
    defer releaseIdleLanes(run, workspace);
    switch (cleanup) {
        .done => {},
        .dropped_transfer => return true,
        .cancel_preparation => {
            if (!slot.model_preparing.queued) scratchOf(run, workspace, slot.model_preparing.binding).?.model_preparation.cancel();
            run.release(slot);
        },
        .drop_auth_request => {
            scratchOf(run, workspace, slot.model_authenticating.owner.binding).?.model_preparation.request.deinit(run.shared.io, run.scratch_budget.?);
            run.release(slot);
        },
        .discard_bash => discardBashResources(run, slot, takeBashPreparing(slot, workspace)),
    }
    return false;
}

fn shutdownExecution(run: *Run, workspace: *Workspace) void {
    releaseSlots(run, workspace);
    if (comptime test_pause.enabled) run.shared.probes.reach(.host_shutdown_signalled, .{});
    var retained_cleanup_at = std.Io.Clock.Timestamp.now(run.shared.io, .awake);
    while (run.slots.status().occupied != 0) {
        run.shared.lifecycle.resetDispatchWake();
        var made_progress = advanceBash(run, workspace, .now(run.shared.io, .awake));
        const now = std.Io.Clock.Timestamp.now(run.shared.io, .awake);
        made_progress = advanceRetainedCleanup(run, now, &retained_cleanup_at) or made_progress;
        if (!made_progress) awaitDispatchWake(run, 100);
    }
}

const AnsweredAttempt = struct {
    owner: AttemptOwner,
    request_id: protocol.Bounded(256),

    fn init(owner: AttemptOwner, transfer: *const provider.Transfer) AnsweredAttempt {
        var request_id: protocol.Bounded(256) = .{};
        request_id.set(transfer.requestId()) catch unreachable;
        return .{ .owner = owner, .request_id = request_id };
    }

    fn rejection(self: *const AnsweredAttempt, code: []const u8, diagnostic: []const u8, report: failure_report.Report) store_module.ModelFailure {
        return .{ .rejected = .{ .code = code, .diagnostic = diagnostic, .request_id = self.request_id, .report = report } };
    }

    fn outputEvidence(self: *const AnsweredAttempt, cause: diagnostics.Cause, status: u16, capture: diagnostics.Capture) diagnostics.Evidence {
        return .{ .primary = .{ .cause = cause, .effect = .answered, .status = if (status >= 100 and status <= 599) status else null }, .capture = capture, .renewal = self.owner.renewal };
    }

    fn retention(self: *const AnsweredAttempt, code: []const u8, diagnostic: ?[]const u8, http_status: u16) failed_responses.Failure {
        return .{
            .binding = self.owner.binding,
            .code = code,
            .diagnostic = diagnostic,
            .http_status = http_status,
            .request_id = self.request_id.slice(),
        };
    }
};

fn retainFailedResponse(run: *Run, source: failed_responses.Source, failure: failed_responses.Failure) diagnostics.Capture {
    if (source.length == 0) return .empty;
    const store_dir = run.settings.failed_response_store orelse return .disabled;
    var capture: diagnostics.Capture = .failed;
    const status = status: {
        var dir = failed_responses.open(run.shared.io, store_dir) catch |err| break :status err;
        defer dir.close(run.shared.io);
        const retained = failed_responses.retain(run.shared.io, dir, .{}, source, failure) catch |err| break :status err;
        capture = switch (retained.status) {
            .complete => .complete,
            .partial => .partial,
            .omitted => .omitted,
        };
        break :status retained.omission orelse return capture;
    };
    stderr.print("rui: failed response for operation {d} attempt {d} not retained ({s}); its saved failure is unchanged\n", .{
        failure.binding.operation_id, failure.binding.attempt_ordinal, @errorName(status),
    });
    return capture;
}

test "response capture reports disabled empty complete interrupted omitted and failed retention" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var run: Run = undefined;
    run.shared.io = io;
    run.settings.failed_response_store = null;
    const file = try tmp.dir.createFile(io, "body", .{ .read = true });
    defer file.close(io);
    try file.writeStreamingAll(io, "fixture");
    const failure: failed_responses.Failure = .{ .binding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 1, .attempt_ordinal = 1 }, .code = "provider_http_400" };
    var source: failed_responses.Source = .{ .file = file, .length = 7, .transfer = .complete };
    try std.testing.expectEqual(diagnostics.Capture.disabled, retainFailedResponse(&run, source, failure));
    run.settings.failed_response_store = tmp.dir;
    try std.testing.expectEqual(diagnostics.Capture.complete, retainFailedResponse(&run, source, failure));
    source.transfer = .interrupted;
    try std.testing.expectEqual(diagnostics.Capture.partial, retainFailedResponse(&run, source, failure));
    source.length = 8;
    try std.testing.expectEqual(diagnostics.Capture.omitted, retainFailedResponse(&run, source, failure));
    var blocked = std.testing.tmpDir(.{});
    defer blocked.cleanup();
    const blocker = try blocked.dir.createFile(io, "diagnostics", .{});
    blocker.close(io);
    run.settings.failed_response_store = blocked.dir;
    try std.testing.expectEqual(diagnostics.Capture.failed, retainFailedResponse(&run, source, failure));
    source.length = 0;
    try std.testing.expectEqual(diagnostics.Capture.empty, retainFailedResponse(&run, source, failure));
}

fn failedAtProviderPrepare(
    run: *Run,
    slot: *ExecutionSlot,
    token: execution.CustodyToken,
    binding: store_module.AttemptBinding,
    request: *provider.PreparedRequest,
    renewal: ?diagnostics.Fact,
) bool {
    if (!run.shared.probes.fails(.provider_prepare)) return false;
    request.deinit(run.shared.io, run.scratch_budget.?);
    settleUnansweredFailure(run, token, binding, "provider_transport_failure", .{ .renewal = renewal, .primary = .{ .cause = .{ .transport = .unknown }, .effect = .excluded }, .capture = .inapplicable }, failureClass(run.settings.limits, .temporary, null, null));
    run.release(slot);
    return true;
}

fn settleUnansweredFailure(
    run: *Run,
    token: execution.CustodyToken,
    binding: store_module.AttemptBinding,
    code: []const u8,
    evidence: diagnostics.Evidence,
    disposition: store_module.ModelFailureClass,
) void {
    const failure: store_module.ModelFailure = .{ .uncorrelated = code };
    settleFailure(run, token, binding, failure.withEvidence(evidence), disposition);
}

fn settleFailure(
    run: *Run,
    token: execution.CustodyToken,
    binding: store_module.AttemptBinding,
    failure: store_module.ModelFailure,
    disposition: store_module.ModelFailureClass,
) void {
    if (!run.slots.claimTerminalDelivery(token)) return;
    saveImmediateFailure(run, binding, failure, disposition);
}

const FailureSave = enum { finished, prepare_floor };

fn saveFailure(
    run: *Run,
    binding: store_module.AttemptBinding,
    failure: store_module.ModelFailure,
    disposition: store_module.ModelFailureClass,
    floor: ?*const store_module.HistoryFloorPreparation,
) FailureSave {
    const settled = run.shared.store.settleModelAttemptFailurePrepared(
        binding,
        failure,
        disposition,
        run.shared.probes.storeFaults(.model_failure),
        if (floor) |f| f.completedFloor() else null,
    ) catch |err| {
        run.callUnsaved(&binding.session, "model failure save", err);
        return .finished;
    };
    if (!settled) return .prepare_floor;
    return .finished;
}

fn saveImmediateFailure(run: *Run, binding: store_module.AttemptBinding, failure: store_module.ModelFailure, disposition: store_module.ModelFailureClass) void {
    if (run.homes.len != 0) {
        const unit = &run.homeOf(&binding.session).unit;
        unit.queueFailure(run.shared.allocator, .{ .model = .{
            .binding = binding,
            .failure = failure,
            .disposition = disposition,
            .faults = run.shared.probes.storeFaults(.model_failure),
        } }) catch |err| run.storeFailure("model failure delivery", err);
        return;
    }
    if (saveFailure(run, binding, failure, disposition, null) == .prepare_floor)
        run.shared.lifecycle.fenceDispatch("model failure preparation", error.MissingOverflowPreparation);
}

fn beginOverflowFailure(
    run: *Run,
    owner: AttemptOwner,
    failure: store_module.ModelFailure,
    disposition: store_module.ModelFailureClass,
    response: *provider.SealedResponse,
) ?bool {
    if (run.homes.len != 0 or owner.purpose != .compaction or disposition != .context_overflow) return null;
    if (!run.slots.claimTerminalDelivery(owner.token)) return false;
    if (saveFailure(run, owner.binding, failure, disposition, null) == .finished) return false;
    response.state(PendingFailure).init(owner.binding.operation_id, failure);
    return true;
}

fn advancePendingFailure(run: *Run) bool {
    const slot = run.slots.nextFailure() orelse return false;
    const active = &slot.model_failure_preparing;
    const owner = active.owner;
    const pending = active.response.state(PendingFailure);
    if (!run.shared.lifecycle.launchAllowed()) {
        active.deinit();
        run.release(slot);
        return true;
    }
    if (!pending.floor.ready) {
        _ = run.shared.store.advanceHistoryFloorFor(&owner.binding.session, &pending.floor) catch |err| {
            run.callUnsaved(&owner.binding.session, "overflow floor preparation", err);
            active.deinit();
            run.release(slot);
        };
        return true;
    }
    if (saveFailure(run, owner.binding, pending.value(), .context_overflow, &pending.floor) == .finished) {
        active.deinit();
        run.release(slot);
    } else {
        pending.floor.deinit();
        pending.floor.init(owner.binding.operation_id);
    }
    return true;
}

test "model retry and inactivity defaults match the owning resource contract" {
    try std.testing.expectEqual([3]u64{ 2_000, 4_000, 8_000 }, retry_policy.default_waits_ms);
    try std.testing.expectEqual(@as(u64, 4), retry_policy.maximum_attempts);
    try std.testing.expectEqual(@as(i64, 5 * 60), (Limits{}).provider_inactivity_seconds);
}

test "cancelled authentication holds custody until the worker answers" {
    const credentials = @import("codex_credentials.zig");
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var worker = AuthWorker{ .io = io };
    const scratch = try std.testing.allocator.create(credentials.Scratch);
    defer std.testing.allocator.destroy(scratch);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try sign_in.install(io, tmp.dir, &path_buffer, scratch);
    defer auth.testing.release(&worker);
    for ([_]bool{ false, true }) |ready| {
        var records: [1]execution.CustodyRecord = @splat(.{});
        var host = Fixture{
            .io = io,
            .allocator = std.testing.allocator,
            .lease = undefined,
            .store = undefined,
        };
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, undefined);
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody }, .auth_worker = &worker };
        const token = execution_state.custody.reserve().?;
        var permit = store_module.DispatchPermit{ .binding = .{
            .session = "abcdef".*,
            .turn_id = 7,
            .operation_id = 19,
            .attempt_ordinal = 3,
        } };
        const binding = try execution_state.custody.attach(token, &permit);
        const output = try tmp.dir.createFile(io, "request", .{});
        try output.writeStreamingAll(io, "body");
        output.close(io);
        const input = try tmp.dir.openFile(io, "request", .{});
        try tmp.dir.deleteFile(io, "request");
        host.scratch_used.store(4, .release);
        run.scratch_budget = .{ .used = &host.scratch_used, .limit = 4 };
        var request: provider.PreparedRequest = .{
            .file = input,
            .length = 4,
            .charged = 4,
            .structured_output = false,
            .provider = provider_route.nameOf(.codex),
            .codec = .@"openai-responses/1",
            .headers = .{ .count = 0 },
        };
        var slot_entries: [1]Slots.Entry = undefined;
        run.slots.table = Slots.testSlots(&slot_entries, &.{.{ .model_authenticating = .{
            .owner = .{ .token = token, .binding = binding },
            .cancelled = true,
        } }});
        const slot = run.slots.at(0);
        defer if (slot.* == .model_authenticating) request.deinit(io, run.scratch_budget.?);
        var reactor: provider.Reactor = undefined;
        try std.testing.expect(worker.admit(.{ .job = .{ .acquire = .{ .path = path, .wire = .codex_device } } }));
        try std.testing.expect(!advanceAuthentication(&run, &reactor, .{ .slot = slot, .active = &slot.model_authenticating }, &request));
        try std.testing.expect(slot.* == .model_authenticating);
        try std.testing.expectEqual(@as(u64, 4), host.scratch_used.load(.acquire));
        try std.testing.expect(execution_state.custody.reserve() == null);
        if (ready) {
            try auth.testing.lease(&worker, credentials, path, scratch);
        } else auth.testing.stage(&worker, .{ .failed = .{ .err = error.AuthenticationFailed } });
        try std.testing.expect(advanceAuthentication(&run, &reactor, .{ .slot = slot, .active = &slot.model_authenticating }, &request));
        try std.testing.expect(slot.* == .free);
        try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
        try std.testing.expect(auth.testing.idle(&worker));
        const reused = execution_state.custody.reserve().?;
        try std.testing.expect(reused.generation != token.generation);
        try std.testing.expect(!execution_state.custody.claimTerminalDelivery(token));
        try execution_state.custody.releaseUnused(reused);
    }
}

test "definite signed-out listing and usage authentication drops only that connection's account and rejects obsolete replies" {
    const io = std.testing.io;
    const names = [_]connection.Name{ connection.Name.parse("work").?, connection.Name.parse("home").? };
    for ([_]bool{ false, true }) |listing| {
        var served: providers.Providers = .{};
        try served.table.set(names[0], .{
            .formats = .testingResponses("http://127.0.0.1:1/backend-api/codex/responses"),
            .credential = if (listing) .{ .chatgpt_plan = .{ .path = "/unused" } } else .{ .chatgpt_device = .{ .path = "/unused" } },
            .list = if (listing) .chatgpt_plan else null,
        });
        var host: Fixture = .{
            .io = io,
            .allocator = std.testing.allocator,
            .lease = undefined,
            .store = undefined,
            .providers = &served,
            .model_lists = .init(io, std.testing.allocator, &served),
        };
        defer host.model_lists.deinit();
        var parts: TestParts = undefined;
        parts.attach(&host, undefined);
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .slots = .{ .pool = undefined } };
        run.credentials = .{ .allocator = std.testing.allocator, .io = io };
        defer run.credentials.deinit();
        var states: turn_states_module.PerConnection = undefined;
        try states.init(&names, &host.usage, 1);
        defer states.deinit();
        try states.grow(1);
        var endpoints: provider.Endpoints = .{};
        try endpoints.set(names[0], served.get(names[0]).?.formats);
        var reactor: provider.Reactor = undefined;
        try reactor.initForTesting(std.testing.allocator, io, .{
            .endpoints = endpoints,
            .capacity = 1,
            .inactivity_seconds = 1,
            .observation = .{ .turn_state = states.sink() },
            .scratch_path = "/unused",
            .budget = .{ .used = &host.scratch_used, .limit = 1 },
            .credentials = &run.credentials,
        });
        defer reactor.deinit();
        const owner: provider.RoutingOwner = @splat(1);
        const before = reactor.bindOwner(names[0], owner);
        const sibling = reactor.bindOwner(names[1], owner);
        var scratch: [usage_fetch.parse_scratch_bytes]u8 = undefined;
        const body = "{\"rate_limit\":{\"primary_window\":{\"used_percent\":25,\"limit_window_seconds\":18000}}}";
        recordUsage(&run, names[0], before, .of("ada@example.com"), body, &scratch);
        recordUsage(&run, names[1], sibling, .of("bob@example.com"), body, &scratch);
        const old_fact = host.usage.fact(names[0]);
        const sibling_fact = host.usage.fact(names[1]);
        try std.testing.expectEqualStrings("ada@example.com", old_fact.account.slice());
        try std.testing.expectEqual(@as(f64, 25), old_fact.reading.?.primary.?.used_percent);
        states.get(names[0]).capture(1, before, "old-route");
        var worker: AuthWorker = .{ .io = io };
        const kind = listing_slot.ListingSlot.ofConnection(0);
        var work: ListingWork = .{ .fetch = undefined, .credential = null, .response = null };
        for ([_]anyerror{ error.FileNotFound, error.AccessDenied, error.InvalidRecord, error.RefreshRequestNotSent, error.RefreshRequiresLogin, error.RefreshTokenExpired }) |err| {
            work.auth = .requested;
            auth.testing.stage(&worker, .{ .failed = .{ .err = err } });
            try std.testing.expect(advanceListingAuthentication(&run, &reactor, &worker, kind, &work));
            try std.testing.expectEqualDeep(old_fact, host.usage.fact(names[0]));
        }
        work.auth = .requested;
        auth.testing.stage(&worker, .{ .failed = .{ .err = error.SignedOut } });
        try std.testing.expect(advanceListingAuthentication(&run, &reactor, &worker, kind, &work));
        try std.testing.expectEqualDeep(ConnectionUsage.Fact{}, host.usage.fact(names[0]));
        recordUsage(&run, names[0], before, .of("ada@example.com"), body, &scratch);
        states.get(names[0]).capture(1, before, "late-route");
        try std.testing.expectEqualDeep(ConnectionUsage.Fact{}, host.usage.fact(names[0]));
        const returning = reactor.bindOwner(names[0], owner);
        try std.testing.expect(returning != before);
        try std.testing.expectEqualStrings("", states.get(names[0]).replay(1, owner).value);
        recordUsage(&run, names[0], before, .of("ada@example.com"), body, &scratch);
        try std.testing.expectEqualDeep(ConnectionUsage.Fact{}, host.usage.fact(names[0]));
        recordUsage(&run, names[0], returning, .of("ada@example.com"), body, &scratch);
        try std.testing.expectEqualStrings("ada@example.com", host.usage.fact(names[0]).account.slice());
        try std.testing.expectEqual(@as(f64, 25), host.usage.fact(names[0]).reading.?.primary.?.used_percent);
        try std.testing.expectEqualDeep(sibling_fact, host.usage.fact(names[1]));
    }
}

fn expectSavedEvidence(storage: *store_module.Store, session: []const u8, binding: store_module.AttemptBinding, expected: ?diagnostics.Evidence) !void {
    const api = @import("diagnostic_read.zig");
    var request: api.Request = .{ .selector = .{ .one = .{ .model = .{ .operation = binding.operation_id, .attempt = binding.attempt_ordinal } } } };
    try request.session.set(session);
    var page: api.Page = undefined;
    try storage.readDiagnostics(&request, &page);
    if (expected) |value| {
        try std.testing.expectEqual(1, page.count);
        try std.testing.expect(page.rows[0].settled);
        try std.testing.expectEqualDeep(value, page.rows[0].evidence.?);
    } else try std.testing.expectEqual(0, page.count);
}

test "definite signed-out model authentication and refresh clear usage even after cancellation" {
    const io = std.testing.io;
    const names = [_]connection.Name{ connection.Name.parse("work").?, connection.Name.parse("home").? };
    for ([_]bool{ false, true }) |refreshing| {
        for ([_]bool{ false, true }) |cancelled| {
            for ([_]anyerror{ error.AccessDenied, error.SignedOut }) |err| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store_module.Store = undefined;
                try store_module.testingStoreWith(&.{ .engine = .sqlite }, &storage, &tmp, io, .{});
                defer storage.close() catch unreachable;
                const session = try store_module.testing.configureTestSession(&storage, "signed-out-config");
                try store_module.testingSubmitMessage(&storage, &tmp, "signed-out-message", "signed-out-message", session.slice(), "hello");
                var admitted = (try storage.admitNextModelAttempt(.{})).?;
                var host: Fixture = .{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
                var parts: TestParts = undefined;
                parts.attach(&host, undefined);
                var records: [1]execution.CustodyRecord = @splat(.{});
                var execution_state: execution_owner.Execution = undefined;
                execution_state.init(&records, null, &parts.lifecycle, &host.scratch_used, null);
                const phase: diagnostics.Fact = .{ .cause = .{ .credential = if (err == error.SignedOut) .login_required else .read }, .effect = .excluded };
                const observation: diagnostics.Evidence = if (refreshing) .{ .renewal = phase } else .{ .primary = phase, .capture = .inapplicable };
                var worker: AuthWorker = .{ .io = io };
                auth.testing.stage(&worker, .{ .failed = .{ .err = err, .evidence = observation } });
                var run: Run = .{
                    .shared = testing_parts.sharedOf(&host),
                    .settings = testing_parts.settingsOf(&host),
                    .execution = &execution_state,
                    .slots = .{ .pool = &execution_state.custody },
                    .auth_worker = &worker,
                    .scratch_budget = .{ .used = &host.scratch_used, .limit = 1 },
                };
                run.credentials = .{ .allocator = std.testing.allocator, .io = io };
                defer run.credentials.deinit();
                var states: turn_states_module.PerConnection = undefined;
                try states.init(&names, &host.usage, 1);
                defer states.deinit();
                var reactor: provider.Reactor = undefined;
                try reactor.initForTesting(std.testing.allocator, io, .{
                    .endpoints = .{},
                    .capacity = 1,
                    .inactivity_seconds = 1,
                    .observation = .{ .turn_state = states.sink() },
                    .scratch_path = "/unused",
                    .budget = run.scratch_budget.?,
                    .credentials = &run.credentials,
                });
                defer reactor.deinit();
                const epoch = reactor.bindOwner(names[0], @splat(1));
                const sibling = reactor.bindOwner(names[1], @splat(1));
                var scratch: [usage_fetch.parse_scratch_bytes]u8 = undefined;
                const body = "{\"rate_limit\":{\"primary_window\":{\"used_percent\":25,\"limit_window_seconds\":18000}}}";
                recordUsage(&run, names[0], epoch, .of("ada@example.com"), body, &scratch);
                recordUsage(&run, names[1], sibling, .of("bob@example.com"), body, &scratch);
                const before = host.usage.fact(names[0]);
                const sibling_before = host.usage.fact(names[1]);
                const token = execution_state.custody.reserve().?;
                const binding = try execution_state.custody.attach(token, &admitted.permit);
                var entries: [1]Slots.Entry = undefined;
                run.slots.table = Slots.testSlots(&entries, &.{if (refreshing) .{ .model_refreshing = .{
                    .owner = .{ .token = token, .binding = binding },
                    .refresh = .{ .source = .{ .path = "/unused", .wire = .codex_device, .refresh = .synthetic }, .generation = 1 },
                    .evidence = .{ .primary = provider_facts.answered(401), .capture = .empty },
                    .request_id = .{},
                    .name = names[0],
                    .requested = true,
                    .cancelled = cancelled,
                } } else .{ .model_authenticating = .{
                    .owner = .{ .token = token, .binding = binding },
                    .requested = true,
                    .cancelled = cancelled,
                } }});
                var request: provider.PreparedRequest = undefined;
                if (!refreshing) request = .{
                    .file = try tmp.dir.createFile(io, "request", .{ .read = true }),
                    .length = 0,
                    .charged = 0,
                    .structured_output = false,
                    .provider = names[0],
                    .codec = .@"openai-responses/1",
                    .headers = .{ .count = 0 },
                };
                var listings: listing_slot.ListingArray(ListingWork) = .initFill(.{ .fetch = undefined, .credential = null, .response = null });
                try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
                const expected: ConnectionUsage.Fact = if (err == error.SignedOut) .{} else before;
                try std.testing.expectEqualDeep(expected, host.usage.fact(names[0]));
                recordUsage(&run, names[0], epoch, .of("ada@example.com"), body, &scratch);
                if (err == error.SignedOut) try std.testing.expectEqualDeep(expected, host.usage.fact(names[0]));
                try std.testing.expectEqualDeep(sibling_before, host.usage.fact(names[1]));
                try execution_state.custody.checkFree(token);
                try std.testing.expect(host.lifecycle.launchAllowed());
                try expectSavedEvidence(&storage, session.slice(), binding, if (cancelled) null else if (refreshing)
                    .{ .primary = provider_facts.answered(401), .capture = .empty, .renewal = phase }
                else
                    .{ .primary = phase, .capture = .inapplicable });
                if (!cancelled) {
                    const code = if (err == error.SignedOut) "provider_sign_in_required" else "provider_authentication_backend_failed";
                    try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND resolution_code=?2", .{ binding.operation_id, code }));
                }
            }
        }
    }
}

test "a leased model list waits behind every model slot, and its lease always goes back" {
    const credentials = @import("codex_credentials.zig");
    const credential_policy = @import("codex_credential_policy.zig");
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(io, "private", .{ .permissions = .fromMode(0o700) });
    private.close(io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/private/chatgpt.json", .{root[0..root_len]});
    var record = credentials.Record{
        .generation = 0,
        .account_id = .{},
        .id_token = .{},
        .access_token = .{},
        .refresh_token = .{},
        .expires_at = 4_102_444_800,
        .refreshed_at = 1_750_000_000,
    };
    defer std.crypto.secureZero(u8, std.mem.asBytes(&record));
    try record.account_id.set("test-subject");
    try record.id_token.set("aaa.bbb.ccc");
    try record.access_token.set("test-plan-access");
    try record.refresh_token.set("test-refresh");
    try record.client_id.set(credential_policy.fixture_client_id);
    var worker = AuthWorker{ .io = io };
    const scratch = try std.testing.allocator.create(credentials.Scratch);
    defer std.testing.allocator.destroy(scratch);
    try credentials.install(path, &record, null, scratch);
    defer auth.testing.release(&worker);

    const models_url = "http://127.0.0.1:1/v1/models";
    var served: providers.Providers = .{};
    served.table.set(provider_route.nameOf(.codex), .{ .formats = .testingResponses("http://127.0.0.1:1/responses"), .credential = .{ .chatgpt_device = .{ .path = path, .refresh = .synthetic } } }) catch unreachable;
    served.table.set(provider_route.nameOf(.chatgpt), .{ .formats = .testingResponses("http://127.0.0.1:1/v1/responses"), .credential = .{ .chatgpt_plan = .{ .path = path, .refresh = .{ .fixture_endpoint = "http://127.0.0.1:1/token" } } }, .list = .chatgpt_plan }) catch unreachable;
    const plan_source = served.get(provider_route.nameOf(.chatgpt)).?.credential.signIn().?;
    const device_source = served.get(provider_route.nameOf(.codex)).?.credential.signIn().?;
    var records: [1]execution.CustodyRecord = @splat(.{});
    var host = Fixture{
        .io = io,
        .allocator = std.testing.allocator,
        .lease = undefined,
        .store = undefined,
        .providers = &served,
        .model_lists = .init(io, std.testing.allocator, &served),
    };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody }, .auth_worker = &worker };
    defer host.model_lists.deinit();
    var used: std.atomic.Value(u64) = .init(0);
    var urls: listing_slot.ListingArray(?[]const u8) = .initFill(null);
    const chatgpt = provider_route.nameOf(.chatgpt);
    const kind = served.listingSlot(chatgpt).?;
    urls.set(kind, models_url);
    run.credentials = .{ .allocator = std.testing.allocator, .io = io };
    defer run.credentials.deinit();
    var reactor: provider.Reactor = undefined;
    try reactor.init(std.testing.allocator, io, .{
        .endpoints = provider.builtInEndpoints(.{ .codex = "http://127.0.0.1:1/responses", .openai = null, .chatgpt = "http://127.0.0.1:1/v1/responses" }),
        .capacity = 1,
        .inactivity_seconds = 1,
        .scratch_path = "/nonexistent",
        .budget = .{ .used = &used, .limit = 1 },
        .credentials = &run.credentials,
        .listing_urls = urls,
    });
    defer reactor.deinit();
    var listings: listing_slot.ListingArray(ListingWork) = .initFill(.{ .fetch = undefined, .credential = null, .response = null });
    for (urls.values, &listings.values) |url, *work| work.url = url;
    const work = listings.getPtr(kind);
    defer endListing(&run, &reactor, kind, work);
    var request: provider.PreparedRequest = undefined;
    request.provider = provider_route.nameOf(.codex);
    const waiting: ExecutionSlot = .{ .model_authenticating = .{ .owner = .{ .token = undefined, .binding = undefined } } };
    var slot_entries: [1]Slots.Entry = undefined;
    run.slots.table = Slots.testSlots(&slot_entries, &.{waiting});

    _ = host.model_lists.request(.{ .live = chatgpt });
    _ = host.model_lists.takeWork();
    startListings(&run, &reactor, &listings);
    const initial_generation = work.generation.?;
    try std.testing.expectEqual(@as(?u64, initial_generation), host.model_lists.request(.{ .live = chatgpt }).generation);
    _ = host.model_lists.takeWork();
    startListings(&run, &reactor, &listings);
    try std.testing.expectEqual(@as(?u64, initial_generation), work.generation);
    try std.testing.expect(work.auth == .waiting and !reactor.listingPending());
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(run.slots.at(0).model_authenticating.requested and work.auth == .waiting);
    try std.testing.expectEqual(device_source, auth.testing.requested(&worker).acquire);
    try std.testing.expect(!advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(work.auth == .waiting);
    auth.testing.stage(&worker, .idle);
    run.slots.table.set(run.slots.at(0), .free);
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(work.auth == .requested);
    try std.testing.expectEqual(plan_source, auth.testing.requested(&worker).acquire);
    run.slots.table.set(run.slots.at(0), waiting);
    try std.testing.expect(!advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(!run.slots.at(0).model_authenticating.requested);
    auth.testing.stage(&worker, .{ .failed = .{ .err = error.SignedOut } });
    try std.testing.expect(host.model_lists.live.get(chatgpt).? == .pending);
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(work.auth == .none and auth.testing.idle(&worker) and !reactor.listingPending());
    try std.testing.expect(host.model_lists.live.get(chatgpt).? == .catalog_fallback);
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(run.slots.at(0).model_authenticating.requested);
    auth.testing.stage(&worker, .idle);
    run.slots.table.set(run.slots.at(0), .free);

    _ = host.model_lists.request(.{ .live = chatgpt });
    _ = host.model_lists.takeWork();
    startListings(&run, &reactor, &listings);
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try auth.testing.lease(&worker, credentials, path, scratch);
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(auth.testing.idle(&worker) and work.auth == .none);
    try std.testing.expect(reactor.listings.get(kind) != null and work.credential != null);
    try std.testing.expect(host.model_lists.live.get(chatgpt).? == .catalog_fallback);
    startListings(&run, &reactor, &listings);
    try std.testing.expect(work.auth == .none);
    listingFailed(&run, kind, work.generation, error.ListingCancelled);
    endListing(&run, &reactor, kind, work);

    work.url = "https://api.openai.com/v1/models";
    _ = host.model_lists.request(.{ .live = chatgpt });
    _ = host.model_lists.takeWork();
    startListings(&run, &reactor, &listings);
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try auth.testing.lease(&worker, credentials, path, scratch);
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(auth.testing.idle(&worker) and work.auth == .none and !reactor.listingPending());
    try std.testing.expect(work.credential == null and work.response == null);
    try std.testing.expect(host.model_lists.live.get(chatgpt).? == .catalog_fallback);
}

test "credential work frees a cancelled claim once the worker is idle and routes each refresh claim by its request" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var records: [1]execution.CustodyRecord = @splat(.{});
    var host = Fixture{
        .io = io,
        .allocator = std.testing.allocator,
        .lease = undefined,
        .store = undefined,
    };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
    var worker = AuthWorker{ .io = io };
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody }, .auth_worker = &worker };
    var listings: listing_slot.ListingArray(ListingWork) = .initFill(.{ .fetch = undefined, .credential = null, .response = null });
    var reactor: provider.Reactor = undefined;
    var slot_entries: [1]Slots.Entry = undefined;
    run.slots.table = Slots.testSlots(&slot_entries, &.{});
    const slot = run.slots.at(0);
    var permits: [3]store_module.DispatchPermit = @splat(.{ .binding = .{ .session = "abcdef".*, .turn_id = 7, .operation_id = 19, .attempt_ordinal = 3 } });
    const refresh: providers.Credential.Refresh = .{ .source = .{ .path = "/credential", .wire = .codex_device, .refresh = .synthetic }, .generation = 5 };

    const token = execution_state.custody.reserve().?;
    const binding = try execution_state.custody.attach(token, &permits[0]);
    const output = try tmp.dir.createFile(io, "request", .{});
    try output.writeStreamingAll(io, "body");
    output.close(io);
    const input = try tmp.dir.openFile(io, "request", .{});
    try tmp.dir.deleteFile(io, "request");
    host.scratch_used.store(4, .release);
    run.scratch_budget = .{ .used = &host.scratch_used, .limit = 4 };
    var request: provider.PreparedRequest = .{
        .file = input,
        .length = 4,
        .charged = 4,
        .structured_output = false,
        .provider = provider_route.nameOf(.codex),
        .codec = .@"openai-responses/1",
        .headers = .{ .count = 0 },
    };
    run.slots.table.set(slot, .{ .model_authenticating = .{ .owner = .{ .token = token, .binding = binding }, .cancelled = true } });
    auth.testing.stage(&worker, .in_use);
    try std.testing.expect(!advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(slot.* == .model_authenticating);
    try std.testing.expectEqual(@as(u64, 4), host.scratch_used.load(.acquire));
    auth.testing.stage(&worker, .idle);
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(slot.* == .free and auth.testing.idle(&worker));
    try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());

    const refreshing = execution_state.custody.reserve().?;
    const refreshing_binding = try execution_state.custody.attach(refreshing, &permits[1]);
    run.slots.table.set(slot, .{ .model_refreshing = .{ .owner = .{ .token = refreshing, .binding = refreshing_binding }, .refresh = refresh, .request_id = .{} } });
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(slot.model_refreshing.requested);
    try std.testing.expectEqualDeep(refresh, auth.testing.requested(&worker).refresh);
    slot.model_refreshing.cancelled = true;
    auth.testing.stage(&worker, .{ .refreshed = .{ .changed = true } });
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(slot.* == .free and auth.testing.idle(&worker));
    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());

    const abandoned = execution_state.custody.reserve().?;
    const abandoned_binding = try execution_state.custody.attach(abandoned, &permits[2]);
    run.slots.table.set(slot, .{ .model_refreshing = .{ .owner = .{ .token = abandoned, .binding = abandoned_binding }, .refresh = refresh, .request_id = .{}, .cancelled = true } });
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(slot.* == .free and auth.testing.idle(&worker));
    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
}

test "a credential result stays pending until its home is free and cancellation does not wait for it" {
    for ([_]bool{ false, true }) |cancel| {
        const mapped = try pages.Mapped(PendingOverflowFixture).map();
        defer mapped.unmap();
        const fixture = mapped.value;
        fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
        try fixture.init();
        defer fixture.deinit();
        const run = &fixture.run;
        _ = try fixture.admit(0, "credential-wait", false);
        const slot = run.slots.at(0);
        run.slots.moveSlot(run.shared.lifecycle, slot, .model_authenticating, .{ .owner = slot.model_preparing });
        var worker = AuthWorker{ .io = std.testing.io };
        run.auth_worker = &worker;
        defer run.auth_worker = null;
        auth.testing.stage(&worker, .{ .failed = .{ .err = error.RefreshRejected, .evidence = .{} } });
        var scratch_dir = std.testing.tmpDir(.{});
        defer scratch_dir.cleanup();
        fixture.host.scratch_used.store(4, .release);
        run.scratch_budget = fixture.budget();
        var request = try requestWithCharge(std.testing.io, &scratch_dir, 4);
        var reactor: provider.Reactor = undefined;

        var wake = try DispatchWake.init();
        defer wake.deinit();
        var registration: store_module.Store.DispatchRegistration = undefined;
        fixture.storage.attachDispatch(&registration, fixture.storage.lanes(), wake.sender());
        defer fixture.storage.detachDispatch(&registration);
        var link: LaneLink = .{ .unit = .{ .lane = &fixture.storage.lanes()[0] } };
        link.unit.attach(wake.sender());
        defer link.unit.detach();
        var links = [_]*LaneLink{&link};
        run.homes = &links;
        defer run.homes = &.{};
        defer link.unit.stop();
        try std.testing.expect(try link.unit.submit(.{ .survey = .{ .paused = false, .capacity = .fromFree(1, true) } }));

        const claim: AuthenticationClaim = .{ .slot = slot, .active = &slot.model_authenticating };
        try std.testing.expect(!advanceAuthentication(run, &reactor, claim, &request));
        try std.testing.expect(slot.* == .model_authenticating and !auth.testing.idle(&worker));
        if (cancel) {
            slot.model_authenticating.cancelled = true;
            try std.testing.expect(advanceAuthentication(run, &reactor, claim, &request));
            try std.testing.expect(slot.* == .free);
        }
        while (!link.unit.advance()) link.unit.awaitForTesting();
        try link.unit.completion().survey;
        if (cancel) continue;
        try std.testing.expect(advanceAuthentication(run, &reactor, claim, &request));
        try std.testing.expect(slot.* == .saving_failure);
        try std.testing.expect(try link.unit.startFailure(false));
        while (!link.unit.advance()) link.unit.awaitForTesting();
        try Home.finishFailure(run, link.unit.completion().failure);
        try std.testing.expect(slot.* == .free);
    }
}

fn sessionsOnBothLanes() [2]change_ring.Id {
    var sessions: [2]?change_ring.Id = .{ null, null };
    var counter: u16 = 0;
    while (sessions[0] == null or sessions[1] == null) : (counter += 1) {
        const candidate: change_ring.Id = .{ 'a', 'b', 'c', 'd', @truncate(counter >> 8), @truncate(counter) };
        const lane = store_slice.home(&candidate, 2);
        sessions[lane] = sessions[lane] orelse candidate;
    }
    return .{ sessions[0].?, sessions[1].? };
}

fn requestWithCharge(io: std.Io, tmp: *std.testing.TmpDir, charged: u64) !provider.PreparedRequest {
    const output = try tmp.dir.createFile(io, "request", .{});
    try output.writeStreamingAll(io, "body");
    output.close(io);
    const input = try tmp.dir.openFile(io, "request", .{});
    try tmp.dir.deleteFile(io, "request");
    return .{
        .file = input,
        .length = 4,
        .charged = charged,
        .structured_output = false,
        .provider = provider_route.nameOf(.codex),
        .codec = .@"openai-responses/1",
        .headers = .{ .count = 0 },
    };
}

test "each authentication claim signs with its own lane's request" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const mapped = try pages.Mapped(Workspace).map();
    defer mapped.unmap();
    const workspace = mapped.value;
    defer workspace.closeLanes(std.testing.io);
    var records: [2]execution.CustodyRecord = @splat(.{});
    var host = Fixture{
        .io = io,
        .allocator = std.testing.allocator,
        .lease = undefined,
        .store = undefined,
    };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
    var worker = AuthWorker{ .io = io };
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody }, .auth_worker = &worker, .lane_count = 2 };

    const sessions = sessionsOnBothLanes();
    var permits: [2]store_module.DispatchPermit = .{
        .{ .binding = .{ .session = sessions[0], .turn_id = 7, .operation_id = 19, .attempt_ordinal = 3 } },
        .{ .binding = .{ .session = sessions[1], .turn_id = 7, .operation_id = 19, .attempt_ordinal = 3 } },
    };
    const first_token = execution_state.custody.reserve().?;
    const first = try execution_state.custody.attach(first_token, &permits[0]);
    const second_token = execution_state.custody.reserve().?;
    const second = try execution_state.custody.attach(second_token, &permits[1]);
    var slot_entries: [2]Slots.Entry = undefined;
    run.slots.table = Slots.testSlots(&slot_entries, &.{
        .{ .model_authenticating = .{ .owner = .{ .token = first_token, .binding = first } } },
        .{ .model_authenticating = .{ .owner = .{ .token = second_token, .binding = second } } },
    });

    const requests: Requests = .{ .lanes = workspace };
    const first_slot = run.slots.at(0);
    const second_slot = run.slots.at(1);
    const first_claim: AuthenticationClaim = .{ .slot = first_slot, .active = &first_slot.model_authenticating };
    const second_claim: AuthenticationClaim = .{ .slot = second_slot, .active = &second_slot.model_authenticating };
    try std.testing.expect(requests.of(&run, first_claim) == &workspace.lane0.model_preparation.request);
    try std.testing.expect(requests.of(&run, second_claim) == &laneScratch(workspace, 1, false).?.model_preparation.request);
    try std.testing.expect(requests.of(&run, second_claim) != &workspace.lane0.model_preparation.request);
}

test "authentication on a nonzero lane takes and abandons its own request while lane 0 is idle or busy" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const mapped = try pages.Mapped(Workspace).map();
    defer mapped.unmap();
    const workspace = mapped.value;
    defer workspace.closeLanes(std.testing.io);
    var records: [2]execution.CustodyRecord = @splat(.{});
    var host = Fixture{
        .io = io,
        .allocator = std.testing.allocator,
        .lease = undefined,
        .store = undefined,
    };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
    var worker = AuthWorker{ .io = io };
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody }, .auth_worker = &worker, .lane_count = 2 };
    run.scratch_budget = .{ .used = &host.scratch_used, .limit = 16 };
    var listings: listing_slot.ListingArray(ListingWork) = .initFill(.{ .fetch = undefined, .credential = null, .response = null });
    var reactor: provider.Reactor = undefined;
    var slot_entries: [2]Slots.Entry = undefined;
    run.slots.table = Slots.testSlots(&slot_entries, &.{});
    const sessions = sessionsOnBothLanes();
    var permits: [3]store_module.DispatchPermit = .{
        .{ .binding = .{ .session = sessions[0], .turn_id = 7, .operation_id = 19, .attempt_ordinal = 3 } },
        .{ .binding = .{ .session = sessions[1], .turn_id = 7, .operation_id = 19, .attempt_ordinal = 3 } },
        .{ .binding = .{ .session = sessions[1], .turn_id = 7, .operation_id = 19, .attempt_ordinal = 4 } },
    };
    const lane_one = laneScratch(workspace, 1, false).?;

    lane_one.model_preparation.request = try requestWithCharge(io, &tmp, 3);
    host.scratch_used.store(3, .release);
    const taken_token = execution_state.custody.reserve().?;
    const taken = try execution_state.custody.attach(taken_token, &permits[1]);
    run.slots.table.set(run.slots.at(0), .{ .model_authenticating = .{ .owner = .{ .token = taken_token, .binding = taken }, .requested = true, .cancelled = true } });
    auth.testing.stage(&worker, .{ .failed = .{ .err = error.AccessDenied } });
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .lanes = workspace }, &listings));
    try std.testing.expect(run.slots.at(0).* == .free and auth.testing.idle(&worker));
    try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());

    const lane_zero_request = &workspace.lane0.model_preparation.request;
    lane_zero_request.* = try requestWithCharge(io, &tmp, 4);
    lane_one.model_preparation.request = try requestWithCharge(io, &tmp, 3);
    host.scratch_used.store(7, .release);
    const holder_token = execution_state.custody.reserve().?;
    const holder = try execution_state.custody.attach(holder_token, &permits[0]);
    run.slots.table.set(run.slots.at(0), .{ .model_preparing = .{ .token = holder_token, .binding = holder } });
    const abandoned_token = execution_state.custody.reserve().?;
    const abandoned = try execution_state.custody.attach(abandoned_token, &permits[2]);
    run.slots.table.set(run.slots.at(1), .{ .model_authenticating = .{ .owner = .{ .token = abandoned_token, .binding = abandoned }, .cancelled = true } });
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .lanes = workspace }, &listings));
    try std.testing.expect(run.slots.at(1).* == .free and auth.testing.idle(&worker));
    try std.testing.expectEqual(@as(u64, 4), host.scratch_used.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), execution_state.custody.occupied());

    lane_zero_request.deinit(io, run.scratch_budget.?);
    try execution_state.custody.detach(holder_token);
    try execution_state.custody.cleanupComplete(holder_token);
    run.slots.table.set(run.slots.at(0), .free);
    try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
}

test "HTTP error capture retires before execution custody" {
    const Boundary = struct {
        var slot: *ExecutionSlot = undefined;
        var custody: *execution.CustodyPool = undefined;
        var used: *std.atomic.Value(u64) = undefined;
        var response_fd: std.Io.File.Handle = -1;
        var closes: usize = 0;
        var retirement_observed: bool = false;

        fn close(userdata: ?*anyopaque, files: []const std.Io.File) void {
            for (files) |file| if (file.handle == response_fd) {
                std.debug.assert(slot.* == .provider);
                std.debug.assert(custody.occupied() == 1);
                closes += 1;
            };
            std.testing.io.vtable.fileClose(userdata, files);
        }

        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (slot.* == .free) {
                std.debug.assert(closes == 1);
                std.debug.assert(std.c.fcntl(response_fd, std.c.F.GETFD) < 0);
                std.debug.assert(used.load(.acquire) == 17);
                retirement_observed = true;
            }
            return std.testing.io.vtable.now(userdata, clock);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var vtable = std.testing.io.vtable.*;
    vtable.fileClose = Boundary.close;
    vtable.now = Boundary.now;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    const workspace = try pages.Mapped(Workspace).map();
    defer workspace.unmap();
    for (0..3) |kind| {
        var used: std.atomic.Value(u64) = .init(17);
        const budget = ScratchBudget{ .used = &used, .limit = 4096 };
        var records: [1]execution.CustodyRecord = @splat(.{});
        var host = Fixture{
            .io = io,
            .allocator = std.testing.allocator,
            .lease = undefined,
            .store = undefined,
        };
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, undefined);
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
        host_parts.probes.hooks = .{ .phase_trace = true };
        const token = execution_state.custody.reserve().?;
        var permit = store_module.DispatchPermit{ .binding = .{
            .session = "abcdef".*,
            .turn_id = 3,
            .operation_id = 7,
            .attempt_ordinal = 2,
        } };
        const binding = try execution_state.custody.attach(token, &permit);
        try std.testing.expect(execution_state.custody.claimTerminalDelivery(token));
        var slot_entries: [1]Slots.Entry = undefined;
        run.slots.table = Slots.testSlots(&slot_entries, &.{.{ .provider = .{ .owner = .{ .token = token, .binding = binding } } }});
        const slot = run.slots.at(0);
        Boundary.slot = slot;
        Boundary.custody = &execution_state.custody;
        Boundary.used = &used;
        Boundary.response_fd = -1;
        Boundary.closes = 0;
        Boundary.retirement_observed = false;
        const request_file = try tmp.dir.createFile(io, "request", .{ .read = true });
        try request_file.writeStreamingAll(io, "{}");
        try std.testing.expect(budget.charge(2));
        var credentials: provider.Credentials = .{ .allocator = std.testing.allocator, .io = io };
        defer credentials.deinit();
        var reactor: provider.Reactor = undefined;
        try reactor.init(std.testing.allocator, io, .{
            .credentials = &credentials,
            .endpoints = provider.builtInEndpoints(.{ .codex = "http://127.0.0.1:1/responses", .openai = null, .chatgpt = null }),
            .capacity = 1,
            .inactivity_seconds = 1,
            .scratch_path = root,
            .budget = budget,
        });
        defer reactor.deinit();
        var retained: ?named_scratch.Owner = null;
        try slot.provider.transfer.start(&reactor, &.{
            .file = request_file,
            .length = 2,
            .charged = 2,
            .structured_output = false,
            .provider = provider_route.nameOf(.codex),
            .codec = .@"openai-responses/1",
            .headers = .{ .count = 0 },
        }, binding, .{}, &retained);
        errdefer if (slot.* == .provider) slot.provider.transfer.deinit();
        const body = if (kind == 2) "{\"error\":{\"code\":\"invalid_api_key\"}}" else "{\"error\":{\"code\":\"context_length_exceeded\"}}";
        const response = &slot.provider.transfer.response;
        try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&slot.provider.transfer.stream, .{ .body = body.len }));
        try response.file.writeStreamingAll(io, body);
        try response.seal(io, false, body.len);
        Boundary.response_fd = response.file.handle;
        if (kind == 1) {
            response.length += 1;
            const unreadable = model_adapter.interpretErrorResponse(&workspace.value.decode, slot.provider.transfer.codec(), slot.provider.transfer.request.effort_input, io, response.file, response.length, 400, &.{}, &workspace.value.provider_failure);
            try std.testing.expectEqual(execution.ErrorResponse{ .unreadable = error.ShortSealedRead }, unreadable);
        }
        completeTransferNow(&run, workspace.value, slot, .{
            .transfer = &slot.provider.transfer,
            .outcome = .{ .transport_finished = .{ .disposition = .permanent_http, .http_status = 400 } },
            .fact = provider_facts.answered(400),
            .queued_after = 0,
        });
        try std.testing.expect(Boundary.retirement_observed);
        try std.testing.expectEqual(@as(usize, 1), Boundary.closes);
        try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
        try std.testing.expectEqual(@as(u64, 17), used.load(.acquire));
        try std.testing.expect(slot.* == .free);
        try std.testing.expect(execution_state.custody.reserve() != null);
    }
}

test "forced refresh captures retire before custody publication across Store claims" {
    const Case = enum { superseded, replaced, unreadable_store, declined, changed, unchanged, accepted, issuer_unavailable };
    const Scene = struct {
        tmp: std.testing.TmpDir,
        storage: store_module.Store,
        root: [platform.max_scratch_path_bytes]u8,
        records: [1]execution.CustodyRecord,
        host: Fixture,
        host_parts: TestParts,
        execution: execution_owner.Execution,
        run: Run,
        slot_entries: [1]Slots.Entry,
        reactor: provider.Reactor,
        workspace: Workspace,
        links: [store_module.compiled_lanes]LaneLink,
    };
    const Boundary = struct {
        var slot: *ExecutionSlot = undefined;
        var custody: *execution.CustodyPool = undefined;
        var token: execution.CustodyToken = undefined;
        var binding: store_module.AttemptBinding = undefined;
        var used: *std.atomic.Value(u64) = undefined;
        var response_fd: std.Io.File.Handle = -1;
        var response_charge: u64 = 0;
        var closes: usize = 0;
        var observing: bool = false;
        var retirement_observed: bool = false;

        fn close(userdata: ?*anyopaque, files: []const std.Io.File) void {
            if (observing) {
                for (files) |file| {
                    if (file.handle != response_fd) continue;
                    custody.checkAttached(token, .{ .model = binding }) catch unreachable;
                    std.debug.assert(used.load(.acquire) >= 17 + response_charge);
                    closes += 1;
                }
            }
            std.testing.io.vtable.fileClose(userdata, files);
        }

        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (observing and slot.* == .free) {
                std.debug.assert(closes == 1);
                std.debug.assert(std.c.fcntl(response_fd, std.c.F.GETFD) < 0);
                std.debug.assert(used.load(.acquire) == 17);
                custody.checkFree(token) catch unreachable;
                retirement_observed = true;
            }
            return std.testing.io.vtable.now(userdata, clock);
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.fileClose = Boundary.close;
    vtable.now = Boundary.now;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    const Dispatch = enum { direct, sqlite_lane, mysql_lanes };
    for (std.enums.values(Dispatch)) |dispatch| for (std.enums.values(Case)) |kind| {
        const lanes = dispatch != .direct;
        if (lanes and kind == .unreadable_store) continue;
        if (dispatch == .mysql_lanes and store_module.compiled_lanes < 2) continue;
        errdefer std.debug.print("failed refresh case {s} {s}\n", .{ @tagName(kind), @tagName(dispatch) });
        const claimed = kind == .changed or kind == .unchanged or kind == .accepted or kind == .issuer_unavailable;
        const mapped = try pages.Mapped(Scene).map();
        defer mapped.unmap();
        const fixture = mapped.value;
        fixture.tmp = std.testing.tmpDir(.{});
        defer fixture.tmp.cleanup();
        if (dispatch == .mysql_lanes) {
            store_module.testing.openLiveMysqlLanes(&fixture.storage, &fixture.tmp) catch |err| return if (err != error.SkipZigTest) err;
        } else try store_module.testingStoreWith(&.{ .engine = .sqlite }, &fixture.storage, &fixture.tmp, std.testing.io, .{});
        defer fixture.storage.close() catch unreachable;
        const root = fixture.root[0..try fixture.tmp.dir.realPath(std.testing.io, &fixture.root)];
        const lane_count: u8 = @intCast(fixture.storage.lanes().len);
        const home = lane_count - 1;
        const session = try store_module.testing.configureTestSessionHomedOn(&fixture.storage, home, lane_count, "refresh-custody-config");
        try store_module.testingSubmitMessage(&fixture.storage, &fixture.tmp, "refresh-custody-message", "refresh-custody-message", session.slice(), "hello");
        var admitted = (try fixture.storage.admitNextModelAttempt(.{})).?;
        fixture.records = @splat(.{});
        fixture.host = .{
            .io = io,
            .allocator = std.testing.allocator,
            .lease = undefined,
            .store = &fixture.storage,
        };
        fixture.host_parts.attach(&fixture.host, undefined);
        fixture.execution.init(&fixture.records, null, &fixture.host_parts.lifecycle, &fixture.host.scratch_used, null);
        fixture.run = .{ .shared = testing_parts.sharedOf(&fixture.host), .settings = testing_parts.settingsOf(&fixture.host), .execution = &fixture.execution, .slots = .{ .pool = &fixture.execution.custody } };
        fixture.host_parts.probes.hooks = .{ .phase_trace = true };
        fixture.host.scratch_used.store(17, .release);
        const budget = ScratchBudget{ .used = &fixture.host.scratch_used, .limit = 4 * 1024 * 1024 };
        const token = fixture.execution.custody.reserve().?;
        const binding = try fixture.execution.custody.attach(token, &admitted.permit);
        fixture.run.slots.table = Slots.testSlots(&fixture.slot_entries, &.{.{ .provider = .{
            .owner = .{ .token = token, .binding = binding, .purpose = .assistant_response },
            .rejection = .{ .refresh_once = .{
                .source = .{ .path = root, .wire = .codex_device },
                .generation = 7,
            } },
        } }});
        const slot = fixture.run.slots.at(0);
        const proactive: diagnostics.Fact = .{ .cause = .unknown, .effect = .committed };
        slot.provider.owner.renewal = proactive;
        fixture.run.credentials = .{ .allocator = std.testing.allocator, .io = io };
        defer fixture.run.credentials.deinit();
        const selected = provider_route.nameOf(.codex);
        var states: turn_states_module.PerConnection = undefined;
        try states.init(&.{selected}, &fixture.host.usage, 1);
        defer states.deinit();
        try fixture.reactor.init(std.testing.allocator, io, .{
            .observation = .{ .turn_state = states.sink() },
            .credentials = &fixture.run.credentials,
            .endpoints = provider.builtInEndpoints(.{ .codex = "http://127.0.0.1:1/responses", .openai = null, .chatgpt = null }),
            .capacity = 1,
            .inactivity_seconds = 1,
            .scratch_path = root,
            .budget = budget,
        });
        defer fixture.reactor.deinit();
        const request_file = try fixture.tmp.dir.createFile(io, "refresh-custody-request", .{ .read = true });
        try request_file.writeStreamingAll(io, "{}");
        try std.testing.expect(budget.charge(2));
        var retained: ?named_scratch.Owner = null;
        try slot.provider.transfer.start(&fixture.reactor, &.{
            .file = request_file,
            .length = 2,
            .charged = 2,
            .structured_output = false,
            .provider = provider_route.nameOf(.codex),
            .codec = .@"openai-responses/1",
            .headers = .{ .count = 0 },
        }, binding, .{
            .response_workspace_bytes = @sizeOf(PendingFailure),
            .routing = .{ .turn_id = binding.turn_id, .owner = @splat(1) },
        }, &retained);
        const epoch = slot.provider.transfer.routedTurn().?.epoch;
        fixture.host.usage.nameAccount(selected, epoch, "ada@example.com");
        fixture.host.usage.record(.{ .headers = .{
            .binding = binding,
            .provider = selected,
            .epoch = epoch,
            .status = 200,
            .observed_at = 1,
            .seen = 1,
            .primary = .{ .used = .{ .value = 25 }, .minutes = .{ .value = 300 } },
        } });
        defer if (slot.* == .provider) {
            slot.provider.transfer.deinit();
            fixture.run.release(slot);
        };
        const body = "{\"error\":{\"code\":\"invalid_api_key\",\"message\":\"" ++ &@as([failure_report.max_part_bytes + 1]u8, @splat('x')) ++ "\"}}";
        try std.testing.expectEqual(http.Verdict.accept, fixture.reactor.observe(&slot.provider.transfer.stream, .{ .head = .{
            .kind = .final,
            .status = 401,
            .fields = &.{.{ .name = "x-request-id", .value = "refused-request" }},
        } }));
        const response = &slot.provider.transfer.response;
        try std.testing.expectEqual(@as(usize, @sizeOf(PendingFailure)), response.workspace.len);
        try std.testing.expectEqual(http.Verdict.accept, fixture.reactor.observe(&slot.provider.transfer.stream, .{ .body = body.len }));
        try response.file.writePositionalAll(io, body, 0);
        try response.seal(io, false, body.len);
        try std.testing.expectEqual(@as(u64, @max(@sizeOf(PendingFailure), body.len)), response.charged);
        try std.testing.expectEqual(@as(u64, 19) + response.charged, fixture.host.scratch_used.load(.acquire));
        switch (kind) {
            .superseded => {
                var stop: protocol.SessionStopCommand = .{};
                try stop.key.set("refresh-custody-stop");
                try stop.session.set(session.slice());
                try std.testing.expect(fixture.storage.stopSession(&stop, .{}) == .accepted);
            },
            .replaced => try store_module.testing.handDelete(&fixture.storage, "UPDATE model_call SET attempt_ordinal=2 WHERE session_ref=?1", .{session.slice()}),
            .unreadable_store => try store_module.testingFailReadsOf(&fixture.storage, "model_call"),
            .declined => try std.testing.expect(try fixture.storage.claimModelAuthRefresh(binding)),
            .changed, .unchanged, .accepted, .issuer_unavailable => {},
        }
        Boundary.slot = slot;
        Boundary.custody = &fixture.execution.custody;
        Boundary.token = token;
        Boundary.binding = binding;
        Boundary.used = &fixture.host.scratch_used;
        Boundary.response_fd = response.file.handle;
        Boundary.response_charge = response.charged;
        Boundary.closes = 0;
        Boundary.retirement_observed = false;
        Boundary.observing = true;
        defer Boundary.observing = false;
        const completion: provider.Completion = .{
            .transfer = &slot.provider.transfer,
            .outcome = .{ .transport_finished = .{ .disposition = .permanent_http, .http_status = 401 } },
            .fact = provider_facts.answered(401),
            .queued_after = 0,
        };
        _ = classifyArrival(&fixture.run, &fixture.workspace, &slot.provider, completion);
        fixture.workspace.provider_failure.report = .ofMessage("unrelated arrival");
        var wake = try DispatchWake.init();
        defer wake.deinit();
        var links: [store_module.compiled_lanes]*LaneLink = undefined;
        for (fixture.storage.lanes(), fixture.links[0..lane_count], links[0..lane_count]) |*lane, *owned, *link| {
            owned.* = .{ .unit = .{ .lane = lane } };
            link.* = owned;
        }
        const homed = &fixture.links[home].unit;
        var registration: store_module.Store.DispatchRegistration = undefined;
        const Attached = struct {
            fn detach(run: *Run, held: *store_module.Store.DispatchRegistration) void {
                if (run.homes.len == 0) return;
                for (run.homes) |link| {
                    link.unit.stop();
                    link.unit.detach();
                }
                run.shared.store.detachDispatch(held);
                run.homes = &.{};
            }
            fn save(unit: *store_module.LaneUnit) !void {
                try std.testing.expect(try unit.startFailure(false));
                while (!unit.advance()) unit.awaitForTesting();
            }
        };
        if (lanes) {
            fixture.storage.attachDispatch(&registration, fixture.storage.lanes(), wake.sender());
            for (links[0..lane_count]) |link| link.unit.attach(wake.sender());
            fixture.run.homes = links[0..lane_count];
            const lane = homed.lane;
            try lane.inbox.protected.put(std.heap.page_allocator, .{ .session = binding.session }, null);
            lane.authorize(store_module.Store.watchedFrom(lane, admitted).?);
        }
        defer Attached.detach(&fixture.run, &registration);
        var pending: ?SettleEntry = null;
        completeTransfer(&fixture.run, &fixture.workspace, slot, completion, &pending);
        Boundary.observing = false;
        try std.testing.expectEqual(@as(usize, 1), Boundary.closes);
        try std.testing.expect(std.c.fcntl(Boundary.response_fd, std.c.F.GETFD) < 0);
        try std.testing.expectEqual(@as(u64, 17), fixture.host.scratch_used.load(.acquire));
        try std.testing.expectEqual(!claimed and !lanes, Boundary.retirement_observed);
        if (lanes) {
            try std.testing.expect(slot.* == .model_refreshing and slot.model_refreshing.claim_saving);
            for (links[0..lane_count], 0..) |link, index| try std.testing.expectEqual(index == home, link.unit.failures.first != null);
            try Attached.save(homed);
            try Home.finishClaim(&fixture.run, homed.completion().claim);
            try std.testing.expectEqual(claimed or kind == .declined, homed.lane.authorized(binding));
            if (kind == .declined) {
                try Attached.save(homed);
                try Home.finishFailure(&fixture.run, homed.completion().failure);
            }
            try std.testing.expectEqual(claimed, homed.lane.authorized(binding));
            if (claimed) try std.testing.expect(!slot.model_refreshing.claim_saving) else Attached.detach(&fixture.run, &registration);
        }
        try std.testing.expectEqual(kind != .unreadable_store, fixture.host.lifecycle.launchAllowed());
        try std.testing.expectEqual(kind == .replaced, fixture.storage.leavesOut(&binding.session));
        if (claimed) {
            try std.testing.expect(slot.* == .model_refreshing);
            try std.testing.expectEqualDeep(provider_facts.answered(401), slot.model_refreshing.evidence.primary);
            try fixture.execution.custody.checkAttached(token, .{ .model = binding });
            try std.testing.expectEqual(@as(usize, 1), fixture.execution.custody.occupied());
            try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&fixture.storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND auth_refresh_claimed=1 AND last_failure_code IS NULL AND resolution_code IS NULL", .{binding.operation_id}));
            const renewal: diagnostics.Fact = if (kind == .issuer_unavailable)
                provider_facts.answered(503)
            else
                .{ .cause = .{ .credential = .login_required }, .effect = .excluded };
            var worker: AuthWorker = .{ .io = io };
            auth.testing.stage(&worker, if (kind == .changed or kind == .unchanged)
                .{ .refreshed = .{ .changed = kind == .changed } }
            else
                .{ .failed = .{
                    .err = if (kind == .issuer_unavailable) error.RefreshRejected else error.SignedOut,
                    .evidence = .{ .renewal = renewal },
                } });
            fixture.workspace.provider_failure.report = .ofMessage("later failure");
            fixture.run.auth_worker = &worker;
            try std.testing.expect(advanceRefresh(&fixture.run, &fixture.reactor, .{ .slot = slot, .active = &slot.model_refreshing }));
            if (lanes) {
                for (links[0..lane_count], 0..) |link, index| try std.testing.expectEqual(index == home, link.unit.failures.first != null);
                try Attached.save(homed);
                try Home.finishFailure(&fixture.run, homed.completion().failure);
                try std.testing.expect(!homed.lane.authorized(binding));
                Attached.detach(&fixture.run, &registration);
            }
            if (kind == .accepted) try std.testing.expectEqualDeep(ConnectionUsage.Fact{}, fixture.host.usage.fact(selected));
            if (kind == .changed) {
                try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&fixture.storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND resolution_code IS NULL AND retry_due_at_ms!=0 AND last_failure_code='provider_http_401'", .{binding.operation_id}));
            } else {
                try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&fixture.storage, "SELECT count(*) FROM model_call m JOIN turn t ON t.turn_id=m.turn_id WHERE m.operation_id=?1 AND m.request_id='refused-request' AND t.outcome_report_code='invalid_api_key' AND @octets(t.outcome_report_message)=?2 AND t.outcome_report_message_cut=1", .{ binding.operation_id, @as(u64, failure_report.max_part_bytes) }));
            }
            if (kind == .accepted or kind == .issuer_unavailable) try expectSavedEvidence(&fixture.storage, session.slice(), binding, .{ .primary = provider_facts.answered(401), .capture = .disabled, .renewal = renewal, .dropped = 1 });
        } else {
            try std.testing.expect(slot.* == .free);
            if (kind == .declined) try expectSavedEvidence(&fixture.storage, session.slice(), binding, .{ .primary = provider_facts.answered(401), .capture = .disabled, .renewal = proactive });
            if (kind == .replaced) try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&fixture.storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND auth_refresh_claimed=0 AND last_failure_code IS NULL AND resolution_code IS NULL", .{binding.operation_id}));
            if (kind == .superseded) try expectSavedEvidence(&fixture.storage, session.slice(), binding, null);
            if (kind == .declined) try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&fixture.storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND auth_refresh_claimed=1 AND last_failure_code IS NULL AND resolution_code='provider_http_401'", .{binding.operation_id}));
            if (kind == .superseded) try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&fixture.storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND auth_refresh_claimed=0 AND last_failure_code IS NULL AND interrupted_by_command_key='refresh-custody-stop'", .{binding.operation_id}));
        }
        try fixture.execution.custody.checkFree(token);
        try std.testing.expectEqual(@as(usize, 0), fixture.execution.custody.occupied());
        const reused = fixture.execution.custody.reserve().?;
        try fixture.execution.custody.releaseUnused(reused);
    };
}

test "cleanup publication follows complete execution retirement" {
    const Boundary = struct {
        slot: *const ExecutionSlot = undefined,
        custody: *execution.CustodyPool = undefined,
        token: execution.CustodyToken = undefined,
        observed: bool = false,
        release_expected: bool = false,
        releases: usize = 0,

        fn now(context: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (self.release_expected) {
                std.debug.assert(self.slot.* == .bash);
                self.custody.checkDetached(self.token, null) catch unreachable;
                self.release_expected = false;
                self.releases += 1;
                return clock.now(std.testing.io);
            }
            std.debug.assert(self.slot.* == .free);
            self.custody.checkFree(self.token) catch unreachable;
            Slots.checkSlotCustodyAgreement(entryOf(self.slot), self.custody, null) catch unreachable;
            self.observed = true;
            return clock.now(std.testing.io);
        }
    };
    var boundary: Boundary = .{};
    var vtable = std.testing.io.vtable.*;
    vtable.now = Boundary.now;
    var records: [1]execution.CustodyRecord = @splat(.{});
    var host = Fixture{
        .io = .{ .userdata = &boundary, .vtable = &vtable },
        .allocator = std.testing.allocator,
        .lease = undefined,
        .store = undefined,
    };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
    host_parts.probes.hooks = .{ .phase_trace = true };
    var slot_entries: [1]Slots.Entry = undefined;
    run.slots.table = Slots.testSlots(&slot_entries, &.{.free});
    const slot = run.slots.at(0);
    boundary.slot = slot;
    boundary.custody = &execution_state.custody;
    for (0..2) |kind| {
        const token = execution_state.custody.reserve().?;
        boundary.token = token;
        boundary.observed = false;
        if (kind == 0) {
            var permit = store_module.DispatchPermit{ .binding = .{
                .session = "abcdef".*,
                .turn_id = 3,
                .operation_id = 7,
                .attempt_ordinal = 2,
            } };
            try std.testing.expectEqual(slot, try run.slots.attachSlot(token, &permit));
            try std.testing.expect(slot.* == .model_preparing);
            run.release(slot);
        } else {
            var permit = store_module.ActionDispatchPermit{ .binding = .{
                .session = "abcdef".*,
                .turn_id = 3,
                .parent_operation_id = 7,
                .action_id = 11,
            } };
            run.slots.table.set(slot, .{ .bash_preparing = .{ .attempt = try testBashAttempt(testing_parts.sharedOf(&host), &execution_state.custody, token, &permit) } });
            try std.testing.expect(slot.* == .bash_preparing);
            try std.testing.expect(execution_state.custody.claimTerminalDelivery(token));
            run.release(slot);
        }
        try std.testing.expect(boundary.observed);
        try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const database = try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite", .{root});
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, database, root);
    defer storage.close() catch unreachable;
    const arguments = "{\"description\":\"Print test marker\",\"cmd\":\"printf x\",\"timeout_ms\":1000}";
    const content = try store_module.testingPublicProjection(&storage, &tmp, &.{.{
        .encoded = "{\\\"description\\\":\\\"Print test marker\\\",\\\"cmd\\\":\\\"printf x\\\",\\\"timeout_ms\\\":1000}",
        .decoded = arguments,
    }});
    const arguments_location = try storage.openActivityContent(&content);
    var workspace: protocol.Bounded(protocol.max_workspace_bytes) = .{};
    try workspace.set(root);
    var used: std.atomic.Value(u64) = .init(0);
    const budget = ScratchBudget{ .used = &used, .limit = 4096 };
    var entries: [2]output_retention.Entry = @splat(.{});
    var retention = output_retention.Queue.initialize(std.testing.io, root, budget, &entries);
    defer retention.cleanupAll();
    run.shared.retention = &retention;
    var lease: platform.StoreLease = undefined;
    lease.paths = .{};
    try lease.paths.scratch.set(root);
    run.shared.lease = &lease;
    var scratch = bashScratch(&run);
    scratch.io = std.testing.io;
    var input: store_module.ActionExecutionInput = .{
        .binding = .{ .session = "abcdef".*, .action_id = 11, .parent_operation_id = 1, .turn_id = 1 },
        .session = .{},
        .sender_handle = .{},
        .runner = .{ .bash = .{ .workspace = workspace, .arguments = .{ .content_id = @intCast(arguments_location.content_id), .reference = arguments_location.reference } } },
        .arguments = .{ .length = arguments.len, .digest = undefined },
        .timeout_ms = 1000,
    };
    try input.session.set("k7m2qx");
    const work = try pages.Mapped(struct { preparation: bash.Preparation, prepared: bash.Prepared }).map();
    defer work.unmap();
    const preparation = &work.value.preparation;
    if (preparation.start(scratch, std.testing.allocator, arguments_location, &.{}, &input, root, default_bash_path, 11, .{})) |initial| {
        var failure = initial;
        try failure.cleanup.cleanup(scratch);
        return failure.cause;
    }
    var preparation_owned = true;
    defer if (preparation_owned) {
        var cleanup = preparation.cancel();
        cleanup.cleanup(scratch) catch unreachable;
    };
    var window: [bash.copy_window_bytes]u8 = undefined;
    const prepared = &work.value.prepared;
    while (true) {
        var progress = preparation.advance(prepared, &window);
        switch (progress) {
            .pending => {},
            .prepared => {
                preparation_owned = false;
                break;
            },
            .failed => |*failure| {
                preparation_owned = false;
                try failure.cleanup.cleanup(scratch);
                return failure.cause;
            },
        }
    }
    defer prepared.cleanup() catch unreachable;
    const token = execution_state.custody.reserve().?;
    var permit = store_module.ActionDispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 3,
        .parent_operation_id = 7,
        .action_id = 11,
    } };
    const binding = try execution_state.custody.attach(token, &permit);
    try execution_state.custody.detach(token);
    const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake).addDuration(.{
        .raw = .fromSeconds(5),
        .clock = .awake,
    });
    var refused: bash.ArgumentSizes = .{};
    const bash_execution = try std.testing.allocator.create(bash.Execution);
    bash_execution.* = prepared.launch(bash.default_facts, null, &refused, &test_places, &.unopened) catch |err| {
        std.testing.allocator.destroy(bash_execution);
        return err;
    };
    run.slots.table.set(slot, .{ .bash = .{ .attempt = testAttempt(testing_parts.sharedOf(&host), &execution_state.custody, token, binding), .execution = bash_execution, .delivery = .{ .closed = .{ .closing = .{ .custody = &execution_state.custody, .token = token }, .reclaim_at = deadline } } } });
    const service = .{ .execution = slot.bash.execution, .scratch = scratch, .window = &window };
    defer if (slot.* == .bash) {
        slot.bash.execution.requestInfrastructureShutdown(.now(std.testing.io, .awake));
        test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(5)), service, bash_service.retired) catch unreachable;
        slot.bash.execution.reclaim(scratch, &retention, std.testing.allocator) catch unreachable;
        std.testing.allocator.destroy(slot.bash.execution);
    };
    try test_poll.waitUntil(std.testing.io, deadline, service, bash_service.retired);
    try slot.bash.execution.checkRetired();
    try std.testing.expectEqual(store_module.ActionResolutionCode.succeeded, slot.bash.execution.resultCode(scratch));
    try std.testing.expectEqual(@as(u64, 1), used.load(.acquire));
    boundary.token = token;
    boundary.observed = false;
    var gate_path_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    host.probes.hooks.bash_reclaim_gate_path = try std.fmt.bufPrint(&gate_path_buffer, "{s}/released-gate", .{root});
    slot.bash.execution.stdout_capture.cleanup_fault = .persistent;
    boundary.release_expected = true;
    try std.testing.expect(reclaimBash(&run, slot, deadline));
    try std.testing.expectEqual(@as(usize, 1), boundary.releases);
    try std.testing.expect(!boundary.observed);
    try std.testing.expectEqual(@as(u64, 1), used.load(.acquire));
    try Slots.checkSlotCustodyAgreement(entryOf(slot), &execution_state.custody, null);
    try std.testing.expect(!reclaimBash(&run, slot, deadline));
    try std.testing.expectEqual(@as(usize, 1), boundary.releases);
    try std.testing.expectEqual(@as(u64, 1), used.load(.acquire));
    try execution_state.custody.checkDetached(token, .{ .action = binding });
    slot.bash.execution.stdout_capture.cleanup_fault = .none;
    try std.testing.expect(reclaimBash(&run, slot, deadline));
    try std.testing.expect(boundary.observed);
    try std.testing.expectEqual(@as(usize, 1), boundary.releases);
    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
}

test "Bash leaves continuation to normal admission and releases both spills on lost custody or fenced settlement" {
    const Completion = struct {
        state: *Run,
        slot: *ExecutionSlot,
        fn run(self: *@This()) void {
            completeBash(self.state, self.slot);
        }
    };
    for ([_]enum { delivered, lost, fenced }{ .delivered, .lost, .fenced }) |outcome| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store_module.Store = undefined;
        try store_module.testingStoreWith(&.{ .engine = .sqlite }, &storage, &tmp, std.testing.io, .{});
        defer storage.close() catch unreachable;
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var command = try store_module.testingCompleteConfiguration("bash-spill-config", "", root, "model-a");
        command.configuration.tools = try .of(&.{"bash"});
        command.configuration.permission_mode.state = .value;
        try command.configuration.permission_mode.value.set("bypass");
        const configured = try storage.configure(&command, .{});
        try std.testing.expect(configured == .accepted);
        const session = configured.accepted.session;
        try store_module.testingSubmitMessage(&storage, &tmp, "bash-spill-message", "bash-spill-message", session.slice(), "run");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        const arguments = "{\"description\":\"Write both streams\",\"cmd\":\"printf '%024000d' 0; printf '%024000d' 0 >&2\",\"timeout_ms\":10000}";
        const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, arguments, .{});
        defer std.testing.allocator.free(encoded);
        try store_module.settleCallsForTesting(&storage, &tmp, model, "bash-spill-calls", &.{.{
            .item_id = "item-1",
            .name = "bash",
            .encoded_call_id = "call-1",
            .decoded_call_id = "call-1",
            .encoded_arguments = encoded[1 .. encoded.len - 1],
            .decoded_arguments = arguments,
        }});
        var input: store_module.ActionExecutionInput = undefined;
        var admission = (try storage.admitNextBash(.{ .free_credit = .one, .mcp_open = true }, 10_000, .{}, &input)).?;
        var records: [2]execution.CustodyRecord = @splat(.{});
        var lease: platform.StoreLease = undefined;
        lease.paths = .{};
        try lease.paths.scratch.set(root);
        var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, &lease);
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
        var entries: [2]output_retention.Entry = @splat(.{});
        var retention = output_retention.Queue.initialize(std.testing.io, root, .{ .used = &host.scratch_used, .limit = 1024 * 1024 }, &entries);
        defer retention.cleanupAll();
        run.shared.retention = &retention;
        run.bash_scan = .fixed((&test_places)[0..1]);
        const token = execution_state.custody.reserve().?;
        var slot_entries: [2]Slots.Entry = undefined;
        run.slots.table = Slots.testSlots(&slot_entries, &.{.{ .bash_preparing = .{ .attempt = try testBashAttempt(testing_parts.sharedOf(&host), &execution_state.custody, token, &admission.permit) } }});
        const slot = run.slots.at(0);
        const binding = slot.bash_preparing.attempt.binding;
        const arguments_location = try storage.openContent(storage.bindToRef(input.session.slice()), input.arguments);
        const scratch = bashScratch(&run);
        const work = try pages.Mapped(struct { preparation: bash.Preparation, prepared: bash.Prepared }).map();
        defer work.unmap();
        const preparation = &work.value.preparation;
        if (preparation.start(scratch, std.testing.allocator, arguments_location, &.{}, &input, root, default_bash_path, binding.action_id, .{})) |initial| {
            var failure = initial;
            try failure.cleanup.cleanup(scratch);
            return failure.cause;
        }
        var preparation_owned = true;
        defer if (preparation_owned) {
            var cleanup = preparation.cancel();
            cleanup.cleanup(scratch) catch unreachable;
        };
        var window: [bash.copy_window_bytes]u8 = undefined;
        const prepared = &work.value.prepared;
        while (true) {
            var progress = preparation.advance(prepared, &window);
            switch (progress) {
                .pending => {},
                .prepared => {
                    preparation_owned = false;
                    break;
                },
                .failed => |*failure| {
                    preparation_owned = false;
                    try failure.cleanup.cleanup(scratch);
                    return failure.cause;
                },
            }
        }
        defer prepared.cleanup() catch unreachable;
        var refused: bash.ArgumentSizes = .{};
        const bash_execution = try std.testing.allocator.create(bash.Execution);
        bash_execution.* = prepared.launch(bash.default_facts, null, &refused, &test_places, &.unopened) catch |err| {
            std.testing.allocator.destroy(bash_execution);
            return err;
        };
        run.slots.moveSlot(run.shared.lifecycle, slot, .bash, .{ .attempt = slot.bash_preparing.attempt, .execution = bash_execution });
        const service = .{ .execution = bash_execution, .scratch = scratch, .window = &window };
        defer if (slot.* == .bash) {
            bash_execution.requestInfrastructureShutdown(.now(std.testing.io, .awake));
            test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(5)), service, bash_service.retired) catch unreachable;
            bash_execution.reclaim(scratch, &retention, std.testing.allocator) catch unreachable;
            std.testing.allocator.destroy(bash_execution);
        };
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), service, bash_service.retired);
        try bash_execution.checkRetired();
        try std.testing.expectEqual(store_module.ActionResolutionCode.succeeded, bash_execution.resultCode(scratch));
        const stdout_name = bash_execution.stdout_capture.name;
        const stderr_name = bash_execution.stderr_capture.name;
        const bytes = try std.testing.allocator.alloc(u8, 24_000);
        defer std.testing.allocator.free(bytes);
        for ([_]protocol.Bounded(96){ stdout_name, stderr_name }) |name| {
            const file = try tmp.dir.openFile(std.testing.io, name.slice(), .{});
            defer file.close(std.testing.io);
            try std.testing.expectEqual(@as(usize, 24_000), try file.readPositionalAll(std.testing.io, bytes, 0));
            for (bytes) |byte| try std.testing.expectEqual(@as(u8, '0'), byte);
        }
        try std.testing.expectEqual(@as(u64, 48_000), host.scratch_used.load(.acquire));
        if (outcome == .lost) {
            try std.testing.expectEqual(action_attempt.Delivered.delivered, slot.bash.attempt.settle(.{ .text = .{ .code = .succeeded, .text = "prior result" } }));
        } else if (outcome == .fenced) host.probes.arm(.result_before_commit);

        var owner = test_pause.PauseController.init(std.testing.io, std.heap.c_allocator);
        defer owner.deinit();
        try owner.arm(.{ .point = .action_result_ready });
        host.probes.attachPauseOwner(&owner);
        var completion: Completion = .{ .state = &run, .slot = slot };
        const thread = try std.Thread.spawn(.{}, Completion.run, .{&completion});
        var joined = false;
        defer {
            owner.close();
            if (!joined) thread.join();
        }
        const arrival = try owner.wait(.{ .point = .action_result_ready });
        try std.testing.expectEqual(@as(usize, 2), retention.occupied());
        try std.testing.expectEqual(@as(u64, 48_000), host.scratch_used.load(.acquire));
        for ([_]protocol.Bounded(96){ stdout_name, stderr_name }) |name| {
            const stat = try tmp.dir.statFile(std.testing.io, name.slice(), .{});
            try std.testing.expectEqual(@as(u64, 24_000), stat.size);
            var reserved = false;
            for (retention.entries) |entry| {
                if (entry.state == .reserved and std.mem.eql(u8, entry.name.slice(), name.slice())) reserved = true;
            }
            try std.testing.expect(reserved);
        }
        try owner.release(arrival.id, .proceed);
        thread.join();
        joined = true;
        host.probes.attachPauseOwner(null);
        try std.testing.expect(slot.* == .bash and slot.bash.delivery == .closed);
        try execution_state.custody.checkDetached(token, .{ .action = binding });
        try std.testing.expectEqual(outcome != .fenced, host.lifecycle.launchAllowed());
        if (outcome == .delivered) {
            try std.testing.expectEqual(@as(usize, 1), execution_state.custody.occupied());
            const continuation = (try storage.admitModelAttempt(.tool_continuation, .{})) orelse return error.ExpectedContinuation;
            try std.testing.expectEqual(model.turn_id, continuation.permit.binding.turn_id);
            try std.testing.expectEqual(@as(usize, 2), retention.occupied());
            retention.cleanupAll();
        }
        try std.testing.expectEqual(@as(usize, 0), retention.occupied());
        try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, stdout_name.slice(), .{}));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, stderr_name.slice(), .{}));
        try std.testing.expect(reclaimBash(&run, slot, .now(std.testing.io, .awake)));
        try std.testing.expect(slot.* == .free);
        try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
        try storage.close();
        try store_module.testingStoreWith(&.{ .engine = .sqlite }, &storage, &tmp, std.testing.io, .{});
        const resolved = try store_module.testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='succeeded'", .{binding.action_id});
        try std.testing.expectEqual(@as(u64, if (outcome == .fenced) 0 else 1), resolved);
        const unresolved = try store_module.testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NULL", .{binding.action_id});
        try std.testing.expectEqual(@as(u64, if (outcome == .fenced) 1 else 0), unresolved);
        if (outcome == .lost) {
            const report = try store_module.testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
            defer std.testing.allocator.free(report);
            try std.testing.expect(std.mem.indexOf(u8, report, "prior result") != null);
        }
    }
}

test "named scratch retry releases custody through the shutdown owner path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch_path_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const scratch_path_length = try tmp.dir.realPath(std.testing.io, &scratch_path_buffer);
    var paths: platform.Paths = .{};
    try paths.scratch.set(scratch_path_buffer[0..scratch_path_length]);
    var lease = platform.StoreLease{
        .io = std.testing.io,
        .paths = paths,
        .store_dir = undefined,
        .lock_file = undefined,
    };
    var scratch = try std.Io.Dir.cwd().openDir(std.testing.io, lease.paths.scratch.slice(), .{});
    defer scratch.close(std.testing.io);
    const primary = try scratch.createFile(std.testing.io, "named-owner.tmp", .{ .read = true });
    const secondary = try scratch.openFile(std.testing.io, "named-owner.tmp", .{});
    var scratch_used: std.atomic.Value(u64) = .init(9);
    var removal_gate: std.atomic.Value(bool) = .init(true);
    var records: [1]execution.CustodyRecord = @splat(.{});
    var host = Fixture{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .lease = &lease,
        .store = undefined,
    };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    host.lifecycle.dispatch_wake = try DispatchWake.init();
    defer host.lifecycle.dispatch_wake.deinit();
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
    const token = execution_state.custody.reserve().?;
    var permit = store_module.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .operation_id = 1,
        .attempt_ordinal = 1,
    } };
    const binding = try execution_state.custody.attach(token, &permit);
    const owner = ModelPreparingSlot{ .token = token, .binding = binding };
    var slots_entries: [1]Slots.Entry = undefined;
    run.slots.table = Slots.testSlots(&slots_entries, &.{.{ .model_preparing = owner }});
    finishModelPreparationFailure(
        &run,
        run.slots.at(0),
        owner,
        error.InjectedScratchRemovalFailure,
        model_adapter.preparationEvidence(error.InjectedScratchRemovalFailure, null),
        .init(
            std.testing.io,
            primary,
            secondary,
            "named-owner.tmp",
            .{ .used = &scratch_used, .limit = 9 },
            9,
            .{ .gated = &removal_gate },
        ),
    );
    try std.testing.expect(run.slots.at(0).* == .named_scratch);
    try std.testing.expect(!host.lifecycle.launchAllowed());
    try execution_state.custody.checkDetached(token, .{ .model = binding });

    const now = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    var retry_at = now;
    try std.testing.expect(!advanceRetainedCleanup(&run, now, &retry_at));
    try std.testing.expectEqual(@as(usize, 1), execution_state.custody.occupied());
    try std.testing.expectEqual(@as(u64, 9), scratch_used.load(.acquire));
    _ = try scratch.statFile(std.testing.io, "named-owner.tmp", .{});

    const workspace = try pages.Mapped(Workspace).map();
    defer workspace.unmap();
    const shutdown = try std.Thread.spawn(
        .{},
        shutdownExecution,
        .{ &run, workspace.value },
    );
    removal_gate.store(false, .release);
    shutdown.join();

    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
    try std.testing.expectEqual(@as(u64, 0), scratch_used.load(.acquire));
    try std.testing.expect(run.slots.at(0).* == .free);
    try std.testing.expectError(
        error.FileNotFound,
        scratch.statFile(std.testing.io, "named-owner.tmp", .{}),
    );
    try std.testing.expect(!advanceRetainedCleanup(&run, now, &retry_at));
}

test "compound admission preflight releases transient custody and cancels its readers" {
    const Exit = enum { admit, cancel };
    for (std.enums.values(Exit)) |exit| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/store.sqlite3", .{root});
        var storage: store_module.Store = undefined;
        try store_module.opening.open(&storage, std.testing.io, path, root);
        defer storage.close() catch unreachable;
        const session = try store_module.testing.configureTestSession(&storage, "preflight-config");
        try store_module.testing.answerTestTurn(&storage, &tmp, session.slice(), "preflight-prior", &.{.{ .encoded = "prior", .decoded = "prior" }});
        try store_module.testing.submitTestMessageParts(&storage, &tmp, "preflight-parts", session.slice(), &.{
            .{ .bytes = "next" },
            .{ .bytes = @embedFile("testing/fixtures/input-baseline.jpg"), .kind = .{ .image = .{ .assertion = .jpeg } } },
        });
        var paths: platform.Paths = .{};
        try paths.scratch.set(root);
        var lease = platform.StoreLease{
            .io = std.testing.io,
            .paths = paths,
            .store_dir = undefined,
            .lock_file = undefined,
        };
        var records: [1]execution.CustodyRecord = @splat(.{});
        var host = Fixture{
            .io = std.testing.io,
            .allocator = std.testing.allocator,
            .lease = &lease,
            .store = &storage,
        };
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, &lease);
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
        run.scratch_budget = .{ .used = &host.scratch_used, .limit = 1024 * 1024 };
        const mapped = try pages.Mapped(Workspace).map();
        defer mapped.unmap();
        const workspace = mapped.value;
        var pending: store_module.ModelAdmissionPreparation = undefined;
        pending.init();
        defer pending.deinit();
        var slots_entries: [1]Slots.Entry = undefined;
        run.slots.table = Slots.testSlots(&slots_entries, &.{.free});
        run.bash_scan = .fixed((&test_places)[0..1]);
        var memo_entries: [1]model_adapter.HistoryMemos.Entry = undefined;
        run.history_memos = .of(&memo_entries, "");
        defer run.history_memos.deinit(std.testing.io);
        defer if (run.slots.at(0).* == .model_preparing) {
            if (!run.slots.at(0).model_preparing.queued) workspace.lane0.model_preparation.cancel();
            run.release(run.slots.at(0));
        };
        const generation = storage.commitGeneration();
        try std.testing.expectEqual(execution_turn.Admission.progress, offlineModelAdmission(&run, .message, &workspace.lane0.model_preparation, &pending));
        try std.testing.expectEqual(store_module.ModelAdmissionKind.message, pending.kind.?);
        try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
        try std.testing.expect(run.slots.at(0).* == .free);
        try std.testing.expectEqual(generation, storage.commitGeneration());
        const held = execution_state.custody.reserve().?;
        var held_owned = true;
        defer if (held_owned) execution_state.custody.releaseUnused(held) catch unreachable;
        try std.testing.expectEqual(@as(usize, 0), run.slots.freeSlots());
        var reads: usize = 0;
        while (pending.read.cursor == null) : (reads += 1) {
            try std.testing.expect(reads < 256);
            try std.testing.expect(try storage.advanceModelAdmissionReads(&pending));
            try std.testing.expect(pending.pending());
            try std.testing.expectEqual(@as(usize, 1), execution_state.custody.occupied());
            try std.testing.expectEqual(generation, storage.commitGeneration());
            try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
        }
        try execution_state.custody.releaseUnused(held);
        held_owned = false;

        switch (exit) {
            .admit => {
                var steps: usize = 0;
                while (!pending.pendingReady()) : (steps += 1) {
                    try std.testing.expect(steps < 256);
                    try std.testing.expect(try storage.advanceModelAdmissionReads(&pending));
                    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
                    try std.testing.expect(run.slots.at(0).* == .free);
                    try std.testing.expectEqual(generation, storage.commitGeneration());
                }
                try std.testing.expect(!try storage.advanceModelAdmissionReads(&pending));
                try std.testing.expectEqual(execution_turn.Admission.admitted, offlineModelAdmission(&run, .message, &workspace.lane0.model_preparation, &pending));
                try std.testing.expect(!pending.pending());
                try std.testing.expect(run.slots.at(0).* == .model_preparing);
                if (run.slots.at(0).model_preparing.queued) try std.testing.expect(beginLaneAdvance(&run, 0, &workspace.lane0.model_preparation, 1, 1) == .done);
                try std.testing.expect(workspace.lane0.model_preparation.state.active);
                try std.testing.expectEqual(@as(usize, 1), execution_state.custody.occupied());
                try Slots.checkSlotCustodyAgreement(run.slots.table.entries(), &execution_state.custody, null);
            },
            .cancel => pending.deinit(),
        }
        if (exit != .admit) {
            try std.testing.expect(!pending.pending());
            try std.testing.expect(pending.read.cursor == null);
            try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
            try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
            try std.testing.expect(run.slots.at(0).* == .free);
            try std.testing.expectEqual(generation, storage.commitGeneration());
        }
    }
}

test "model admission retires each saved permit and releases unused credit even if attachment fails" {
    for ([_]bool{ false, true }) |failed_attachment| {
        var records: [3]execution.CustodyRecord = @splat(.{});
        var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = undefined, .store = undefined };
        var parts: TestParts = undefined;
        parts.attach(&host, undefined);
        var state: execution_owner.Execution = undefined;
        state.init(&records, null, &parts.lifecycle, &host.scratch_used, null);
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &state, .slots = .{ .pool = &state.custody } };
        var entries: [3]Slots.Entry = undefined;
        run.slots.table = Slots.testSlots(&entries, &.{ .free, .free, .free });
        var lanes: AdmissionLanes = .{ .open = 3, .width = 3 };
        for (lanes.tokens[0..3]) |*token| token.* = state.custody.reserve().?;
        var admissions: [2]store_module.AttemptAdmission = undefined;
        for (&admissions, 0..) |*answer, i| {
            const session = if (i == 0) "abcdef".* else "uvwxyz".*;
            answer.* = .{ .session = session, .permit = .{ .binding = .{ .session = session, .turn_id = i + 1, .operation_id = i + 1, .attempt_ordinal = 1 } } };
        }
        var preparation: model_adapter.Preparation = undefined;
        preparation.page.open(admissions[0].permit.binding);
        admissions[0].request_started = true;
        if (failed_attachment) _ = try admissions[0].permit.consume();
        lanes.settle(&run, &admissions, &preparation, .retire);
        for (&admissions) |*answer| try std.testing.expectError(error.DispatchPermitConsumed, answer.permit.consume());
        try std.testing.expect(!preparation.page.isActive());
        try std.testing.expectEqual(0, state.custody.occupied());
        try std.testing.expectEqual(0, run.slots.status().occupied);
    }
}

test "no-work admission restores only its temporary custody reservation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/store.sqlite3", .{root});
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, path, root);
    defer storage.close() catch unreachable;

    const Kind = enum { bash, retry, message, tool_continuation };
    inline for (std.meta.tags(Kind)) |kind| {
        for ([_]bool{ false, true }) |with_sibling| {
            var records: [3]execution.CustodyRecord = @splat(.{});
            var host = Fixture{
                .io = std.testing.io,
                .allocator = std.testing.allocator,
                .lease = undefined,
                .store = &storage,
            };
            var host_parts: TestParts = undefined;
            host_parts.attach(&host, undefined);
            var execution_state: execution_owner.Execution = undefined;
            execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
            var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
            var slots_entries: [3]Slots.Entry = undefined;
            run.slots.table = Slots.testSlots(&slots_entries, &.{ .free, .free, .free });
            run.bash_scan = .fixed((&test_places)[0..1]);
            var memo_entries: [3]model_adapter.HistoryMemos.Entry = undefined;
            run.history_memos = .of(&memo_entries, "");
            defer run.history_memos.deinit(std.testing.io);
            const sibling = if (with_sibling) execution_state.custody.reserve().? else null;
            if (sibling) |token| {
                var permit = store_module.DispatchPermit{ .binding = .{
                    .session = "abcdef".*,
                    .turn_id = 17,
                    .operation_id = 23,
                    .attempt_ordinal = 2,
                } };
                const binding = try execution_state.custody.attach(token, &permit);
                run.slots.table.set(run.slots.at(token.index), .{ .model_preparing = .{ .token = token, .binding = binding } });
            }
            defer if (sibling) |token| {
                execution_state.custody.detach(token) catch unreachable;
                execution_state.custody.cleanupComplete(token) catch unreachable;
            };
            const baseline: usize = if (with_sibling) 1 else 0;
            var model_preparation: model_adapter.Preparation = undefined;
            var admission_preparation: store_module.ModelAdmissionPreparation = undefined;
            admission_preparation.init();
            defer admission_preparation.deinit();
            const workspace = try pages.Mapped(Workspace).map();
            defer workspace.unmap();
            const progress = switch (kind) {
                .bash => offlineBashAdmission(&run, DispatchCapacity.fromFree(run.slots.freeSlots(), false), .{ .store = host.store, .lifecycle = host.lifecycle, .probes = host.probes, .custody = &execution_state.custody, .background_after_ms = 30_000 }, workspace.value),
                .retry => offlineRetryAdmission(&run, &model_preparation),
                .message => offlineModelAdmission(&run, .message, &model_preparation, &admission_preparation),
                .tool_continuation => offlineModelAdmission(&run, .tool_continuation, &model_preparation, &admission_preparation),
            };
            try std.testing.expectEqual(execution_turn.Admission.no_work, progress);
            try std.testing.expectEqual(baseline, run.slots.status().occupied);
            try std.testing.expect(host.lifecycle.launchAllowed());
            try std.testing.expectEqual(baseline, execution_state.custody.occupied());
            try Slots.checkSlotCustodyAgreement(run.slots.table.entries(), &execution_state.custody, null);
            try std.testing.expect(!(try storage.inspectSessionForTesting("direct/no-work")).found);

            var reused: [records.len]execution.CustodyToken = undefined;
            const free = records.len - baseline;
            for (reused[0..free]) |*token| token.* = execution_state.custody.reserve() orelse return error.TestExpectedCapacity;
            try std.testing.expect(execution_state.custody.reserve() == null);
            for (reused[0..free]) |token| try execution_state.custody.releaseUnused(token);
            try std.testing.expectEqual(baseline, execution_state.custody.occupied());
            try Slots.checkSlotCustodyAgreement(run.slots.table.entries(), &execution_state.custody, null);
        }
    }
}

fn configureSkillTarget(storage: *store_module.Store, tmp: *std.testing.TmpDir) !protocol.Bounded(protocol.max_session_bytes) {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try tmp.dir.createDirPath(io, ".git");
    const directory = ".agents/skills/demo";
    try @import("skills.zig").fixtureSkill(tmp.dir, directory, "demo", "Test skill");
    var buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var config = try store_module.testingCompleteConfiguration("pump-target", "", workspace, "model-a");
    const initial = try session_skills.captureInitial(arena.allocator(), std.testing.allocator, io, workspace, null);
    return (try storage.configureWithInitialSkills(&config, null, initial, .{})).accepted.session;
}

test "failed child mail captures the parent's new Workspace instructions once" {
    const testing = store_module.testing;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try testing.testingSqliteStore(&storage, &tmp, io);
    defer storage.close() catch unreachable;
    const parent = try configureSkillTarget(&storage, &tmp);
    const child = try testing.configureTestSession(&storage, "failed-child");
    try testing.attach(&storage, parent.slice(), child.slice());
    try testing.submitTestMessage(&storage, &tmp, "child-task", "child-task", child.slice(), "work");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "Check the new instructions." });
    try storage.settleModelAttemptFailure(model, .{ .correlated = .{ .code = "provider_http_400", .request_id = .{}, .report = .ofMessage("Failed at /demo") } }, .ordinary, .{});
    while (try storage.pollMail(bindMail, .{})) {}
    try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{parent.slice()}));
    try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM context_capture WHERE session_ref=?1 AND kind='skill'", .{parent.slice()}));
    try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM context_capture WHERE session_ref=?1 AND kind='agents_md'", .{parent.slice()}));
}

test "mail whose text is lost or changed is left out and the next chat still gets its message" {
    const testing = store_module.testing;
    const io = std.testing.io;
    const text = "byte_length=?1";
    const length = "first /demo".len;
    inline for (.{ "DELETE FROM content WHERE " ++ text, "UPDATE content SET digest=zeroblob(32) WHERE " ++ text, "UPDATE content SET payload=zeroblob(byte_length) WHERE " ++ text }) |damage| {
        errdefer std.debug.print("damage: {s}\n", .{damage});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store_module.Store = undefined;
        try testing.testingSqliteStore(&storage, &tmp, io);
        defer storage.close() catch unreachable;
        const target = try configureSkillTarget(&storage, &tmp);
        const healthy = try testing.configureTestSession(&storage, "healthy-target");
        const caller = try store_module.testingConfigurePeerSender(&storage, "pump-sender");
        const first = try store_module.testingProposeMessageAgentCalls(&storage, &tmp, caller.slice(), &.{
            .{ .id = target.slice(), .text = "first /demo" },
            .{ .id = healthy.slice(), .text = "second" },
        });
        _ = try storage.sendAgentMessage(first, target.slice(), .{});
        _ = try storage.sendAgentMessage((try storage.nextCoreWork(.fromFree(1, true))).?.action.binding, healthy.slice(), .{});
        try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM content WHERE " ++ text, .{length}));
        try testing.handDelete(&storage, damage, .{length});
        for (0..8) |_| {
            if (!try storage.pollMail(bindMail, .{})) break;
        } else return error.TestUnexpectedResult;
        try std.testing.expect(!storage.isFenced());
        try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{target.slice()}));
        try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{healthy.slice()}));
    }
}

test "message_agent live delivery drains the older pair head and the pump resumes across both boundaries" {
    const testing = store_module.testing;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try testing.testingSqliteStore(&storage, &tmp, io);
    defer storage.close() catch unreachable;
    const target = try configureSkillTarget(&storage, &tmp);
    const caller = try store_module.testingConfigurePeerSender(&storage, "pump-sender");
    const first = try store_module.testingProposeMessageAgentCalls(&storage, &tmp, caller.slice(), &.{
        .{ .id = target.slice(), .text = "first /demo" },
        .{ .id = target.slice(), .text = "second" },
        .{ .id = target.slice(), .text = "third /demo" },
        .{ .id = target.slice(), .text = "fourth" },
    });
    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
    var parts: TestParts = undefined;
    parts.attach(&host, undefined);
    var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .slots = .{ .pool = undefined } };
    var native: NativeTurn = .{ .run = &dispatch, .reactor = null, .workspace = undefined, .measurement = undefined, .hosted = undefined, .attempts = undefined };
    _ = try storage.sendAgentMessage(first, target.slice(), .{});
    const second = (try storage.nextCoreWork(.fromFree(1, true))).?.action;
    try std.testing.expectEqual(.admitted, runMessageAgent(&dispatch, &second));
    while (try native.pollMail()) {}
    const count = testing.queryU64;
    try std.testing.expectEqual(2, try count(&storage, "SELECT count(*) FROM session_mail WHERE kind='message' AND delivered=1", .{}));
    try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM context_capture WHERE name='demo' AND session_ref=?1", .{target.slice()}));

    _ = try storage.sendAgentMessage((try storage.nextCoreWork(.fromFree(1, true))).?.action.binding, target.slice(), .{});
    try storage.close();
    try testing.testingSqliteStore(&storage, &tmp, io);
    try std.testing.expect(try native.pollMail());
    try std.testing.expectEqual(2, try count(&storage, "SELECT count(*) FROM context_capture WHERE name='demo' AND session_ref=?1", .{target.slice()}));
    _ = try storage.sendAgentMessage((try storage.nextCoreWork(.fromFree(1, true))).?.action.binding, target.slice(), .{});
    try std.testing.expect(try native.pollMail());
    try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE kind='reply' AND delivered IS NULL", .{}));
    try storage.close();
    try testing.testingSqliteStore(&storage, &tmp, io);
    while (try native.pollMail()) {}
    try std.testing.expectEqual(4, try count(&storage, "SELECT count(*) FROM admission WHERE sender_session_ref=?1", .{caller.slice()}));
    try std.testing.expectEqual(4, try count(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='succeeded'", .{}));
    try std.testing.expect(host.lifecycle.launchAllowed());
}

test "parked Session mail is delivered by the Host loop's next poll after its proof wakes the dispatch wait" {
    const testing = store_module.testing;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try testing.testingSqliteStore(&storage, &tmp, io);
    defer storage.close() catch unreachable;
    const target = try configureSkillTarget(&storage, &tmp);
    const caller = try store_module.testingConfigurePeerSender(&storage, "park-sender");
    const first = try store_module.testingProposeMessageAgentCalls(&storage, &tmp, caller.slice(), &.{
        .{ .id = target.slice(), .text = "parked" },
    });
    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
    var parts: TestParts = undefined;
    parts.attach(&host, undefined);
    var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .slots = .{ .pool = undefined } };
    var native: NativeTurn = .{ .run = &dispatch, .reactor = null, .workspace = undefined, .measurement = undefined, .hosted = undefined, .attempts = undefined };
    _ = try storage.sendAgentMessage(first, target.slice(), .{});
    try storage.settle();
    host.lifecycle.dispatch_wake = try DispatchWake.init();
    defer host.lifecycle.dispatch_wake.deinit();
    var registration: store_module.Store.DispatchRegistration = undefined;
    storage.attachDispatch(&registration, storage.lanes(), host.lifecycle.dispatchSender());
    defer storage.detachDispatch(&registration);

    var stall: testing.SyncStall = .{};
    defer stall.open.set(io);
    storage.holdSyncForTesting(&stall);
    storage.mailState().testing.park = true;
    const group = storage.queue().groupForTesting();
    defer group.end();
    const delivered = "SELECT count(*) FROM session_mail WHERE kind='message' AND delivered=1";

    try std.testing.expect(!try native.pollMail());
    try std.testing.expectEqual(0, try testing.queryU64(&storage, delivered, .{}));
    host.lifecycle.resetDispatchWake();
    try std.testing.expect(!try native.pollMail());
    try std.testing.expect(!host.lifecycle.dispatchWakeIsSet());

    stall.open.set(io);
    host.lifecycle.awaitDispatchWake(5000, &.{});
    try std.testing.expect(host.lifecycle.dispatchWakeIsSet());
    for (0..16) |_| {
        if (storage.mailState().parked == null) break;
        host.lifecycle.resetDispatchWake();
        if (try native.pollMail()) continue;
        if (storage.mailState().parked == null) break;
        host.lifecycle.awaitDispatchWake(5000, &.{});
        try std.testing.expect(host.lifecycle.dispatchWakeIsSet());
    }
    try std.testing.expectEqual(1, try testing.queryU64(&storage, delivered, .{}));
    try std.testing.expect(storage.mailState().parked == null);
}

test "Session mail owner exit reports a failed parked round through the delivery boundary" {
    const testing = store_module.testing;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try testing.testingSqliteStore(&storage, &tmp, io);
    defer storage.close() catch unreachable;
    const target = try configureSkillTarget(&storage, &tmp);
    const caller = try store_module.testingConfigurePeerSender(&storage, "park-sender");
    const first = try store_module.testingProposeMessageAgentCalls(&storage, &tmp, caller.slice(), &.{
        .{ .id = target.slice(), .text = "parked" },
    });
    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
    var parts: TestParts = undefined;
    parts.attach(&host, undefined);
    var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .slots = .{ .pool = undefined } };
    var native: NativeTurn = .{ .run = &dispatch, .reactor = null, .workspace = undefined, .measurement = undefined, .hosted = undefined, .attempts = undefined };
    _ = try storage.sendAgentMessage(first, target.slice(), .{});
    try storage.settle();
    host.lifecycle.dispatch_wake = try DispatchWake.init();
    defer host.lifecycle.dispatch_wake.deinit();
    var registration: store_module.Store.DispatchRegistration = undefined;
    storage.attachDispatch(&registration, storage.lanes(), host.lifecycle.dispatchSender());
    defer storage.detachDispatch(&registration);

    var stall: testing.SyncStall = .{};
    defer stall.open.set(io);
    storage.holdSyncForTesting(&stall);
    storage.mailState().testing.park = true;
    const group = storage.queue().groupForTesting();
    defer group.end();
    const delivered = "SELECT count(*) FROM session_mail WHERE kind='message' AND delivered=1";

    try std.testing.expect(!try native.pollMail());
    try std.testing.expect(storage.mailState().parked != null);
    try std.testing.expectEqual(0, try testing.queryU64(&storage, delivered, .{}));
    stall.open.set(io);
    try storage.settle();
    store_module.fenceForTesting(&storage, error.TestStoreFenced);
    dispatch.shared.lifecycle.finishParkedMailOnExit(dispatch.shared.store);
    try std.testing.expect(!host.lifecycle.launchAllowed());
    try std.testing.expect(storage.mailState().parked == null);
    try std.testing.expect(storage.mailState().notice_pending.load(.acquire));
    try std.testing.expect(storage.mailState().pairs.pending().queued);
    var members = storage.mailState().pairs.members.valueIterator();
    while (members.next()) |entry| try std.testing.expect(entry.state != .serving);
    try std.testing.expectEqual(0, try testing.queryU64(&storage, delivered, .{}));
}

test "a search indexing failure fences dispatch with its own error as the cause for corpus damage and SQLite errors" {
    try checkCorpusFailure(.checkpoint);
    try checkCorpusFailure(.statement);
}

fn checkCorpusFailure(fault: enum { checkpoint, statement }) !void {
    const HostDiagnostics = @import("HostDiagnostics.zig");
    const testing = store_module.testing;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try testing.testingSqliteStore(&storage, &tmp, io);
    defer storage.close() catch unreachable;
    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
    var parts: TestParts = undefined;
    parts.attach(&host, undefined);
    var writer = try HostDiagnostics.open(io, tmp.dir, HostDiagnostics.default_cap_bytes);
    defer writer.close();
    host.lifecycle.attachDiagnostics(&writer);
    var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .slots = .{ .pool = undefined } };
    const detail: []const u8 = switch (fault) {
        .checkpoint => blk: {
            try testing.exec(&storage, "UPDATE store SET corpus_indexed=-1", .{});
            break :blk "\"detail\":\"CorruptStore\"";
        },
        .statement => blk: {
            const session = try testing.configureTestSession(&storage, "pending");
            try testing.submitTestMessageParts(&storage, &tmp, "parts", session.slice(), &.{ .{ .bytes = "first" }, .{ .bytes = "second" } });
            try testing.failReadsOf(&storage, "content_part");
            break :blk "\"detail\":\"StatementFailed\"";
        },
    };
    var pace: corpus_pace.Pace = .{};
    try std.testing.expectEqual(corpus_pace.Step.current, catchUpCorpus(&dispatch, &pace));
    try std.testing.expect(host.lifecycle.stopping());
    var buffer: [4096]u8 = undefined;
    const line = try tmp.dir.readFile(io, "diagnostics/host-1.jsonl", &buffer);
    try std.testing.expect(std.mem.indexOf(u8, line, "\"phase\":\"session search indexing\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, detail) != null);
}

test "a child result parked behind a slow sync reaches its parent on the loop's next poll after an unrelated turn" {
    const testing = store_module.testing;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try testing.testingSqliteStore(&storage, &tmp, io);
    defer storage.close() catch unreachable;
    const parent = try configureSkillTarget(&storage, &tmp);
    const child = try testing.configureTestSession(&storage, "slow-child");
    const unrelated = try testing.configureTestSession(&storage, "other-child");
    try testing.attach(&storage, parent.slice(), child.slice());
    try testing.submitTestMessage(&storage, &tmp, "child-task", "child-task", child.slice(), "work");
    const failed = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try storage.settleModelAttemptFailure(failed, .{ .correlated = .{ .code = "provider_http_400", .request_id = .{}, .report = .ofMessage("Failed at /demo") } }, .ordinary, .{});
    try storage.settle();
    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
    var parts: TestParts = undefined;
    parts.attach(&host, undefined);
    var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .slots = .{ .pool = undefined } };
    var native: NativeTurn = .{ .run = &dispatch, .reactor = null, .workspace = undefined, .measurement = undefined, .hosted = undefined, .attempts = undefined };
    host.lifecycle.dispatch_wake = try DispatchWake.init();
    defer host.lifecycle.dispatch_wake.deinit();
    var registration: store_module.Store.DispatchRegistration = undefined;
    storage.attachDispatch(&registration, storage.lanes(), host.lifecycle.dispatchSender());
    defer storage.detachDispatch(&registration);

    var stall: testing.SyncStall = .{};
    defer stall.open.set(io);
    storage.holdSyncForTesting(&stall);
    storage.mailState().testing.park = true;
    const group = storage.queue().groupForTesting();
    defer group.end();
    const parent_admissions = "SELECT count(*) FROM admission WHERE session_ref=?1";

    try std.testing.expect(!try native.pollMail());
    try std.testing.expectEqual(0, try testing.queryU64(&storage, parent_admissions, .{parent.slice()}));

    try testing.submitTestMessage(&storage, &tmp, "unrelated-task", "unrelated-task", unrelated.slice(), "work");
    const other = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try storage.settleModelAttemptFailure(other, .{ .correlated = .{ .code = "provider_http_400", .request_id = .{}, .report = .ofMessage("Failed at /demo") } }, .ordinary, .{});
    try std.testing.expectEqual(0, try testing.queryU64(&storage, parent_admissions, .{parent.slice()}));

    stall.open.set(io);
    host.lifecycle.awaitDispatchWake(5000, &.{});
    try std.testing.expect(host.lifecycle.dispatchWakeIsSet());
    for (0..16) |_| {
        host.lifecycle.resetDispatchWake();
        if (try native.pollMail()) continue;
        if (storage.mailState().parked == null) break;
        host.lifecycle.awaitDispatchWake(5000, &.{});
        try std.testing.expect(host.lifecycle.dispatchWakeIsSet());
    }
    try std.testing.expectEqual(1, try testing.queryU64(&storage, parent_admissions, .{parent.slice()}));
    try std.testing.expect(storage.mailState().parked == null);
}

test "Session mail reconciles a committed Stop after a later bind fails and the receipt replays" {
    const testing = store_module.testing;
    const failBind = struct {
        fn bind(_: std.mem.Allocator, _: *store_module.Store, _: []const u8, _: store_module.Store.MailBinding) !?store_module.MessageCapture {
            return error.OutOfMemory;
        }
    }.bind;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const parent = try testing.configureTestSession(&storage, "stop-parent");
    var child = try testing.configureTestSession(&storage, "stop-child");
    var target = try testing.configureTestSession(&storage, "message-target");
    if (std.mem.lessThan(u8, target.slice(), child.slice())) std.mem.swap(@TypeOf(child), &child, &target);
    try testing.attach(&storage, parent.slice(), child.slice());
    const sender = try store_module.testingConfigurePeerSender(&storage, "message-sender");
    const action = try store_module.testingProposeMessageAgentCalls(&storage, &tmp, sender.slice(), &.{.{ .id = target.slice(), .text = "hello" }});
    try testing.submitTestMessage(&storage, &tmp, "child-task", "child-task", child.slice(), "work");
    var admitted = (try storage.admitNextModelAttempt(.{})).?;
    try testing.drainPeerMail(&storage);

    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
    var parts: TestParts = undefined;
    parts.attach(&host, undefined);
    var records: [1]execution.CustodyRecord = @splat(.{});
    var owner: execution_owner.Execution = undefined;
    owner.init(&records, null, host.lifecycle, &host.scratch_used, null);
    var entries: [1]Slots.Entry = undefined;
    var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &owner, .slots = .{ .pool = &owner.custody, .table = Slots.testSlots(&entries, &.{}) } };
    const slot = dispatch.slots.at(0);
    try std.testing.expectEqual(slot, try dispatch.slots.attachSlot(dispatch.slots.take().?, &admitted.permit));
    slot.model_preparing.queued = true;
    slot.model_preparing.watch = admitted.watch;
    const work = try pages.Mapped(Workspace).map();
    defer work.unmap();
    var measurement: lifecycle_measurement.Measurement = .{};
    var hosted: HostedActions = .{};
    var native: NativeTurn = .{ .run = &dispatch, .reactor = null, .workspace = work.value, .measurement = &measurement, .hosted = &hosted, .attempts = owner.attempts(&storage, host.probes, null) };
    const stop = try store_module.testingCompleteSessionStop("stop", parent.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    _ = try storage.sendAgentMessage(action, target.slice(), .{});
    try reconcileControlsLive(native.run, native.workspace);
    try std.testing.expect(slot.* == .model_preparing);

    const before = storage.controlGeneration();
    try std.testing.expectError(error.OutOfMemory, storage.pollMail(failBind, .{}));
    const generation = storage.controlGeneration();
    try std.testing.expect(generation != before);
    try std.testing.expect(try native.pollMail());
    try reconcileControlsLive(native.run, native.workspace);
    try std.testing.expect(slot.* == .free);
    try std.testing.expectEqual(generation, storage.controlGeneration());
    while (try native.pollMail()) {}
    try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='succeeded'", .{}));
}

test "stop delivery leaves out a damaged frame and tries it again after restart" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    const case: store_module.testing.Case = .{ .engine = .sqlite };
    try store_module.testing.testingStore(&case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const testing = store_module.testing;
    const parent = try testing.configureTestSession(&storage, "stop-parent");
    const child = try testing.configureTestSession(&storage, "stop-child");
    try testing.attach(&storage, parent.slice(), child.slice());
    const stop = try store_module.testingCompleteSessionStop("stop-conflict", parent.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    try testing.exec(&storage, "UPDATE session_mail SET inline_value=X'020000' WHERE kind='stop'", .{});
    try expectDeliveryLeftOut(&storage);
    try storage.close();
    try store_module.testing.testingStore(&case, &storage, &tmp, std.testing.io);
    try expectDeliveryLeftOut(&storage);
}

fn expectDeliveryLeftOut(storage: *store_module.Store) !void {
    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = undefined, .store = storage };
    var parts: TestParts = undefined;
    parts.attach(&host, undefined);
    var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .slots = .{ .pool = undefined } };
    var native: NativeTurn = .{ .run = &dispatch, .reactor = null, .workspace = undefined, .measurement = undefined, .hosted = undefined, .attempts = undefined };
    while (try native.pollMail()) {}
    try std.testing.expect(host.lifecycle.launchAllowed());
    try std.testing.expect(!storage.isFenced());
    try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(storage, "SELECT count(*) FROM session_mail WHERE kind='stop'", .{}));
}

test "failed admission releases its reservation and fences the Store and dispatch" {
    const Kind = enum { bash, retry, message, tool_continuation };
    inline for (std.meta.tags(Kind)) |kind| {
        for ([_]bool{ false, true }) |with_sibling| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var root_buffer: [protocol.max_store_bytes]u8 = undefined;
            const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
            var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
            const database = try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite3", .{root});
            var storage: store_module.Store = undefined;
            try store_module.opening.open(&storage, std.testing.io, database, root);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var directory = try std.Io.Dir.cwd().openDir(std.testing.io, ".", .{});
            defer directory.close(std.testing.io);
            const workspace = workspace_buffer[0..try directory.realPath(std.testing.io, &workspace_buffer)];
            var command: wire_request.ConfigureCommand = .{};
            try command.key.set("failed-admission-config");
            command.configuration.workspace.state = .value;
            try command.configuration.workspace.value.set(workspace);
            command.configuration.provider.state = .value;
            try command.configuration.provider.value.set("codex");
            command.configuration.model.state = .value;
            try command.configuration.model.value.set("model-a");
            command.configuration.tools = try .of(&.{ "bash", "web_search" });
            command.configuration.permission_mode.state = .value;
            try command.configuration.permission_mode.value.set("bypass");
            command.configuration.compaction_trigger.state = .value;
            try command.configuration.compaction_trigger.value.set("115200");
            command.configuration.reasoning_effort.state = .explicit_null;
            const configured = try storage.configure(&command, .{});
            try std.testing.expect(configured == .accepted);
            const file = try tmp.dir.createFile(std.testing.io, "failed-admission-message", .{ .read = true });
            try file.writeStreamingAll(std.testing.io, "hello");
            try file.sync(std.testing.io);
            var message: wire_request.MessageCommand = .{};
            try message.key.set("failed-admission-key");
            message.session = configured.accepted.session;
            message.text = .{
                .state = .value,
                .file = file,
                .length = 5,
                .digest = protocol.contentDigest("hello"),
            };
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}) == .accepted);
            if (kind != .message) {
                try std.testing.expectError(
                    error.InjectedAttemptCommitFailure,
                    storage.admitModelAttempt(.message, .{ .attempt_before_commit = true }),
                );
                try std.testing.expect(storage.isFenced());
            }

            var records: [3]execution.CustodyRecord = @splat(.{});
            var host = Fixture{
                .io = std.testing.io,
                .allocator = std.testing.allocator,
                .lease = undefined,
                .store = &storage,
            };
            var host_parts: TestParts = undefined;
            host_parts.attach(&host, undefined);
            var execution_state: execution_owner.Execution = undefined;
            execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
            var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
            host_parts.probes.hooks = .{ .failures = if (kind == .message) .initOne(.attempt_before_commit) else .empty };
            var slots_entries: [3]Slots.Entry = undefined;
            run.slots.table = Slots.testSlots(&slots_entries, &.{ .free, .free, .free });
            run.bash_scan = .fixed((&test_places)[0..1]);
            var memo_entries: [3]model_adapter.HistoryMemos.Entry = undefined;
            run.history_memos = .of(&memo_entries, "");
            defer run.history_memos.deinit(std.testing.io);
            const sibling = if (with_sibling) execution_state.custody.reserve().? else null;
            if (sibling) |token| {
                var permit = store_module.DispatchPermit{ .binding = .{
                    .session = "abcdef".*,
                    .turn_id = 17,
                    .operation_id = 23,
                    .attempt_ordinal = 2,
                } };
                const binding = try execution_state.custody.attach(token, &permit);
                run.slots.table.set(run.slots.at(token.index), .{ .model_preparing = .{ .token = token, .binding = binding } });
            }
            defer if (sibling) |token| {
                execution_state.custody.detach(token) catch unreachable;
                execution_state.custody.cleanupComplete(token) catch unreachable;
            };
            const baseline: usize = if (with_sibling) 1 else 0;
            var model_preparation: model_adapter.Preparation = undefined;
            var admission_preparation: store_module.ModelAdmissionPreparation = undefined;
            admission_preparation.init();
            defer admission_preparation.deinit();
            const engine_workspace = try pages.Mapped(Workspace).map();
            defer engine_workspace.unmap();
            const progress = switch (kind) {
                .bash => offlineBashAdmission(&run, DispatchCapacity.fromFree(run.slots.freeSlots(), false), .{ .store = host.store, .lifecycle = host.lifecycle, .probes = host.probes, .custody = &execution_state.custody, .background_after_ms = 30_000 }, engine_workspace.value),
                .retry => offlineRetryAdmission(&run, &model_preparation),
                .message => offlineModelAdmission(&run, .message, &model_preparation, &admission_preparation),
                .tool_continuation => offlineModelAdmission(&run, .tool_continuation, &model_preparation, &admission_preparation),
            };
            try std.testing.expectEqual(execution_turn.Admission.retry_later, progress);
            try std.testing.expect(storage.isFenced());
            try std.testing.expect(!host.lifecycle.launchAllowed());
            try std.testing.expectEqual(baseline, run.slots.status().occupied);
            try std.testing.expectEqual(baseline, execution_state.custody.occupied());
            try Slots.checkSlotCustodyAgreement(run.slots.table.entries(), &execution_state.custody, null);

            var reused: [records.len]execution.CustodyToken = undefined;
            const free = records.len - baseline;
            for (reused[0..free]) |*token| token.* = execution_state.custody.reserve() orelse return error.TestExpectedCapacity;
            try std.testing.expect(execution_state.custody.reserve() == null);
            for (reused[0..free]) |token| try execution_state.custody.releaseUnused(token);
            try std.testing.expectEqual(baseline, execution_state.custody.occupied());
        }
    }
}

test "while a call prepares, one admission queues every ready chat without a request start, and the next admission starts the oldest queued call before any newcomer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const database = try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite3", .{root});
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, database, root);
    defer storage.close() catch unreachable;
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var directory = try std.Io.Dir.cwd().openDir(std.testing.io, ".", .{});
    defer directory.close(std.testing.io);
    const workspace = workspace_buffer[0..try directory.realPath(std.testing.io, &workspace_buffer)];
    var sessions: [2]@FieldType(@import("command_reply.zig").AcceptedConfiguration, "session") = undefined;
    for (0..2) |i| {
        var name: [32]u8 = undefined;
        var command: wire_request.ConfigureCommand = .{};
        try command.key.set(try std.fmt.bufPrint(&name, "queued-config-{d}", .{i}));
        command.configuration.workspace.state = .value;
        try command.configuration.workspace.value.set(workspace);
        command.configuration.provider.state = .value;
        try command.configuration.provider.value.set("codex");
        command.configuration.model.state = .value;
        try command.configuration.model.value.set("model-a");
        command.configuration.permission_mode.state = .value;
        try command.configuration.permission_mode.value.set("bypass");
        command.configuration.reasoning_effort.state = .explicit_null;
        const configured = try storage.configure(&command, .{});
        try std.testing.expect(configured == .accepted);
        sessions[i] = configured.accepted.session;
        const file = try tmp.dir.createFile(std.testing.io, try std.fmt.bufPrint(&name, "queued-message-{d}", .{i}), .{ .read = true });
        try file.writeStreamingAll(std.testing.io, "hello");
        try file.sync(std.testing.io);
        var message: wire_request.MessageCommand = .{};
        try message.key.set(try std.fmt.bufPrint(&name, "queued-key-{d}", .{i}));
        message.session = configured.accepted.session;
        message.text = .{ .state = .value, .file = file, .length = 5, .digest = protocol.contentDigest("hello") };
        defer message.removeTemporaryContent(std.testing.io) catch unreachable;
        try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}) == .accepted);
    }

    var paths: platform.Paths = .{};
    try paths.scratch.set(root);
    var lease = platform.StoreLease{ .io = std.testing.io, .paths = paths, .store_dir = undefined, .lock_file = undefined };
    var records: [4]execution.CustodyRecord = @splat(.{});
    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &lease, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
    run.scratch_budget = .{ .used = &host.scratch_used, .limit = 1024 * 1024 };
    var slots_entries: [4]Slots.Entry = undefined;
    run.slots.table = Slots.testSlots(&slots_entries, &.{ .free, .free, .free, .free });
    run.bash_scan = .fixed((&test_places)[0..1]);
    var memo_entries: [4]model_adapter.HistoryMemos.Entry = undefined;
    run.history_memos = .of(&memo_entries, "");
    defer run.history_memos.deinit(std.testing.io);
    const preparing = execution_state.custody.reserve().?;
    var permit = store_module.DispatchPermit{ .binding = .{ .session = "abcdef".*, .turn_id = 17, .operation_id = 23, .attempt_ordinal = 2 } };
    const preparing_binding = try execution_state.custody.attach(preparing, &permit);
    run.slots.table.set(run.slots.at(preparing.index), .{ .model_preparing = .{ .token = preparing, .binding = preparing_binding } });
    try std.testing.expect(modelLaneBusy(&run, 0));
    _ = try storage.dispatchWork(false, run.dispatchCapacity());

    var model_preparation: model_adapter.Preparation = undefined;
    var admission_preparation: store_module.ModelAdmissionPreparation = undefined;
    admission_preparation.init();
    defer admission_preparation.deinit();
    try std.testing.expectEqual(execution_turn.Admission.admitted, offlineModelAdmission(&run, .message, &model_preparation, &admission_preparation));
    try std.testing.expectEqual(@as(usize, 3), run.slots.table.count(.model_preparing));
    try std.testing.expectEqual(run.slots.at(preparing.index), startedModel(&run, 0).?);
    var queued: [2]store_module.AttemptBinding = undefined;
    var walk = run.slots.each(.model_preparing);
    var found: usize = 0;
    while (walk.next()) |slot| if (slot.model_preparing.queued) {
        queued[found] = slot.model_preparing.binding;
        found += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), found);
    try std.testing.expect(queued[0].operation_id < queued[1].operation_id);

    run.release(run.slots.at(preparing.index));
    try std.testing.expect(!modelLaneBusy(&run, 0));
    try std.testing.expect(beginLaneAdvance(&run, 0, &model_preparation, 1, 1) == .done);
    const started = startedModel(&run, 0) orelse return error.TestExpectedStart;
    try std.testing.expectEqual(queued[0], started.model_preparing.binding);
    try std.testing.expect(model_preparation.state.active);
    try Slots.checkSharedPreparation(run.slots.table.entries(), &.{&model_preparation}, null);
    var workspace_state: Workspace = undefined;
    workspace_state.extra = .{};
    workspace_state.lane0.model_preparation = model_preparation;
    for ([_][]const u8{ "queued-stop-1", "queued-stop-0" }, [_]usize{ 1, 0 }) |key, index| {
        var stop: protocol.SessionStopCommand = .{};
        try stop.key.set(key);
        try stop.session.set(sessions[index].slice());
        try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
        try reconcileControlsLive(&run, &workspace_state);
        if (index == 1) {
            try std.testing.expectEqual(@as(usize, 1), run.slots.table.count(.model_preparing));
            try std.testing.expectEqual(started, startedModel(&run, 0).?);
            try std.testing.expect(workspace_state.lane0.model_preparation.state.active);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), run.slots.table.count(.model_preparing));
    try std.testing.expect(!workspace_state.lane0.model_preparation.state.active);
}

test "closed Bash delivery retains its payload with detached custody" {
    var records: [2]execution.CustodyRecord = @splat(.{});
    var lease = platform.StoreLease{
        .io = std.testing.io,
        .paths = .{},
        .store_dir = undefined,
        .lock_file = undefined,
    };
    var host = Fixture{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .lease = &lease,
        .store = undefined,
    };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
    const token = execution_state.custody.reserve().?;
    var permit = store_module.ActionDispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .parent_operation_id = 1,
        .action_id = 2,
    } };
    const binding = try execution_state.custody.attach(token, &permit);
    var slots_entries: [1]Slots.Entry = undefined;
    var command = Slots.testExecution(1, .now(std.testing.io, .awake), 100, null);
    run.slots.table = Slots.testSlots(&slots_entries, &.{
        .{ .bash = .{
            .attempt = testAttempt(testing_parts.sharedOf(&host), &execution_state.custody, token, binding),
            .execution = &command,
        } },
    });
    try Slots.checkSlotCustodyAgreement(run.slots.table.entries(), &execution_state.custody, null);

    try std.testing.expect(execution_state.custody.claimTerminalDelivery(token));
    closeBashDelivery(&run, run.slots.at(0));
    try std.testing.expect(run.slots.at(0).bash.delivery == .closed);
    try execution_state.custody.checkDetached(token, .{ .action = binding });
    try Slots.checkSlotCustodyAgreement(run.slots.table.entries(), &execution_state.custody, null);
    run.slots.at(0).bash.delivery.closed.reclaim_failed = true;
    try Slots.checkSlotCustodyAgreement(run.slots.table.entries(), &execution_state.custody, null);

    const second = execution_state.custody.reserve().?;
    var second_permit = store_module.ActionDispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 4,
        .parent_operation_id = 4,
        .action_id = 5,
    } };
    const second_binding = try execution_state.custody.attach(second, &second_permit);
    const bad = Slots.testEntries(2, .{
        .{ .bash = .{
            .attempt = .{ .parts = undefined, .token = second, .labels = undefined, .background_after_ms = null, .binding = second_binding },
            .execution = undefined,
            .delivery = .{ .closed = .{
                .closing = .{ .custody = &execution_state.custody, .token = second },
                .reclaim_at = std.Io.Clock.Timestamp.now(std.testing.io, .awake),
            } },
        } },
        .free,
    });
    var both = Slots.testEntries(2, .{ run.slots.at(0).*, bad[0].slot });
    try std.testing.expectError(error.InvalidCustodyTransition, Slots.checkSlotCustodyAgreement(&both, &execution_state.custody, null));
    try execution_state.custody.detach(second);
    try execution_state.custody.cleanupComplete(second);
    try execution_state.custody.cleanupComplete(token);
    run.slots.table.set(run.slots.at(0), .free);
    try Slots.checkSlotCustodyAgreement(run.slots.table.entries(), &execution_state.custody, null);
}

test "Bash launches while a sibling waits for its first or later argument window in either order" {
    const Window = struct {
        fn deliver(buffer: *BashLane, request: store_module.LaneUnit.Request, window: *[bash.copy_window_bytes]u8) !bool {
            const read = request.arguments;
            const length = try read.reader.read(read.start, read.into);
            bash.Preparation.acceptWindow(read.reader, read.start, length);
            var progress = buffer.preparation.advance(&buffer.prepared, window);
            switch (progress) {
                .pending => return false,
                .prepared => return true,
                .failed => |*failure| {
                    try failure.cleanup.cleanup(buffer.preparation.scratch);
                    return failure.cause;
                },
            }
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module.testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const command = "read -r line; test ${#line} = 8192";
    const descriptor = "{\"cmd\":\"" ++ command ++ "\",\"stdin\":\"" ++ @as([8192]u8, @splat('x')) ++ "\",\"timeout_ms\":null,\"description\":\"Check input\"}";
    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, descriptor, .{});
    defer std.testing.allocator.free(encoded);
    const content = try store_module.testingPublicProjection(&storage, &tmp, &.{.{ .encoded = encoded[1 .. encoded.len - 1], .decoded = descriptor }});
    const location = try storage.openActivityContent(&content);
    const root = storage.selector.slice();
    var used: std.atomic.Value(u64) = .init(0);
    const scratch: bash.Scratch = .{ .io = std.testing.io, .path = root, .budget = .{ .used = &used, .limit = 32768 } };
    const memory = try pages.Mapped(BashLaneMemory).map();
    defer memory.unmap();
    const lanes = memory.value;
    defer lanes.releaseAll();
    var window: [bash.copy_window_bytes]u8 = undefined;
    for ([_]u8{ 0, 1 }) |held| for (0..3) |before| {
        var uses = [_]bash_lanes.Use{ .{ .lane = 0, .stage = .queued }, .{ .lane = 1, .stage = .queued } };
        var pending: store_module.LaneUnit.Request = undefined;
        uses[1 - held].available = false;
        for ([_]u8{ held, 1 - held }) |lane| {
            uses[lane].available = true;
            try std.testing.expectEqual(@as(?usize, lane), BashLanes.nextToPrepare(&uses));
            try std.testing.expect(lanes.reserve(lane));
            const buffer = lanes.at(lane);
            const id: u64 = 11 + lane;
            buffer.input = .{
                .binding = .{ .session = "abcdef".*, .action_id = id, .parent_operation_id = 1, .turn_id = 1 },
                .session = content.session,
                .sender_handle = .{},
                .runner = .{ .bash = .{ .workspace = .{}, .arguments = .{ .content_id = @intCast(location.content_id), .reference = location.reference } } },
                .arguments = location.reference,
                .timeout_ms = 10000,
            };
            try buffer.input.runner.bash.workspace.set(root);
            uses[lane].stage = .preparing;
            if (buffer.preparation.start(scratch, std.testing.allocator, location, &.{}, &buffer.input, root, default_bash_path, id, .{})) |initial| {
                var failure = initial;
                try failure.cleanup.cleanup(scratch);
                return failure.cause;
            }
            if (lane == held) {
                for (0..before) |_| try std.testing.expect(!try Window.deliver(buffer, buffer.preparation.windowRequest().?, &window));
                pending = buffer.preparation.windowRequest().?;
                uses[lane].available = false;
                continue;
            }
            while (!try Window.deliver(buffer, buffer.preparation.windowRequest().?, &window)) {}
            defer buffer.prepared.cleanup() catch unreachable;
            var refused: bash.ArgumentSizes = .{};
            var child = try buffer.prepared.launch(bash.default_facts, null, &refused, &test_places, &.unopened);
            const service = .{ .execution = &child, .scratch = scratch, .window = &window };
            try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(10)), service, bash_service.retired);
            const result = child.resultCode(scratch);
            if (child.reclaimCaptures(scratch, std.testing.allocator)) |failure| return failure.err;
            try std.testing.expectEqual(store_module.ActionResolutionCode.succeeded, result);
        }
        const stalled = lanes.at(held);
        while (!try Window.deliver(stalled, pending, &window)) pending = stalled.preparation.windowRequest().?;
        try std.testing.expectEqualStrings(command, stalled.prepared.command.?);
        try stalled.prepared.cleanup();
        try std.testing.expectEqual(@as(u64, 0), used.load(.monotonic));
    };
}

test "Bash lane memory beyond the first lane, and the first lane's arguments head, is mapped when a lane is reserved and unmapped when it is released" {
    const memory = try pages.Mapped(BashLaneMemory).map();
    defer memory.unmap();
    const lanes = memory.value;
    defer lanes.releaseAll();
    try std.testing.expect(lanes.head(0) == null);
    try std.testing.expect(lanes.reserve(0));
    for (lanes.mapped) |held| try std.testing.expect(held == null);
    const named: store_module.StoredContent = .{ .content_id = 5, .reference = .{ .length = 1, .digest = @splat(0) } };
    try std.testing.expectEqual(0, lanes.head(0).?.of(named).len);
    try std.testing.expect(lanes.reserve(3));
    try std.testing.expect(lanes.reserve(15));
    try std.testing.expectEqual(0, lanes.head(3).?.of(named).len);
    lanes.head(3).?.start(named.reference);
    lanes.head(3).?.keep(0, "x");
    try std.testing.expectEqualStrings("x", lanes.head(3).?.of(named));
    const third = lanes.at(3);
    try std.testing.expect(lanes.reserve(3));
    try std.testing.expectEqual(third, lanes.at(3));
    third.input.timeout_ms = 7;
    lanes.at(0).input.timeout_ms = 9;
    lanes.release(&.{ 0, 3 });
    try std.testing.expect(lanes.head(0) == null);
    try std.testing.expect(lanes.mapped[2] == null);
    try std.testing.expect(lanes.mapped[14] != null);
    try std.testing.expectEqual(@as(u64, 9), lanes.at(0).input.timeout_ms);
    try std.testing.expect(lanes.reserve(3));
    try std.testing.expectEqual(@as(u64, 0), lanes.at(3).input.timeout_ms);
    try std.testing.expectEqual(0, lanes.head(3).?.of(named).len);
    lanes.releaseAll();
    try std.testing.expect(lanes.head(0) == null);
    for (lanes.mapped) |held| try std.testing.expect(held == null);
}

test "Bash admission maps lanes only for the ready demand, and a lane that cannot be mapped narrows the cohort" {
    const Memory = struct {
        refused: []const u8,
        reserved: [store_module.cohort_max]bool = @splat(false),

        fn reserve(memory: *@This(), lane: u8) bool {
            if (lane != 0 and std.mem.indexOfScalar(u8, memory.refused, lane) != null) return false;
            memory.reserved[lane] = true;
            return true;
        }
    };
    const Row = struct { free: []const u8, wanted: usize, refused: []const u8 = &.{}, lanes: []const u8 };
    const rows = [_]Row{
        .{ .free = &.{ 0, 1, 2, 3 }, .wanted = 0, .lanes = &.{} },
        .{ .free = &.{ 0, 1, 2, 3 }, .wanted = 1, .lanes = &.{0} },
        .{ .free = &.{ 2, 3, 4 }, .wanted = 1, .lanes = &.{2} },
        .{ .free = &.{ 0, 1, 2, 3 }, .wanted = 3, .lanes = &.{ 0, 1, 2 } },
        .{ .free = &.{ 0, 1, 2, 3 }, .wanted = 3, .refused = &.{ 1, 2, 3 }, .lanes = &.{0} },
        .{ .free = &.{ 0, 1, 2, 3 }, .wanted = 3, .refused = &.{1}, .lanes = &.{ 0, 2, 3 } },
        .{ .free = &.{ 1, 2 }, .wanted = 2, .refused = &.{ 1, 2 }, .lanes = &.{} },
    };
    for (rows) |row| {
        var memory: Memory = .{ .refused = row.refused };
        var free: [store_module.cohort_max]u8 = undefined;
        @memcpy(free[0..row.free.len], row.free);
        const lanes = reserveLanes(&memory, free[0..row.free.len], row.wanted);
        try std.testing.expectEqualSlices(u8, row.lanes, lanes);
        var mapped: usize = 0;
        for (memory.reserved) |held| mapped += @intFromBool(held);
        try std.testing.expectEqual(row.lanes.len, mapped);
    }
}

test "lane scratch resolves lane 0 inline and maps each extra lane once" {
    const mapped = try pages.Mapped(Workspace).map();
    defer mapped.unmap();
    const workspace = mapped.value;
    defer workspace.closeLanes(std.testing.io);
    try std.testing.expect(laneScratch(workspace, 0, true) == &workspace.lane0);
    try std.testing.expect(laneScratch(workspace, 1, true) == null);
    try std.testing.expect(!workspace.extra.mapped(1));
    const lane_one = laneScratch(workspace, 1, false).?;
    try std.testing.expect(workspace.extra.mapped(1));
    try std.testing.expect(laneScratch(workspace, 1, true) == lane_one);
    try std.testing.expect(laneScratch(workspace, 2, true) == null);
    try std.testing.expect(laneScratch(workspace, 15, false) != null);
    workspace.extra.release(1);
    try std.testing.expect(!workspace.extra.mapped(1));
}

test "lane scratch reclaims an extra lane only when it is mapped, unarmed and free of preparation" {
    const Row = struct { mapped: bool, busy: bool, armed: bool, want: bool };
    for ([_]Row{
        .{ .mapped = false, .busy = false, .armed = false, .want = false },
        .{ .mapped = false, .busy = false, .armed = true, .want = false },
        .{ .mapped = false, .busy = true, .armed = false, .want = false },
        .{ .mapped = false, .busy = true, .armed = true, .want = false },
        .{ .mapped = true, .busy = false, .armed = false, .want = true },
        .{ .mapped = true, .busy = false, .armed = true, .want = false },
        .{ .mapped = true, .busy = true, .armed = false, .want = false },
        .{ .mapped = true, .busy = true, .armed = true, .want = false },
    }) |row| try std.testing.expectEqual(row.want, laneReclaimable(.{ .mapped = row.mapped, .preparation_busy = row.busy, .settling_armed = row.armed }));
}

test "lane scratch keeps an armed settlement's extra lane mapped until settlement closes it on success or failure" {
    const io = std.testing.io;
    const mapped = try pages.Mapped(Workspace).map();
    defer mapped.unmap();
    const workspace = mapped.value;
    defer workspace.closeLanes(std.testing.io);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_path = root[0..try tmp.dir.realPath(io, &root)];
    var used: std.atomic.Value(u64) = .init(0);
    const budget = ScratchBudget{ .used = &used, .limit = 1024 * 1024 };
    const starting = used.load(.acquire);

    const lane = laneScratch(workspace, 1, false).?;
    try std.testing.expect(workspace.extra.mapped(1));
    var retained: ?named_scratch.Owner = null;
    try lane.startMetadata(io, root_path, "metadata", budget, .{}, &retained);
    try lane.startEventData(io, root_path, "data", budget, &retained);
    const record: output_format.OutputMetadataRecord = .{ .tag = .item, .start = 0, .length = 1 };
    try lane.metadata.append(&record);
    try lane.event_data.append(false, "{}");
    const response_bytes: u64 = 64;
    try std.testing.expect(budget.charge(response_bytes));
    const response_file = try tmp.dir.createFile(io, "response", .{ .read = true });
    lane.arm(.{
        .answered = .{ .owner = undefined, .request_id = .{} },
        .http_status = 200,
        .response = .{ .io = io, .file = response_file, .length = 0, .charged = response_bytes, .budget = budget },
    });
    try std.testing.expect(used.load(.acquire) > starting);

    var entries: [store_module.cohort_max + 1]Slots.Entry = undefined;
    var run: Run = .{ .shared = undefined, .settings = .{}, .execution = undefined, .slots = .{ .pool = undefined, .table = Slots.testSlots(&entries, &.{}) } };
    releaseIdleLanes(&run, workspace);
    try std.testing.expect(workspace.extra.mapped(1));
    try std.testing.expect(workspace.extra.settlingArmed(1));

    lane.closeSettling();
    try std.testing.expectEqual(starting, used.load(.acquire));
    try std.testing.expect(!workspace.extra.settlingArmed(1));
    releaseIdleLanes(&run, workspace);
    try std.testing.expect(!workspace.extra.mapped(1));
}

test "a lane's next reply reuses its scratch files after its mapping is released and sees only its own bytes" {
    const io = std.testing.io;
    const mapped = try pages.Mapped(Workspace).map();
    defer mapped.unmap();
    const workspace = mapped.value;
    defer workspace.closeLanes(io);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_path = root[0..try tmp.dir.realPath(io, &root)];
    var used: std.atomic.Value(u64) = .init(0);
    const budget = ScratchBudget{ .used = &used, .limit = 1024 * 1024 };
    var lane = laneScratch(workspace, 1, false).?;
    var retained: ?named_scratch.Owner = null;
    const record: output_format.OutputMetadataRecord = .{ .tag = .item, .start = 0, .length = 1 };

    try std.testing.expectError(error.InjectedMetadataUnlinkFailure, lane.startMetadata(io, root_path, "failed", budget, .{ .unlink = true }, &retained));
    retained.?.resources.?.removal = .native;
    _ = try retained.?.reclaim(root_path);

    try lane.startMetadata(io, root_path, "metadata", budget, .{}, &retained);
    try lane.startEventData(io, root_path, "data", budget, &retained);
    const files = [_]std.Io.File{ lane.metadata.file, lane.event_data.file };
    try lane.metadata.append(&record);
    try lane.metadata.append(&record);
    try lane.event_data.append(false, "a long first reply");
    lane.endEventData();
    lane.endMetadata();
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
    for (files) |file| try std.testing.expectEqual(@as(u64, 0), try file.length(io));

    workspace.extra.release(1);
    try std.testing.expect(!workspace.extra.mapped(1));
    lane = laneScratch(workspace, 1, false).?;
    try lane.startMetadata(io, "missing-scratch", "unused", budget, .{}, &retained);
    try lane.startEventData(io, "missing-scratch", "unused", budget, &retained);
    try std.testing.expectEqual(files[0].handle, lane.metadata.file.handle);
    try std.testing.expectEqual(files[1].handle, lane.event_data.file.handle);
    try lane.metadata.append(&record);
    try lane.event_data.append(false, "short");
    try lane.metadata.sealForRead();
    try lane.event_data.seal();
    try std.testing.expectEqual(@as(u64, output_format.output_metadata_record_bytes), try lane.metadata.file.length(io));
    var bytes: [32]u8 = undefined;
    try std.testing.expectEqualStrings("short", bytes[0..try lane.event_data.file.readPositionalAll(io, &bytes, 0)]);
    lane.endEventData();
    lane.endMetadata();
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
}

test "a lane opens a fresh scratch file when it cannot empty the one it kept" {
    const io = std.testing.io;
    const mapped = try pages.Mapped(Workspace).map();
    defer mapped.unmap();
    const workspace = mapped.value;
    defer workspace.closeLanes(io);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_path = root[0..try tmp.dir.realPath(io, &root)];
    var used: std.atomic.Value(u64) = .init(0);
    const budget = ScratchBudget{ .used = &used, .limit = 1024 * 1024 };
    const lane = laneScratch(workspace, 0, false).?;
    var retained: ?named_scratch.Owner = null;
    try tmp.dir.writeFile(io, .{ .sub_path = "stale", .data = "stale" });

    try lane.startMetadata(io, root_path, "metadata", budget, .{}, &retained);
    try lane.startEventData(io, root_path, "data", budget, &retained);
    try lane.metadata.append(&.{ .tag = .item, .start = 0, .length = 1 });
    try lane.event_data.append(false, "{}");
    lane.metadata.file.close(io);
    lane.metadata.file = try tmp.dir.openFile(io, "stale", .{});
    lane.files.metadata = lane.metadata.file;
    lane.event_data.file.close(io);
    lane.event_data.file = try tmp.dir.openFile(io, "stale", .{});
    lane.files.event_data = lane.event_data.file;
    lane.endEventData();
    lane.endMetadata();
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
    try std.testing.expect(lane.files.metadata == null);
    try std.testing.expect(lane.files.event_data == null);

    try lane.startMetadata(io, root_path, "next-metadata", budget, .{}, &retained);
    try lane.startEventData(io, root_path, "next-data", budget, &retained);
    try std.testing.expectEqual(@as(u64, 0), try lane.metadata.file.length(io));
    try std.testing.expectEqual(@as(u64, 0), try lane.event_data.file.length(io));
    try lane.event_data.append(false, "{}");
    lane.endEventData();
    lane.endMetadata();
}

test "a single preparation reads consecutive Store pages like a one-page reference" {
    const testing = store_module.testing;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |stale| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
        var storage: store_module.Store = undefined;
        try testing.testingSqliteStore(&storage, &tmp, io);
        defer storage.close() catch unreachable;
        const session = try testing.configureTestSession(&storage, "page-reader");
        try testing.submitTestMessage(&storage, &tmp, "page-task", "page-task", session.slice(), "work");
        var permit = (try storage.admitNextModelAttempt(.{})).?.permit;
        var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, undefined);
        var records: [1]execution.CustodyRecord = .{.{}};
        var owner: execution_owner.Execution = undefined;
        owner.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
        const token = owner.custody.reserve().?;
        const binding = try owner.custody.attach(token, &permit);
        defer owner.custody.cleanupComplete(token) catch unreachable;
        defer owner.custody.detach(token) catch unreachable;
        var preparation: model_adapter.Preparation = undefined;
        var reference: model_adapter.Preparation = undefined;
        inline for (.{ &preparation, &reference }) |item| {
            item.page.open(binding);
            var retained: ?named_scratch.Owner = null;
            try item.init(io, root, .{ .used = &host.scratch_used, .limit = 8 * 1024 * 1024 }, protocol.servedBuiltIns(.endpoint), null, .{}, &retained);
        }
        defer if (preparation.state.active) preparation.cancel();
        defer if (reference.state.active) reference.cancel();
        var round: LaneRound = .{ .preparation = &preparation, .slot = undefined, .owner = .{ .token = token, .binding = binding }, .progress = .pending };
        const probes = testing_parts.sharedOf(&host).probes;
        const initial = preparation.state.stage;
        round.readPages(&storage, probes);
        try std.testing.expect(round.progress == .pending and preparation.state.active);
        try std.testing.expectEqual(initial, preparation.state.stage);
        round.progress = preparation.advance(model_adapter.preparation_byte_allowance, model_adapter.preparation_item_allowance);
        try std.testing.expect(round.progress == .read);
        const stage = preparation.state.stage;
        if (stale) preparation.page.binding.turn_id += 1;
        round.readPages(&storage, probes);
        if (stale) {
            try std.testing.expect(round.progress == .failed and round.progress.failed == error.StaleAttemptBinding);
            try std.testing.expectEqual(stage, preparation.state.stage);
            try std.testing.expect(preparation.state.active and preparation.page.read != null);
            continue;
        }
        var progress = reference.advance(model_adapter.preparation_byte_allowance, model_adapter.preparation_item_allowance);
        var reads: usize = 0;
        while (progress == .read) : (reads += 1) {
            try storage.readRequestPage(&reference.page);
            progress = reference.proceed();
        }
        try std.testing.expect(reads > 1);
        try std.testing.expectEqual(std.meta.activeTag(progress), std.meta.activeTag(round.progress));
        try std.testing.expectEqual(reference.state.stage, preparation.state.stage);
        try std.testing.expectEqual(reference.state.active, preparation.state.active);
    }
}

test "retained named scratch blocks its slot until the same owner reclaims" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch_path_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const scratch_path_length = try tmp.dir.realPath(std.testing.io, &scratch_path_buffer);
    var paths: platform.Paths = .{};
    try paths.scratch.set(scratch_path_buffer[0..scratch_path_length]);
    var lease = platform.StoreLease{
        .io = std.testing.io,
        .paths = paths,
        .store_dir = undefined,
        .lock_file = undefined,
    };
    var scratch = try std.Io.Dir.cwd().openDir(std.testing.io, lease.paths.scratch.slice(), .{});
    defer scratch.close(std.testing.io);
    const primary = try scratch.createFile(std.testing.io, "named-direct.tmp", .{ .read = true });
    const secondary = try scratch.openFile(std.testing.io, "named-direct.tmp", .{});
    var scratch_used: std.atomic.Value(u64) = .init(9);
    var removal_gate: std.atomic.Value(bool) = .init(true);
    var records: [1]execution.CustodyRecord = @splat(.{});
    var host = Fixture{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .lease = &lease,
        .store = undefined,
    };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, &lease);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
    const token = execution_state.custody.reserve().?;
    var permit = store_module.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .operation_id = 1,
        .attempt_ordinal = 1,
    } };
    const binding = try execution_state.custody.attach(token, &permit);
    try std.testing.expectEqual(@as(u64, 1), binding.operation_id);
    try execution_state.custody.detach(token);
    var slots_entries: [1]Slots.Entry = undefined;
    run.slots.table = Slots.testSlots(&slots_entries, &.{.{ .named_scratch = .{
        .token = token,
        .owner = .init(
            std.testing.io,
            primary,
            secondary,
            "named-direct.tmp",
            .{ .used = &scratch_used, .limit = 9 },
            9,
            .{ .gated = &removal_gate },
        ),
    } }});

    const start = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    var retry_at = start;
    var reclaimed = false;
    errdefer if (!reclaimed) {
        removal_gate.store(false, .release);
        var retry = retry_at;
        _ = advanceRetainedCleanup(&run, retry, &retry);
    };
    try std.testing.expect(!advanceRetainedCleanup(&run, start, &retry_at));
    try execution_state.custody.checkDetached(token, null);
    try Slots.checkSlotCustodyAgreement(run.slots.table.entries(), &execution_state.custody, null);
    try Slots.checkSharedPreparation(run.slots.table.entries(), &.{}, null);
    try std.testing.expectEqual(@as(usize, 1), execution_state.custody.occupied());
    try std.testing.expectEqual(@as(usize, 0), run.slots.status().len - run.slots.status().occupied);
    try std.testing.expectEqual(@as(u64, 9), scratch_used.load(.acquire));
    _ = try scratch.statFile(std.testing.io, "named-direct.tmp", .{});

    try std.testing.expect(!advanceRetainedCleanup(&run, start, &retry_at));

    removal_gate.store(false, .release);
    try std.testing.expect(advanceRetainedCleanup(&run, retry_at, &retry_at));
    reclaimed = true;
    try execution_state.custody.checkFree(token);
    try Slots.checkSlotCustodyAgreement(run.slots.table.entries(), &execution_state.custody, null);
    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
    try std.testing.expectEqual(@as(usize, 1), run.slots.status().len - run.slots.status().occupied);
    try std.testing.expectEqual(@as(u64, 0), scratch_used.load(.acquire));
    try std.testing.expect(run.slots.at(0).* == .free);
    try std.testing.expectError(
        error.FileNotFound,
        scratch.statFile(std.testing.io, "named-direct.tmp", .{}),
    );
    try std.testing.expect(!advanceRetainedCleanup(&run, retry_at, &retry_at));
}

test "provider metadata uses shared scratch reclamation without widening its limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    const root_budget = ScratchBudget{ .used = &used, .limit = 104 };
    var entries: [2]output_retention.Entry = @splat(.{});
    var retention = output_retention.Queue.initialize(std.testing.io, root, root_budget, &entries);
    defer retention.cleanupAll();

    var stdout = output_retention.Spill.open(&retention, "stdout") orelse return error.TestUnexpectedResult;
    var stderr_file = output_retention.Spill.open(&retention, "stderr") orelse return error.TestUnexpectedResult;
    stdout.write("a");
    stderr_file.write("b");
    var retained_metadata: ?named_scratch.Owner = null;
    var metadata = try output_format.OutputMetadataWriter.init(
        std.testing.io,
        root,
        "metadata",
        retention.sharedBudget(),
        .{},
        &retained_metadata,
    );
    try std.testing.expectError(
        error.MetadataScratchExhausted,
        metadata.append(&.{ .tag = .usage, .start = 0, .length = 0 }),
    );
    try std.testing.expectEqual(@as(u64, 2), used.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), retention.occupied());

    stdout.close();
    stderr_file.close();
    stdout.keep();
    stderr_file.keep();
    try metadata.append(&.{ .tag = .usage, .start = 0, .length = 0 });
    try std.testing.expectEqual(@as(u64, 104), used.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), retention.occupied());
    metadata.deinit();
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));

    var limited = try output_format.OutputMetadataWriter.init(
        std.testing.io,
        root,
        "limited-metadata",
        retention.sharedBudget().narrowed(103),
        .{},
        &retained_metadata,
    );
    defer limited.deinit();
    try std.testing.expectError(
        error.MetadataScratchExhausted,
        limited.append(&.{ .tag = .usage, .start = 0, .length = 0 }),
    );
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
}

test "Host fences dispose admitted preparation without touching canonical state" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    for ([_]server_host.Phase{ .fenced, .stopping }) |phase| {
        var records: [1]execution.CustodyRecord = @splat(.{});
        var host = Fixture{
            .io = std.testing.io,
            .allocator = std.testing.allocator,
            .lease = undefined,
            .store = undefined,
        };
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, undefined);
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
        const token = execution_state.custody.reserve().?;
        var permit = store_module.DispatchPermit{ .binding = .{
            .session = "abcdef".*,
            .turn_id = 1,
            .operation_id = 1,
            .attempt_ordinal = 1,
        } };
        const binding = try execution_state.custody.attach(token, &permit);
        var preparation: model_adapter.Preparation = undefined;
        var retained: ?named_scratch.Owner = null;
        preparation.page = .{ .binding = binding };
        try preparation.init(
            std.testing.io,
            root,
            .{ .used = &host.scratch_used, .limit = 1024 },
            protocol.servedBuiltIns(.endpoint),
            null,
            .{},
            &retained,
        );
        try preparation.writer.write("partial request");
        var slots_entries: [1]Slots.Entry = undefined;
        run.slots.table = Slots.testSlots(&slots_entries, &.{.{ .model_preparing = .{
            .token = token,
            .binding = binding,
        } }});
        _ = host.lifecycle.advance(phase);
        var listings: listing_slot.ListingArray(ListingWork) = .initFill(.{ .fetch = undefined, .credential = null, .response = null });
        try std.testing.expect(advanceOfflineModelPreparation(
            &run,
            null,
            0,
            &preparation,
            .{ .fixed = &preparation.request },
            &listings,
            host.limits.request_preparation_byte_allowance,
            host.limits.request_preparation_item_allowance,
        ));
        try std.testing.expect(!preparation.state.active and !preparation.page.active);
        try std.testing.expect(run.slots.at(0).* == .free);
        try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
    }
}

test "an encode failure or a damaged Session history settles unanswered and releases request scratch" {
    const CountedEndpoint = struct {
        peer: *http.testing.Peer,
        reactor: provider.Reactor,
        credentials: provider.Credentials,
        requests: usize,

        fn init(self: *@This(), root: []const u8, budget: ScratchBudget) !void {
            self.requests = 0;
            const Counter = @This();
            self.peer = try http.testing.Peer.start(std.testing.allocator, .{
                .context = self,
                .on_request = struct {
                    fn received(peer: *http.testing.Peer, stream: *http.testing.Peer.Stream) void {
                        const counter: *Counter = @ptrCast(@alignCast(peer.options.context.?));
                        counter.requests += 1;
                        peer.respond(stream, 200, "ok");
                    }
                }.received,
            });
            errdefer self.peer.stop();
            self.credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
            try self.reactor.initForTesting(std.testing.allocator, std.testing.io, .{
                .endpoints = provider.builtInEndpoints(.{ .codex = self.peer.url(), .openai = null, .chatgpt = null }),
                .capacity = 1,
                .inactivity_seconds = 5,
                .scratch_path = root,
                .budget = budget,
                .credentials = &self.credentials,
            });
        }

        fn deinit(self: *@This()) void {
            self.reactor.deinit();
            self.credentials.deinit();
            self.peer.stop();
        }

        fn pump(self: *@This()) !void {
            try self.reactor.client.drive(&self.reactor);
            try self.peer.pump();
            try self.reactor.client.drive(&self.reactor);
        }

        fn positiveControl(self: *@This(), tmp: *std.testing.TmpDir) !void {
            const expected = self.requests + 1;
            const file = try tmp.dir.createFile(std.testing.io, "count-control", .{ .read = true });
            var file_owned = true;
            defer if (file_owned) file.close(std.testing.io);
            try tmp.dir.deleteFile(std.testing.io, "count-control");
            try file.writeStreamingAll(std.testing.io, "{}");
            try file.sync(std.testing.io);
            const budget = self.reactor.budget;
            try std.testing.expect(budget.allocate(2));
            var request = provider.PreparedRequest{
                .file = file,
                .length = 2,
                .charged = 2,
                .structured_output = false,
                .provider = provider_route.nameOf(.codex),
                .codec = .@"openai-responses/1",
                .headers = .{ .count = 0 },
            };
            file_owned = false;
            var request_owned = true;
            defer if (request_owned) request.deinit(std.testing.io, budget);
            var transfer: provider.Transfer = undefined;
            var retained: ?named_scratch.Owner = null;
            try transfer.start(&self.reactor, &request, .{
                .session = "abcdef".*,
                .turn_id = 1,
                .operation_id = 9999,
                .attempt_ordinal = @intCast(expected),
            }, .{}, &retained);
            request_owned = false;
            defer transfer.deinit();
            self.reactor.launch(&transfer);
            try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(5)), .{
                .counter = self,
                .expected = expected,
            }, struct {
                fn completed(context: anytype) !bool {
                    try context.counter.pump();
                    return context.counter.requests >= context.expected and context.counter.reactor.finishedCount() != 0;
                }
            }.completed);
            try std.testing.expectEqual(expected, self.requests);
            try std.testing.expectEqual(expected, self.peer.streams.items.len);
            try std.testing.expectEqualStrings("{}", self.peer.streams.items[expected - 1].body.items);
            try std.testing.expect(retained == null);
        }
    };
    const Case = enum { codec_declined, ordered_limit, damaged, damaged_content, replaced, unreadable };
    for (std.enums.values(Case)) |case| {
        const ordered_limit = case == .ordered_limit;
        const damaged = case == .damaged or case == .damaged_content or case == .replaced;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var database_buffer: [platform.max_database_path_bytes]u8 = undefined;
        const database = try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite3", .{root});
        var storage: store_module.Store = undefined;
        try store_module.opening.open(&storage, std.testing.io, database, root);
        defer storage.close() catch unreachable;
        var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
        var directory = try std.Io.Dir.cwd().openDir(std.testing.io, ".", .{});
        defer directory.close(std.testing.io);
        const workspace = workspace_buffer[0..try directory.realPath(std.testing.io, &workspace_buffer)];
        var command: wire_request.ConfigureCommand = .{};
        try command.key.set("encode-failure-config");
        command.configuration.workspace.state = .value;
        try command.configuration.workspace.value.set(workspace);
        command.configuration.provider.state = .value;
        try command.configuration.provider.value.set("codex");
        command.configuration.model.state = .value;
        try command.configuration.model.value.set("model-a");
        command.configuration.tools = try .of(&.{ "bash", "web_search" });
        command.configuration.permission_mode.state = .value;
        try command.configuration.permission_mode.value.set("bypass");
        command.configuration.compaction_trigger.state = .value;
        try command.configuration.compaction_trigger.value.set("115200");
        command.configuration.reasoning_effort.state = .explicit_null;
        const configured = try storage.configure(&command, .{});
        try std.testing.expect(configured == .accepted);
        const file = try tmp.dir.createFile(std.testing.io, "encode-failure-message", .{ .read = true });
        try file.writeStreamingAll(std.testing.io, "hello");
        try file.sync(std.testing.io);
        var message: wire_request.MessageCommand = .{};
        try message.key.set("encode-failure-key");
        message.session = configured.accepted.session;
        message.text = .{
            .state = .value,
            .file = file,
            .length = 5,
            .digest = protocol.contentDigest("hello"),
        };
        defer message.removeTemporaryContent(std.testing.io) catch unreachable;
        if (ordered_limit) {
            const Capture = @import("InputCapture.zig");
            const image = @embedFile("testing/fixtures/input-baseline.jpg");
            for ([_]usize{ 1500, 1 }, 0..) |image_count, ordinal| {
                const files = files: {
                    const spool = try tmp.dir.createFile(std.testing.io, "limit-spool", .{ .read = true });
                    errdefer spool.close(std.testing.io);
                    try tmp.dir.deleteFile(std.testing.io, "limit-spool");
                    const index = try tmp.dir.createFile(std.testing.io, "limit-index", .{ .read = true });
                    errdefer index.close(std.testing.io);
                    try tmp.dir.deleteFile(std.testing.io, "limit-index");
                    break :files .{ .spool = spool, .index = index };
                };
                var capture_used: std.atomic.Value(u64) = .init(0);
                var capture: Capture = undefined;
                capture.init(std.testing.io, files.spool, files.index, .{ .used = &capture_used, .limit = 2 * 1024 * 1024 });
                defer capture.close();
                for (0..image_count) |_| {
                    try capture.begin(.{ .image = .{ .assertion = .jpeg } }, image.len);
                    var allowance: usize = image.len;
                    try std.testing.expectEqual(image.len, try capture.append(image, &allowance, false));
                    try capture.end();
                }
                const loan = try capture.seal();
                var ordered_message: wire_request.MessageCommand = .{};
                try ordered_message.key.set(if (ordinal == 0) "encode-failure-key" else "encode-failure-over-limit");
                ordered_message.session = configured.accepted.session;
                try std.testing.expect((try storage.submitMessageParts(&ordered_message, loan, null, .{})) == .accepted);
                capture.close();
                try std.testing.expectEqual(@as(u64, 0), capture_used.load(.acquire));
            }
        } else try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}) == .accepted);
        var admitted = (try storage.admitNextModelAttempt(.{})).?;
        if (case == .damaged) try store_module.testing.exec(
            &storage,
            "UPDATE content SET private=1 WHERE content_id=(SELECT instructions_content_id FROM session_revision WHERE session_ref=?1)",
            .{configured.accepted.session.slice()},
        );
        if (case == .damaged_content) {
            try store_module.testing.exec(
                &storage,
                "UPDATE content SET private=0 WHERE content_id IN (SELECT content_id FROM conversation_entry WHERE session_ref=?1)",
                .{configured.accepted.session.slice()},
            );
            try store_module.testing.zeroContent(&storage, "SELECT content_id FROM conversation_entry");
        }
        if (case == .replaced) try store_module.testing.exec(
            &storage,
            "UPDATE model_call SET attempt_ordinal=2 WHERE session_ref=?1",
            .{configured.accepted.session.slice()},
        );
        if (case == .unreadable) try store_module.testing.failReadsOf(&storage, "conversation_entry");

        var paths: platform.Paths = .{};
        try paths.scratch.set(root);
        var lease = platform.StoreLease{
            .io = std.testing.io,
            .paths = paths,
            .store_dir = undefined,
            .lock_file = undefined,
        };
        var records: [1]execution.CustodyRecord = @splat(.{});
        var served: providers.Providers = .{};
        var host = Fixture{
            .io = std.testing.io,
            .allocator = std.testing.allocator,
            .lease = &lease,
            .store = &storage,
            .providers = &served,
        };
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, &lease);
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
        run.scratch_budget = .{ .used = &host.scratch_used, .limit = if (ordered_limit) 2 * 1024 * 1024 else 1024 * 1024 };
        var counted: CountedEndpoint = undefined;
        if (ordered_limit) {
            try counted.init(root, run.scratch_budget.?);
            served.table.set(provider_route.nameOf(.codex), .{ .formats = .testingResponses(counted.peer.url()), .credential = .none }) catch unreachable;
        }
        defer if (ordered_limit) counted.deinit();
        if (ordered_limit) {
            try counted.positiveControl(&tmp);
            try std.testing.expectEqual(@as(usize, 1), counted.requests);
            try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
        }
        const token = execution_state.custody.reserve().?;
        const binding = try execution_state.custody.attach(token, &admitted.permit);
        var slots_entries: [1]Slots.Entry = undefined;
        run.slots.table = Slots.testSlots(&slots_entries, &.{.{ .model_preparing = .{ .token = token, .binding = binding } }});
        var preparation: model_adapter.Preparation = undefined;
        var retained: ?named_scratch.Owner = null;
        preparation.page.open(binding);
        try preparation.init(
            std.testing.io,
            root,
            .{ .used = &host.scratch_used, .limit = if (ordered_limit) 2 * 1024 * 1024 else 1024 * 1024 },
            protocol.servedBuiltIns(.endpoint),
            null,
            if (case == .codec_declined) .{ .codec_declines = .request_end } else .{},
            &retained,
        );
        defer if (preparation.state.active) preparation.cancel();
        var listings: listing_slot.ListingArray(ListingWork) = .initFill(.{ .fetch = undefined, .credential = null, .response = null });
        defer if (run.slots.at(0).* == .provider) {
            run.slots.at(0).provider.transfer.deinit();
            run.release(run.slots.at(0));
        };
        var advances: usize = 0;
        var scratch_written = false;
        while (run.slots.at(0).* != .free) : (advances += 1) {
            try std.testing.expect(advances < if (ordered_limit) @as(usize, 65536) else 4096);
            try std.testing.expect(advanceOfflineModelPreparation(&run, if (ordered_limit) &counted.reactor else null, 0, &preparation, .{ .fixed = &preparation.request }, &listings, 64, 4));
            scratch_written = scratch_written or host.scratch_used.load(.acquire) != 0;
        }
        if (!damaged and case != .unreadable) try std.testing.expect(advances > 1 and scratch_written);
        try std.testing.expect(retained == null);
        try std.testing.expect(!preparation.state.active and !preparation.page.active);
        try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
        if (case == .unreadable) {
            try std.testing.expect(storage.isFenced() and !host.lifecycle.launchAllowed());
            continue;
        }
        try std.testing.expect(!storage.isFenced() and host.lifecycle.launchAllowed());
        if (case == .damaged_content or case == .replaced) {
            try std.testing.expectEqual(@as(u64, 1), if (case == .replaced) try store_module.testing.queryU64(
                &storage,
                "SELECT count(*) FROM model_call WHERE session_ref=?1 AND resolution_code IS NULL AND attempt_ordinal=2 AND last_failure_code IS NULL",
                .{configured.accepted.session.slice()},
            ) else try store_module.testing.queryU64(
                &storage,
                "SELECT count(*) FROM model_call WHERE session_ref=?1 AND resolution_code='session_damaged' AND retry_due_at_ms IS NULL",
                .{configured.accepted.session.slice()},
            ));
            var retried: [1]store_module.AttemptAdmission = undefined;
            try std.testing.expectEqual(0, try storage.admitRetries(store_module.ActiveOperationFilter.empty(), .{}, null, &retried));
            const healthy = try store_module.testing.configureTestSession(&storage, "healthy-config");
            try store_module.testingSubmitMessage(&storage, &tmp, "healthy-message", "healthy-key", healthy.slice(), "world");
            var next = (try storage.admitNextModelAttempt(.{})).?;
            const other = try next.permit.consume();
            try std.testing.expectEqualStrings(healthy.slice(), &other.session);
            try storage.settleModelAttemptFailure(other, .{ .uncorrelated = "provider_codec_failed" }, .ordinary, .{});
            try std.testing.expect(!storage.isFenced() and host.lifecycle.launchAllowed());
            if (case == .replaced) try std.testing.expectEqual(2, try store_module.testing.queryU64(&storage, "SELECT attempt_ordinal FROM model_call WHERE session_ref=?1", .{configured.accepted.session.slice()}));
            continue;
        }
        var page: @import("activity_facts.zig").Page = undefined;
        try storage.activityPage(&.{ .session = configured.accepted.session, .kinds = .initOne(.turn_ended) }, &page);
        const expected_offer: ?u64 = if (ordered_limit) null else binding.turn_id;
        try std.testing.expectEqual(expected_offer, page.work.work.actions.retry_offer);
        var observed: store_module.Observed = undefined;
        if (ordered_limit) {
            try counted.pump();
            try std.testing.expectEqual(@as(usize, 1), counted.requests);
            try counted.positiveControl(&tmp);
            try std.testing.expectEqual(@as(usize, 2), counted.requests);
            try std.testing.expectEqual(@as(usize, 2), counted.peer.streams.items.len);
            try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
            try storage.observeCommand("encode-failure-key", null, &observed);
            try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(
                &storage,
                "SELECT count(*) FROM model_call WHERE operation_id=?1 AND session_ref=?2 AND attempt_ordinal=?3 AND turn_id=?4 AND resolution_code=?5 AND resolved_at IS NOT NULL AND retry_due_at_ms IS NULL AND attempt_at IS NULL AND request_id IS NULL",
                .{ binding.operation_id, configured.accepted.session.slice(), binding.attempt_ordinal, binding.turn_id, "local_ordered_input_limit" },
            ));
            try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
            try std.testing.expect(!storage.isFenced());
            continue;
        }
        try storage.observeCommand("encode-failure-key", null, &observed);
        const failed = observed.full.observation.kind.message.?.queue.?.state.failed;
        try std.testing.expectEqualStrings(if (damaged) "session_damaged" else "provider_codec_failed", failed.code.slice());
        try std.testing.expectEqual(binding.attempt_ordinal, failed.binding.attempt_ordinal);
    }
}

test "Host fences dispose a sealed request before native transfer construction" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]server_host.Phase{ .fenced, .stopping }) |phase| {
        var records: [1]execution.CustodyRecord = @splat(.{});
        var host = Fixture{
            .io = std.testing.io,
            .allocator = std.testing.allocator,
            .lease = undefined,
            .store = undefined,
        };
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, undefined);
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
        const token = execution_state.custody.reserve().?;
        var permit = store_module.DispatchPermit{ .binding = .{
            .session = "abcdef".*,
            .turn_id = 1,
            .operation_id = 1,
            .attempt_ordinal = 1,
        } };
        const binding = try execution_state.custody.attach(token, &permit);
        const writer = try tmp.dir.createFile(std.testing.io, "sealed", .{});
        try writer.writeStreamingAll(std.testing.io, "{}");
        writer.close(std.testing.io);
        const reader = try tmp.dir.openFile(std.testing.io, "sealed", .{});
        try tmp.dir.deleteFile(std.testing.io, "sealed");
        host.scratch_used.store(2, .release);
        run.scratch_budget = .{ .used = &host.scratch_used, .limit = 2 };
        var request = provider.PreparedRequest{
            .file = reader,
            .length = 2,
            .charged = 2,
            .structured_output = false,
            .provider = provider_route.nameOf(.codex),
            .codec = .@"openai-responses/1",
            .headers = .{ .count = 0 },
        };
        const owner = ModelPreparingSlot{ .token = token, .binding = binding };
        var slot_entries: [1]Slots.Entry = undefined;
        run.slots.table = Slots.testSlots(&slot_entries, &.{.{ .model_preparing = owner }});
        const slot = run.slots.at(0);
        var reactor: provider.Reactor = undefined;
        _ = host.lifecycle.advance(phase);
        launchPreparedRequest(&run, &reactor, slot, owner, &request, null);
        try std.testing.expect(slot.* == .free);
        try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
    }
}

test "Host fences discard prepared Bash without settling and retain failed cleanup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [platform.max_scratch_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var paths: platform.Paths = .{};
    try paths.scratch.set(root);
    var lease = platform.StoreLease{
        .io = std.testing.io,
        .paths = paths,
        .store_dir = undefined,
        .lock_file = undefined,
    };
    for ([_]server_host.Phase{ .fenced, .stopping }) |phase| {
        for ([_]bool{ false, true }) |fail_cleanup| {
            var records: [1]execution.CustodyRecord = @splat(.{});
            var host = Fixture{
                .io = std.testing.io,
                .allocator = std.testing.allocator,
                .lease = &lease,
                .store = undefined,
            };
            var host_parts: TestParts = undefined;
            host_parts.attach(&host, &lease);
            var execution_state: execution_owner.Execution = undefined;
            execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
            var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
            const token = execution_state.custody.reserve().?;
            var permit = store_module.ActionDispatchPermit{ .binding = .{
                .session = "abcdef".*,
                .turn_id = 1,
                .parent_operation_id = 1,
                .action_id = 1,
            } };
            const binding = try execution_state.custody.attach(token, &permit);
            const file = try tmp.dir.createFile(std.testing.io, "suppressed-bash", .{});
            try file.writeStreamingAll(std.testing.io, "output\n");
            var name: protocol.Bounded(96) = .{};
            try name.set("suppressed-bash");
            host.scratch_used.store(7, .release);
            var retention = output_retention.Queue.initialize(std.testing.io, root, .{ .used = &host.scratch_used, .limit = 7 }, &.{});
            run.shared.retention = &retention;
            if (fail_cleanup) {
                const gate = try tmp.dir.createFile(std.testing.io, bash.fault_gate_name, .{});
                gate.close(std.testing.io);
            }
            var prepared = bash.Prepared{
                .scratch = bashScratch(&run),
                .allocator = std.testing.allocator,
                .session = .{},
                .store_selector = "",
                .workspace = .{},
                .bash_path = undefined,
                .timeout_ms = 1,
                .faults = .{},
                .command = try std.testing.allocator.dupeSentinel(u8, "exit 0", 0),
                .stdout_capture = .{
                    .file = file,
                    .name = name,
                    .charged = 7,
                    .cleanup_fault = if (fail_cleanup) .gated else .none,
                },
                .stderr_capture = null,
            };
            var slots_entries: [1]Slots.Entry = undefined;
            run.slots.table = Slots.testSlots(&slots_entries, &.{.{ .bash_preparing = .{
                .attempt = testAttempt(testing_parts.sharedOf(&host), &execution_state.custody, token, binding),
            } }});
            run.bash_scan = .fixed((&test_places)[0..1]);
            var memo_entries: [1]model_adapter.HistoryMemos.Entry = undefined;
            run.history_memos = .of(&memo_entries, "");
            defer run.history_memos.deinit(std.testing.io);
            _ = host.lifecycle.advance(phase);
            launchPreparedBash(&run, run.slots.at(0), &prepared);
            try std.testing.expect(prepared.stdout_capture == null);
            try std.testing.expect(prepared.command == null);
            try std.testing.expectEqual(phase, host.lifecycle.phase.load(.acquire));
            if (fail_cleanup) {
                try std.testing.expect(run.slots.at(0).* == .bash_prepared_cleanup);
                try std.testing.expect(run.slots.at(0).bash_prepared_cleanup.cleanup.stdout_capture.?.file == null);
                try std.testing.expectEqual(@as(usize, 1), execution_state.custody.occupied());
                try std.testing.expectEqual(@as(u64, 7), host.scratch_used.load(.acquire));
                try tmp.dir.deleteFile(std.testing.io, bash.fault_gate_name);
                const now = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
                var retry_at = now;
                try std.testing.expect(advanceRetainedCleanup(&run, now, &retry_at));
            }
            try std.testing.expect(run.slots.at(0).* == .free);
            try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
            try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "suppressed-bash", .{}));
        }
    }
}

fn mappedResponse(bytes: []const u8) ![]u8 {
    const response = try pages.mapZeroed(u8, bytes.len);
    @memcpy(response, bytes);
    return response;
}

test "catalog answer slims saves and a 304 keeps its generation and facts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var path_buffer: [platform.max_database_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/catalog.sqlite3", .{root});
    var storage: store_module.Store = undefined;
    try store_module.opening.open(&storage, std.testing.io, path, root);
    defer storage.close() catch unreachable;
    const fixture = "{\"openai\":{\"models\":{\"catalog-test\":{\"limit\":{\"context\":123}}}}}";
    var work: ListingWork = .{ .url = "https://catalog.example/first", .fetch = .{ .stream = .idle, .finished = true }, .credential = null, .response = try mappedResponse(fixture) };
    defer if (work.response) |bytes| pages.unmapZeroed(bytes);
    work.fetch.etag = .{};
    try work.fetch.etag.?.set("\"saved\"");
    try saveCatalogAnswer(&storage, &work, 200, work.response.?);
    try std.testing.expect(work.response == null);
    try std.testing.expectEqual(@as(?u32, 123), (try storage.modelFact(.{ .provider = "openai", .id = "catalog-test" })).?.context_window);
    const first = (try storage.readModelCatalogSource()).?;
    try std.testing.expectEqualStrings("\"saved\"", catalogValidator(work.url.?, &first).?);
    try std.testing.expect(catalogValidator("https://catalog.example/another", &first) == null);
    var missing = first;
    missing.etag = .{};
    try std.testing.expect(catalogValidator(work.url.?, &missing) == null);
    missing.etag = null;
    try std.testing.expect(catalogValidator(work.url.?, &missing) == null);
    try std.testing.expectError(error.UnexpectedNotModified, saveCatalogAnswer(&storage, &work, 304, ""));
    work.generation = first.generation + 1;
    try std.testing.expectError(error.UnexpectedNotModified, saveCatalogAnswer(&storage, &work, 304, ""));
    work.generation = first.generation;
    try saveCatalogAnswer(&storage, &work, 304, "not JSON, deliberately unread");
    const unchanged = (try storage.readModelCatalogSource()).?;
    try std.testing.expectEqual(first.generation, unchanged.generation);
    try std.testing.expectEqual(first.fetched_at, unchanged.fetched_at);
    try std.testing.expectEqualStrings("\"saved\"", unchanged.etag.?.slice());
    try std.testing.expectEqual(@as(?u32, 123), (try storage.modelFact(.{ .provider = "openai", .id = "catalog-test" })).?.context_window);
    work.response = try mappedResponse("not JSON");
    try std.testing.expectError(error.InvalidCatalog, saveCatalogAnswer(&storage, &work, 200, work.response.?));
    try std.testing.expectEqual(first.generation, (try storage.readModelCatalogSource()).?.generation);
}

test "Host resolves MCP calls without Bash admission and continues the Turn" {
    const records = comptime blk: {
        var out = tools.built_in_tool_set.records[0..tools.built_in_tool_set.records.len].* ++ [_]tools.Record{.{
            .name = "fetch_page",
            .owner = .mcp,
            .server = "docs",
            .description = "Fetch a page.",
            .input_schema = "{\"type\":\"object\"}",
        }};
        std.sort.heap(tools.Record, &out, {}, struct {
            fn lessThan(_: void, a: tools.Record, b: tools.Record) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lessThan);
        break :blk out;
    };
    const digests = comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var out: [records.len][32]u8 = undefined;
        for (&records, &out) |*record, *digest| digest.* = tools.recordDigest(record);
        break :blk out;
    };
    const host_tool_set: tools.HostToolSet = .{ .records = &records, .digests = &digests };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module.testingStoreWith(&.{ .engine = .sqlite }, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set });
    defer storage.close() catch unreachable;
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try store_module.testingCanonicalCwd(std.testing.io, &workspace_buffer);
    var command = try store_module.testingCompleteConfiguration("host-mcp-config", "", workspace, "model-a");
    command.configuration.tools = try .of(&.{ "bash", "fetch_page" });
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set("bypass");
    const configured = try storage.configure(&command, .{});
    try std.testing.expect(configured == .accepted);
    const session = configured.accepted.session;
    try store_module.testingSubmitMessage(&storage, &tmp, "host-mcp-message", "host-mcp-message", session.slice(), "fetch");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store_module.settleCallsForTesting(&storage, &tmp, binding, "host-mcp-calls", &.{.{
        .item_id = "item-1",
        .name = "fetch_page",
        .encoded_call_id = "call-1",
        .decoded_call_id = "call-1",
        .encoded_arguments = "{}",
        .decoded_arguments = "{}",
    }});
    try std.testing.expect((try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})) == null);
    {
        const pending = try store_module.testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .current);
        defer std.testing.allocator.free(pending);
        try std.testing.expect(std.mem.indexOf(u8, pending, "\"tool\":\"fetch_page\"") != null);
    }
    var custody: [1]execution.CustodyRecord = @splat(.{});
    var host = Fixture{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .lease = undefined,
        .store = &storage,
    };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&custody, null, &host_parts.lifecycle, &host.scratch_used, null);
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
    var slot_entries: [custody.len]Slots.Entry = undefined;
    run.slots.table = Slots.testSlots(&slot_entries, &.{});
    run.bash_scan = .fixed((&test_places)[0..1]);
    var memo_entries: [custody.len]model_adapter.HistoryMemos.Entry = undefined;
    run.history_memos = .of(&memo_entries, "");
    defer run.history_memos.deinit(std.testing.io);
    var hosted: HostedActions = .{};
    defer hosted.mcp.shutdown(.{ .allocator = host.allocator, .io = host.io, .retention = host.retention });
    const attempts: action_attempt.Parts = .{ .store = &storage, .lifecycle = host.lifecycle, .probes = host.probes, .custody = &execution_state.custody, .background_after_ms = 30_000 };
    try std.testing.expect(offlineCoreAdmission(&run, run.dispatchCapacity(), attempts, &hosted) == .admitted);
    try std.testing.expect(offlineCoreAdmission(&run, run.dispatchCapacity(), attempts, &hosted) == .no_work);
    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
    const report = try store_module.testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
    defer std.testing.allocator.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, "mcp_server_unavailable") != null);
    const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try std.testing.expectEqual(binding.turn_id, continuation.turn_id);
}

test "a skill tool reload under heap exhaustion runs again later without fencing" {
    const skills = @import("skills.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module.testingStoreWith(&.{ .engine = .sqlite }, &storage, &tmp, std.testing.io, .{});
    defer storage.close() catch unreachable;
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = workspace_buffer[0..try tmp.dir.realPath(std.testing.io, &workspace_buffer)];
    var entries: [65]skills.Entry = undefined;
    var names: [65][6]u8 = undefined;
    for (&entries, &names, 0..) |*entry, *name, index| {
        _ = try std.fmt.bufPrint(name, "pad-{d:0>2}", .{index});
        entry.* = .{ .name = name, .description = "Metadata", .path = "/never-read" };
    }
    const initial = try skills.initialCatalog(memory.allocator(), .{ .entries = &entries });
    var command = try store_module.testingCompleteConfiguration("skill-reload-config", "", workspace, "model-a");
    command.configuration.tools = try .of(&.{"skill"});
    const configured = try storage.configureWithInitialSkills(&command, null, &.{ .ready = .{ .encoded = initial.encoded, .instruction = initial.instruction } }, .{});
    const session = configured.accepted.session;
    try store_module.testingSubmitMessage(&storage, &tmp, "skill-reload-message", "skill-reload-message", session.slice(), "reload");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store_module.settleCallsForTesting(&storage, &tmp, binding, "skill-reload-calls", &.{.{
        .item_id = "item-1",
        .name = "skill",
        .encoded_call_id = "call-1",
        .decoded_call_id = "call-1",
        .encoded_arguments = "{\\\"operation\\\":\\\"reload\\\"}",
        .decoded_arguments = "{\"operation\":\"reload\"}",
    }});
    const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = fail_index });
        run.shared.allocator = failing.allocator();
        const admission = runSkill(&run, &input);
        run.shared.allocator = std.testing.allocator;
        try std.testing.expect(!storage.isFenced() and host.lifecycle.launchAllowed());
        if (!failing.has_induced_failure) {
            try std.testing.expectEqual(execution_turn.Admission.admitted, admission);
            break;
        }
        try std.testing.expectEqual(execution_turn.Admission.retry_later, admission);
        try std.testing.expectEqual(entries.len, (try storage.readSkills(memory.allocator(), session.slice())).catalog.entries.len);
    }
    try std.testing.expect(fail_index > 2);
    try std.testing.expect((try storage.readSkills(memory.allocator(), session.slice())).catalog.entries.len != entries.len);
}

const ReloadScript = struct {
    const Script = @import("mcp/test_server.zig");
    script: Script,
    servers: [1]server_mcp_settings.Server,
    fn start(self: *ReloadScript, mcp_client: *@import("mcp/Transport.zig"), startup: []const u8, later: []const []const u8) !void {
        self.script = .{ .reply = startup, .more = later };
        try self.script.start();
        errdefer self.script.stop();
        var url: [128]u8 = undefined;
        const endpoint = try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/mcp", .{self.script.port});
        self.servers[0] = try .testingHttp(mcp_client, "docs", endpoint, "secret", server_mcp_settings.default_timeout_ms);
    }
};

const listOf = @import("mcp/test_server.zig").listReply;

const reload_asked_one = "Asked 1 MCP server to list its tools again: docs. New tools can be searched for with find_tools after a server answers.";

fn reloadText(storage: *store_module.Store, session: @FieldType(@import("action_read.zig").Request, "session"), action_id: u64, out: []u8) ![]const u8 {
    var read: @import("action_read.zig").Read = undefined;
    try storage.readAction(&.{ .session = session, .action_id = action_id }, &read);
    const text = read.status.resolved.window.text.slice();
    @memcpy(out[0..text.len], text);
    return out[0..text.len];
}

fn reloadSession(storage: *store_module.Store, tmp: *std.testing.TmpDir, io: std.Io, comptime name: []const u8) !@FieldType(@import("action_read.zig").Request, "session") {
    const testing = store_module.testing;
    var cwd: [protocol.max_workspace_bytes]u8 = undefined;
    var configure = try testing.completeConfiguration(name, "", try testing.canonicalCwd(io, &cwd), "model-a");
    configure.configuration.tools = try .of(&.{"find_tools"});
    const session = (try storage.configure(&configure, .{})).accepted.session;
    try testing.submitTestMessage(storage, tmp, name ++ "-message", name ++ "-message", session.slice(), "reload");
    return session;
}

test "MCP list freshness follows new turns on every lane and fences only on Store failure" {
    const Dispatch = struct {
        var ms: u64 = undefined;

        fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            return .fromNanoseconds(ms * std.time.ns_per_ms);
        }

        fn finished(run: *Run) bool {
            _ = serviceRelist(run);
            return !run.execution.relist.?.listing();
        }

        fn admit(host: *PendingOverflowFixture, kind: store_module.ModelAdmissionKind) !store_module.AttemptBinding {
            const run = &host.run;
            const workspace = host.work.value;
            const preparation = &workspace.lane0.model_preparation;
            var pending: store_module.ModelAdmissionPreparation = undefined;
            pending.init();
            defer pending.deinit();
            try std.testing.expectEqual(execution_turn.Admission.admitted, offlineModelAdmission(run, kind, preparation, &pending));
            const slot = oldestLaneModel(run, lane_zero) orelse return error.ExpectedModel;
            const binding = slot.model_preparing.binding;
            if (!slot.model_preparing.queued) preparation.cancel();
            run.release(slot);
            return binding;
        }
    };
    const io = std.testing.io;
    const testing = store_module.testing;
    var client: @import("mcp/Transport.zig") = undefined;
    try client.init(std.testing.allocator, io, .{});
    defer client.deinit();
    var server: ReloadScript = undefined;
    const first = ReloadScript.Script.jsonReply(
        \\{"jsonrpc":"2.0","id":1,"result":{"ttlMs":0,"tools":[{"name":"alpha","inputSchema":{"type":"object"}}]}}
    );
    const next = listOf(&.{"beta"});
    const replacement = listOf(&.{"gamma"});
    try server.start(&client, first, &.{ next, replacement, replacement, listOf(&.{"delta"}) });
    defer server.script.stop();
    var owner = try server_mcp_relist.Relist.init(std.testing.allocator, &server.servers, 1);
    defer owner.deinit();
    var used: std.atomic.Value(u64) = .init(0);
    owner.catalog_storage.budget.used = &used;
    const mapped = try pages.Mapped(PendingOverflowFixture).map();
    defer mapped.unmap();
    const host = mapped.value;
    try host.init();
    defer host.deinit();
    const run = &host.run;
    const storage = &host.storage;
    var vtable = io.vtable.*;
    vtable.now = Dispatch.now;
    run.shared.io.vtable = &vtable;
    host.execution.relist = &owner;
    run.scratch_budget = host.budget();
    run.history_memos = try .reserve(run.slots.capacity(), host.path());
    defer run.history_memos.deinit(io);
    try owner.startup(io, storage, null, null);
    Dispatch.ms = server_mcp_settings.nowMs(io);
    try std.testing.expectEqual(null, try owner.settleForTesting(io, storage, Dispatch.ms));
    try std.testing.expectEqual(@as(usize, 1), server.script.requests.load(.acquire));
    var cwd: [protocol.max_workspace_bytes]u8 = undefined;
    var configure = try testing.completeConfiguration("ttl-config", "", try testing.canonicalCwd(io, &cwd), "model-a");
    configure.configuration.tools = .{};
    const session = (try storage.configure(&configure, .{})).accepted.session;
    for ([_][]const u8{ "ttl-first", "ttl-second" }, 0..) |key, turn| {
        try testing.submitTestMessage(storage, &host.tmp, "ttl-input", key, session.slice(), "find beta");
        const binding = try Dispatch.admit(host, .message);
        try store_module.settleCallsForTesting(storage, &host.tmp, binding, key, &.{.{
            .item_id = "find",
            .name = "find_tools",
            .encoded_call_id = key,
            .decoded_call_id = key,
            .encoded_arguments = "{\\\"words\\\":\\\"beta\\\"}",
            .decoded_arguments = "{\"words\":\"beta\"}",
        }});
        const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
        try std.testing.expectEqual(execution_turn.Admission.admitted, runFindTools(run, &input));
        var text: [512]u8 = undefined;
        const found = try reloadText(storage, session, input.binding.action_id, &text);
        try std.testing.expectEqual(turn == 1, std.mem.indexOf(u8, found, "- beta: ") != null);

        try std.testing.expect(serviceRelist(run));
        try std.testing.expect(owner.listing());
        const held = used.load(.acquire);
        const limit = owner.catalog_storage.budget.limit;
        if (turn == 1) owner.catalog_storage.budget.limit = 0;
        try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(30)), run, Dispatch.finished);
        owner.catalog_storage.budget.limit = limit;
        if (turn == 1) {
            try std.testing.expect(run.shared.lifecycle.launchAllowed());
            try std.testing.expectEqual(.failed, owner.status(0).last);
            try std.testing.expectEqual(held, used.load(.acquire));
            try std.testing.expect(try testing.hasHostTool(storage, "beta"));
            try std.testing.expect(!try testing.hasHostTool(storage, "gamma"));
        }
        try std.testing.expectEqual(turn + 2, server.script.requests.load(.acquire));
        Dispatch.ms += std.time.ms_per_min;
        const continuation = try Dispatch.admit(host, .tool_continuation);
        try std.testing.expectEqual(binding.turn_id, continuation.turn_id);
        try std.testing.expectEqual(null, owner.wakeAt());
        try testing.submitTestMessage(storage, &host.tmp, "join", if (turn == 0) "join-alone" else "join-beside-new-turn", session.slice(), "continue");
        const done = "{\"type\":\"message\",\"id\":\"done\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}";
        try testing.settleItemsForTesting(storage, &host.tmp, continuation, &.{done}, "done");
        if (turn == 0) {
            const joined = try Dispatch.admit(host, .message);
            try std.testing.expectEqual(binding.turn_id, joined.turn_id);
            try std.testing.expectEqual(null, owner.wakeAt());
            try testing.settleItemsForTesting(storage, &host.tmp, joined, &.{done}, "done");
        } else {
            _ = try reloadSession(storage, &host.tmp, io, "new-turn");
            _ = try storage.dispatchWork(false, run.dispatchCapacity());
            const joined = try Dispatch.admit(host, .message);
            try std.testing.expectEqual(binding.turn_id, joined.turn_id);
            try std.testing.expectEqual(1, run.slots.status().preparing);
            try std.testing.expectEqual(null, try owner.settleForTesting(io, storage, Dispatch.ms));
            try std.testing.expectEqual(4, server.script.requests.load(.acquire));
            try std.testing.expect(try testing.hasHostTool(storage, "gamma"));
        }
    }
    run.release(oldestLaneModel(run, lane_zero).?);
    Dispatch.ms += std.time.ms_per_min;
    run.lane_count = 2;
    const other = try testing.configureTestSessionHomedOn(storage, 1, run.lane_count, "ttl-lane");
    try testing.submitTestMessage(storage, &host.tmp, "lane", "lane", other.slice(), "open");
    var saved = [_]store_module.AttemptAdmission{(try storage.admitModelAttempt(.message, .{})).?};
    const scratch = laneScratch(host.work.value, 1, false).?;
    defer host.work.value.closeLanes(io);
    const lanes = AdmissionLanes.reserveWidth(run, saved.len);
    lanes.settle(run, &saved, &scratch.model_preparation, .prepare);
    testing.failCommits(storage, true);
    defer testing.failCommits(storage, false);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(30)), run, Dispatch.finished);
    try std.testing.expectEqual(5, server.script.requests.load(.acquire));
    try std.testing.expect(!run.shared.lifecycle.launchAllowed());
}

test "a model reload settles in the pass that asks, and a find_tools search finds the tool once its list lands" {
    const testing = store_module.testing;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: ReloadScript = undefined;
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    try fixture.start(&mcp_client, listOf(&.{ "alpha", "gamma" }), &.{listOf(&.{ "alpha", "beta.list" })});
    defer fixture.script.stop();
    var owner = try server_mcp_relist.Relist.init(std.testing.allocator, &fixture.servers, 1);
    defer owner.deinit();
    var storage: store_module.Store = undefined;
    try testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;
    _ = owner.ask(0);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));

    const session = try reloadSession(&storage, &tmp, io, "reload-config");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store_module.settleCallsForTesting(&storage, &tmp, model, "reload-calls", &.{.{
        .item_id = "item-1",
        .name = "find_tools",
        .encoded_call_id = "call-1",
        .decoded_call_id = "call-1",
        .encoded_arguments = "{\\\"reload\\\":true}",
        .decoded_arguments = "{\"reload\":true}",
    }});
    const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    try std.testing.expect(input.tool == .find_tools);
    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, &owner, &host_parts.lifecycle, &host.scratch_used, null);
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };

    try std.testing.expectEqual(@as(u64, 1), owner.rows[0].ask_generation.load(.acquire));
    try std.testing.expectEqual(execution_turn.Admission.admitted, runFindTools(&run, &input));
    try std.testing.expectEqual(@as(u64, 2), owner.rows[0].ask_generation.load(.acquire));
    var text: [256]u8 = undefined;
    try std.testing.expectEqualStrings(reload_asked_one, try reloadText(&storage, session, input.binding.action_id, &text));
    try std.testing.expect(!storage.isFenced());

    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    try std.testing.expect((try store_module.testing.hasHostTool(&storage, "beta_list_e0cfaa0e")));
    try std.testing.expect(!(try store_module.testing.hasHostTool(&storage, "gamma")));
    const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try testing.settleItemsForTesting(&storage, &tmp, continuation, &.{"{\"type\":\"message\",\"id\":\"done\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}"}, "done");
    var search_cwd: [protocol.max_workspace_bytes]u8 = undefined;
    var search_configure = try testing.completeConfiguration("reload-search-config", "", try testing.canonicalCwd(io, &search_cwd), "model-a");
    search_configure.configuration.tools = try .of(&.{ "beta_list_e0cfaa0e", "find_tools" });
    search_configure.configuration.loaded_tools = try .of(&.{"find_tools"});
    const search = (try storage.configure(&search_configure, .{})).accepted.session;
    try testing.submitTestMessage(&storage, &tmp, "reload-search-config-message", "reload-search-config-message", search.slice(), "search");
    const search_model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store_module.settleCallsForTesting(&storage, &tmp, search_model, "reload-search-calls", &.{.{
        .item_id = "item-1",
        .name = "find_tools",
        .encoded_call_id = "call-1",
        .decoded_call_id = "call-1",
        .encoded_arguments = "{\\\"words\\\":\\\"beta.list\\\"}",
        .decoded_arguments = "{\"words\":\"beta.list\"}",
    }});
    const search_input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    try std.testing.expectEqual(execution_turn.Admission.admitted, runFindTools(&run, &search_input));
    var found: [512]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, try reloadText(&storage, search, search_input.binding.action_id, &found), "- beta_list_e0cfaa0e: ") != null);
}

test "a reload while a list is in flight folds into the next list, one extra list and not two" {
    const testing = store_module.testing;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const same = listOf(&.{"alpha"});
    var fixture: ReloadScript = undefined;
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    try fixture.start(&mcp_client, same, &.{ same, same });
    defer fixture.script.stop();
    var owner = try server_mcp_relist.Relist.init(std.testing.allocator, &fixture.servers, 1);
    defer owner.deinit();
    var storage: store_module.Store = undefined;
    try testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;
    _ = owner.ask(0);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));

    const session = try reloadSession(&storage, &tmp, io, "fold-config");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store_module.settleCallsForTesting(&storage, &tmp, model, "fold-calls", &.{.{
        .item_id = "item-1",
        .name = "find_tools",
        .encoded_call_id = "call-1",
        .decoded_call_id = "call-1",
        .encoded_arguments = "{\\\"reload\\\":true}",
        .decoded_arguments = "{\"reload\":true}",
    }});
    const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, &owner, &host_parts.lifecycle, &host.scratch_used, null);
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };

    _ = owner.ask(0);
    var failure: ?anyerror = null;
    _ = owner.service(&storage, 0, &failure);
    try std.testing.expect(owner.listing());
    try std.testing.expectEqual(execution_turn.Admission.admitted, runFindTools(&run, &input));
    var text: [256]u8 = undefined;
    try std.testing.expectEqualStrings(reload_asked_one, try reloadText(&storage, session, input.binding.action_id, &text));

    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    try std.testing.expectEqual(@as(usize, 3), fixture.script.requests.load(.acquire));
    try std.testing.expectEqual(@as(?anyerror, null), failure);
}

test "a reload does not hold back a later core Action in another Session" {
    const testing = store_module.testing;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: ReloadScript = undefined;
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    try fixture.start(&mcp_client, listOf(&.{"alpha"}), &.{});
    defer fixture.script.stop();
    var owner = try server_mcp_relist.Relist.init(std.testing.allocator, &fixture.servers, 1);
    defer owner.deinit();
    var storage: store_module.Store = undefined;
    try testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;
    _ = owner.ask(0);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));

    _ = try reloadSession(&storage, &tmp, io, "hold-reload-config");
    const reload_model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store_module.settleCallsForTesting(&storage, &tmp, reload_model, "hold-reload-calls", &.{.{
        .item_id = "item-1",
        .name = "find_tools",
        .encoded_call_id = "call-1",
        .decoded_call_id = "call-1",
        .encoded_arguments = "{\\\"reload\\\":true}",
        .decoded_arguments = "{\"reload\":true}",
    }});
    _ = try reloadSession(&storage, &tmp, io, "hold-search-config");
    const search_model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store_module.settleCallsForTesting(&storage, &tmp, search_model, "hold-search-calls", &.{.{
        .item_id = "item-1",
        .name = "find_tools",
        .encoded_call_id = "call-1",
        .decoded_call_id = "call-1",
        .encoded_arguments = "{\\\"words\\\":\\\"alpha\\\"}",
        .decoded_arguments = "{\"words\":\"alpha\"}",
    }});
    const reload = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, &owner, &host_parts.lifecycle, &host.scratch_used, null);
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
    try std.testing.expectEqual(execution_turn.Admission.admitted, runFindTools(&run, &reload));

    const next = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    try std.testing.expect(next.binding.action_id != reload.binding.action_id);
    try std.testing.expect(next.tool == .find_tools);
    try std.testing.expectEqual(execution_turn.Admission.admitted, runFindTools(&run, &next));
}

test "a reload with no MCP server configured says so and asks nothing" {
    const testing = store_module.testing;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try store_module.testingStoreWith(&.{ .engine = .sqlite }, &storage, &tmp, io, .{});
    defer storage.close() catch unreachable;
    var cwd: [protocol.max_workspace_bytes]u8 = undefined;
    var configure = try testing.completeConfiguration("no-mcp-reload-config", "", try testing.canonicalCwd(io, &cwd), "model-a");
    configure.configuration.tools = try .of(&.{"find_tools"});
    const session = (try storage.configure(&configure, .{})).accepted.session;
    try testing.submitTestMessage(&storage, &tmp, "no-mcp-reload-message", "no-mcp-reload-message", session.slice(), "reload");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store_module.settleCallsForTesting(&storage, &tmp, model, "no-mcp-reload-calls", &.{.{
        .item_id = "item-1",
        .name = "find_tools",
        .encoded_call_id = "call-1",
        .decoded_call_id = "call-1",
        .encoded_arguments = "{\\\"reload\\\":true,\\\"words\\\":\\\"alpha\\\"}",
        .decoded_arguments = "{\"reload\":true,\"words\":\"alpha\"}",
    }});
    const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, null, &host_parts.lifecycle, &host.scratch_used, null);
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
    try std.testing.expectEqual(execution_turn.Admission.admitted, runFindTools(&run, &input));
    var text: [256]u8 = undefined;
    try std.testing.expectEqualStrings("No MCP servers are configured, so nothing was reloaded.\nNo tools matched. 0 tools are still not loaded.", try reloadText(&storage, session, input.binding.action_id, &text));
}

test "a find_tools reload with words reports the asks, then the loaded tools, and writes one revision" {
    const testing = store_module.testing;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: ReloadScript = undefined;
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    try fixture.start(&mcp_client, listOf(&.{"alpha"}), &.{});
    defer fixture.script.stop();
    var owner = try server_mcp_relist.Relist.init(std.testing.allocator, &fixture.servers, 1);
    defer owner.deinit();
    var storage: store_module.Store = undefined;
    try testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;
    _ = owner.ask(0);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));

    var cwd: [protocol.max_workspace_bytes]u8 = undefined;
    var configure = try testing.completeConfiguration("reload-words-config", "", try testing.canonicalCwd(io, &cwd), "model-a");
    configure.configuration.tools = try .of(&.{ "alpha", "find_tools" });
    configure.configuration.loaded_tools = try .of(&.{"find_tools"});
    const session = (try storage.configure(&configure, .{})).accepted.session;
    try testing.submitTestMessage(&storage, &tmp, "reload-words-message", "reload-words-message", session.slice(), "reload and search");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store_module.settleCallsForTesting(&storage, &tmp, model, "reload-words-calls", &.{.{
        .item_id = "item-1",
        .name = "find_tools",
        .encoded_call_id = "call-1",
        .decoded_call_id = "call-1",
        .encoded_arguments = "{\\\"reload\\\":true,\\\"words\\\":\\\"alpha\\\"}",
        .decoded_arguments = "{\"reload\":true,\"words\":\"alpha\"}",
    }});
    const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, &owner, &host_parts.lifecycle, &host.scratch_used, null);
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
    const revisions = try testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1", .{session.slice()});

    try std.testing.expectEqual(execution_turn.Admission.admitted, runFindTools(&run, &input));
    try std.testing.expectEqual(@as(u64, 2), owner.rows[0].ask_generation.load(.acquire));
    var text: [512]u8 = undefined;
    const bytes = try reloadText(&storage, session, input.binding.action_id, &text);
    try std.testing.expect(std.mem.startsWith(u8, bytes, reload_asked_one ++ "\nLoaded these tools; they are available on your next request:\n"));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "- alpha: ") != null);
    try std.testing.expectEqual(revisions + 1, try testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1", .{session.slice()}));
    try std.testing.expect(!storage.isFenced());
}

test "a find_tools reload with invalid words is refused and asks no server" {
    const testing = store_module.testing;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: ReloadScript = undefined;
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    try fixture.start(&mcp_client, listOf(&.{"alpha"}), &.{});
    defer fixture.script.stop();
    var owner = try server_mcp_relist.Relist.init(std.testing.allocator, &fixture.servers, 1);
    defer owner.deinit();
    var storage: store_module.Store = undefined;
    try testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;
    _ = owner.ask(0);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));

    const session = try reloadSession(&storage, &tmp, io, "reload-refused-config");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store_module.settleCallsForTesting(&storage, &tmp, model, "reload-refused-calls", &.{.{
        .item_id = "item-1",
        .name = "find_tools",
        .encoded_call_id = "call-1",
        .decoded_call_id = "call-1",
        .encoded_arguments = "{\\\"reload\\\":true,\\\"words\\\":7}",
        .decoded_arguments = "{\"reload\":true,\"words\":7}",
    }});
    const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, &owner, &host_parts.lifecycle, &host.scratch_used, null);
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
    const revisions = "SELECT count(*) FROM session_revision WHERE session_ref=?1";
    const before = try testing.queryU64(&storage, revisions, .{session.slice()});
    try std.testing.expectEqual(execution_turn.Admission.admitted, runFindTools(&run, &input));
    try std.testing.expectEqual(before, try testing.queryU64(&storage, revisions, .{session.slice()}));
    try testing.expectActionEvidence(&storage, session.slice(), input.binding.action_id, .unattempted, .{ .primary = .{ .effect = .excluded } });
    var text: [256]u8 = undefined;
    try std.testing.expectEqualStrings("Rui could not find tools: words must be a string. Nothing was loaded.", try reloadText(&storage, session, input.binding.action_id, &text));
    try std.testing.expectEqual(@as(u64, 1), owner.rows[0].ask_generation.load(.acquire));
    try std.testing.expect(!storage.isFenced());
}

test "a find_tools reload under heap exhaustion retries later without fencing, and its asks fold into one more list" {
    const testing = store_module.testing;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const same = listOf(&.{"alpha"});
    var fixture: ReloadScript = undefined;
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    try fixture.start(&mcp_client, same, &.{ same, same, same });
    defer fixture.script.stop();
    var owner = try server_mcp_relist.Relist.init(std.testing.allocator, &fixture.servers, 1);
    defer owner.deinit();
    var storage: store_module.Store = undefined;
    try testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;
    _ = owner.ask(0);
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));

    const session = try reloadSession(&storage, &tmp, io, "reload-oom-config");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store_module.settleCallsForTesting(&storage, &tmp, model, "reload-oom-calls", &.{.{
        .item_id = "item-1",
        .name = "find_tools",
        .encoded_call_id = "call-1",
        .decoded_call_id = "call-1",
        .encoded_arguments = "{\\\"reload\\\":true}",
        .decoded_arguments = "{\"reload\":true}",
    }});
    const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, &owner, &host_parts.lifecycle, &host.scratch_used, null);
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };
    var failing_snapshot: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, findToolsReload(&run, failing_snapshot.allocator()));
    try std.testing.expectEqual(@as(u64, 1), owner.rows[0].ask_generation.load(.acquire));
    var failing_report: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 1 });
    try std.testing.expectError(error.WriteFailed, findToolsReload(&run, failing_report.allocator()));
    try std.testing.expectEqual(@as(u64, 2), owner.rows[0].ask_generation.load(.acquire));
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = fail_index });
        run.shared.allocator = failing.allocator();
        const admission = runFindTools(&run, &input);
        run.shared.allocator = std.testing.allocator;
        try std.testing.expect(!storage.isFenced() and host.lifecycle.launchAllowed());
        if (!failing.has_induced_failure) {
            try std.testing.expectEqual(execution_turn.Admission.admitted, admission);
            break;
        }
        try std.testing.expectEqual(execution_turn.Admission.retry_later, admission);
    }
    try std.testing.expect(owner.rows[0].ask_generation.load(.acquire) >= 3);
    var text: [256]u8 = undefined;
    try std.testing.expectEqualStrings(reload_asked_one, try reloadText(&storage, session, input.binding.action_id, &text));
    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    try std.testing.expectEqual(@as(usize, 2), fixture.script.requests.load(.acquire));
    try std.testing.expect(!storage.isFenced());
}

test "recovery separates live Actions from model operations and sees backend removal" {
    var records: [3]execution.CustodyRecord = @splat(.{});
    var custody = execution.CustodyPool.initialize(&records);
    var entries: [1]Slots.Entry = undefined;
    var run: Run = .{ .shared = undefined, .settings = undefined, .execution = undefined, .slots = .{ .pool = &custody } };
    run.slots.table = Slots.testSlots(&entries, &.{.{ .provider = .{ .owner = .{ .token = custody.reserve().?, .binding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 2, .attempt_ordinal = 1 } } } }});
    var active: server_mcp.Active = .{ .attempt = .{ .parts = undefined, .token = custody.reserve().?, .labels = undefined, .background_after_ms = null, .binding = .{ .session = "abcdef".*, .turn_id = 3, .parent_operation_id = 4, .action_id = 5 } } };
    var hosted: HostedActions = .{};
    defer hosted.mcp.entries.deinit(std.testing.allocator);
    var turn: NativeTurn = .{ .run = &run, .reactor = null, .workspace = undefined, .measurement = undefined, .hosted = &hosted, .attempts = undefined };
    const actions = turn.activeActions();
    const models = turn.activeOperations();
    try std.testing.expectEqual(records.len, actions.maximum_exclusions);
    try std.testing.expectEqual(entries.len, models.maximum_exclusions);
    try hosted.mcp.entries.append(std.testing.allocator, &active);
    try std.testing.expect(actions.contains(5) and !models.contains(5));
    try std.testing.expect(models.contains(2) and !actions.contains(2));
    _ = hosted.mcp.entries.pop();
    try std.testing.expect(!actions.contains(5));
}

const PendingOverflowFixture = struct {
    tmp: std.testing.TmpDir,
    storage: store_module.Store,
    root: [protocol.max_store_bytes]u8,
    root_length: usize,
    lease: platform.StoreLease,
    records: [19]execution.CustodyRecord = @splat(.{}),
    slot_entries: [19]Slots.Entry = undefined,
    sessions: [19]protocol.Bounded(protocol.max_session_bytes) = @splat(.{}),
    host: Fixture,
    run: Run,
    parts: TestParts = undefined,
    execution: execution_owner.Execution = undefined,
    work: pages.Mapped(Workspace),
    entries: [4]output_retention.Entry = @splat(.{}),
    retention: output_retention.Queue,

    fn init(self: *PendingOverflowFixture) !void {
        try self.initForBurst(false);
    }

    fn initForBurst(self: *PendingOverflowFixture, mysql: bool) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        if (mysql)
            try store_module.testing.openLiveMysqlLanes(&self.storage, &self.tmp)
        else
            try store_module.testingStoreWith(&.{ .engine = .sqlite }, &self.storage, &self.tmp, std.testing.io, .{});
        errdefer self.storage.close() catch unreachable;
        try self.initParts();
    }

    fn initParts(self: *PendingOverflowFixture) !void {
        self.root_length = try self.tmp.dir.realPath(std.testing.io, &self.root);
        self.lease.paths = .{};
        try self.lease.paths.scratch.set(self.path());
        self.host = .{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &self.lease, .store = &self.storage };
        self.parts.attach(&self.host, &self.lease);
        self.execution.init(&self.records, null, &self.parts.lifecycle, &self.host.scratch_used, null);
        self.run = .{ .shared = testing_parts.sharedOf(&self.host), .settings = testing_parts.settingsOf(&self.host), .execution = &self.execution, .slots = .{ .pool = &self.execution.custody, .table = Slots.testSlots(&self.slot_entries, &.{}) } };
        self.retention = output_retention.Queue.initialize(std.testing.io, self.path(), self.budget(), &self.entries);
        self.run.shared.retention = &self.retention;
        self.work = try pages.Mapped(Workspace).map();
    }

    fn path(self: *PendingOverflowFixture) []const u8 {
        return self.root[0..self.root_length];
    }

    fn budget(self: *PendingOverflowFixture) ScratchBudget {
        return .{ .used = &self.host.scratch_used, .limit = 4 * 1024 * 1024 };
    }

    fn deinit(self: *PendingOverflowFixture) void {
        self.deinitParts();
        const fenced = self.storage.isFenced();
        self.storage.close() catch |err| if (!fenced or err != error.StoreCloseFailed) unreachable;
        self.tmp.cleanup();
    }

    fn deinitParts(self: *PendingOverflowFixture) void {
        var walk = self.run.slots.each(.model_preparing);
        while (walk.next()) |slot| self.run.release(slot);
        shutdownExecution(&self.run, self.work.value);
        self.work.unmap();
        self.retention.cleanupAll();
    }

    fn admit(self: *PendingOverflowFixture, index: usize, key: []const u8, compound: bool) !AttemptOwner {
        return self.admitOn(0, index, key, compound);
    }

    fn admitOn(self: *PendingOverflowFixture, lane: u8, index: usize, key: []const u8, compound: bool) !AttemptOwner {
        const session = if (self.storage.kind() == .mysql)
            try store_module.testing.configureTestSessionHomedOn(&self.storage, lane, store_module.compiled_lanes, key)
        else
            try store_module.testing.configureTestSession(&self.storage, key);
        self.sessions[index] = session;
        var name: [96]u8 = undefined;
        try store_module.testingSubmitMessage(&self.storage, &self.tmp, try std.fmt.bufPrint(&name, "{s}-first", .{key}), try std.fmt.bufPrint(&name, "{s}-first", .{key}), session.slice(), "first");
        if (compound) {
            const large = try std.testing.allocator.alloc(u8, 200_000);
            defer std.testing.allocator.free(large);
            @memset(large, 'x');
            try store_module.testing.submitTestMessageParts(&self.storage, &self.tmp, try std.fmt.bufPrint(&name, "{s}-middle", .{key}), session.slice(), &.{ .{ .bytes = large }, .{ .bytes = @embedFile("codecs/fixtures/image-input/pixel.png"), .kind = .{ .image = .{} } } });
            try store_module.testingSubmitMessage(&self.storage, &self.tmp, try std.fmt.bufPrint(&name, "{s}-last", .{key}), try std.fmt.bufPrint(&name, "{s}-last", .{key}), session.slice(), "last");
        }
        var admission = (try self.storage.admitNextModelAttempt(.{})).?;
        if (compound) {
            try self.storage.settleModelAttemptFailure(admission.permit.binding, .{ .uncorrelated = "provider_context_overflow" }, .context_overflow, .{});
            admission = (try self.storage.admitNextModelAttempt(.{})).?;
        }
        const token = self.run.slots.take().?;
        const slot = try self.run.slots.attachSlot(token, &admission.permit);
        try std.testing.expectEqual(self.run.slots.at(index), slot);
        const binding = slot.model_preparing.binding;
        slot.model_preparing.watch = admission.watch;
        return .{ .token = token, .binding = binding, .purpose = if (compound) .compaction else .assistant_response, .watch = admission.watch };
    }

    fn parkTransfer(fixture: *PendingOverflowFixture, reactor: *provider.Reactor, owner: AttemptOwner) !void {
        const index = owner.token.index;
        var name: [32]u8 = undefined;
        const file = try fixture.tmp.dir.createFile(std.testing.io, try std.fmt.bufPrint(&name, "walk-request-{d}", .{index}), .{ .read = true });
        const request: provider.PreparedRequest = .{ .file = file, .length = 0, .charged = 0, .structured_output = false, .provider = provider_route.nameOf(.codex), .codec = .@"openai-responses/2", .headers = .{ .count = 0 } };
        var retained: ?named_scratch.Owner = null;
        var transfer: provider.Transfer = undefined;
        try transfer.start(reactor, &request, owner.binding, .{}, &retained);
        fixture.run.slots.moveSlot(fixture.run.shared.lifecycle, fixture.run.slots.at(index), .provider, .{ .owner = owner, .transfer = transfer });
    }

    fn stage(self: *PendingOverflowFixture, index: usize, owner: AttemptOwner) !void {
        var retained: ?named_scratch.Owner = null;
        var capture = try provider.ResponseCapture.init(std.testing.io, self.path(), self.budget(), owner.binding, false, false, &retained, @sizeOf(PendingFailure));
        errdefer capture.deinit(std.testing.io, self.budget());
        try capture.seal(std.testing.io, false, 0);
        var response: provider.SealedResponse = .{ .io = std.testing.io, .file = capture.file, .length = capture.length, .charged = capture.charged, .budget = self.budget(), .workspace = capture.workspace };
        var request_id: protocol.Bounded(256) = .{};
        try request_id.set("original-overflow-request");
        var diagnostic: [37]u8 = @splat('d');
        const failure: store_module.ModelFailure = .{ .rejected = .{ .code = "provider_context_overflow", .request_id = request_id, .diagnostic = &diagnostic, .report = .ofMessage("original report") } };
        try std.testing.expectEqual(@as(?bool, true), beginOverflowFailure(&self.run, owner, failure, .context_overflow, &response));
        @memset(&diagnostic, 'z');
        self.run.slots.moveSlot(self.run.shared.lifecycle, self.run.slots.at(index), .model_failure_preparing, .{ .owner = owner, .response = response });
        try std.testing.expectEqualStrings("ddddddddddddddddddddddddddddddddddddd", self.run.slots.at(index).model_failure_preparing.response.state(PendingFailure).diagnostic.slice());
    }

    fn expectReleased(self: *PendingOverflowFixture) !void {
        try std.testing.expectEqual(@as(u64, 0), self.host.scratch_used.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), self.execution.custody.occupied());
        try std.testing.expectEqual(@as(usize, 0), self.run.slots.status().occupied);
        try std.testing.expect(!self.storage.isFenced());
    }
};

const LaunchHost = struct {
    fixture: PendingOverflowFixture,
    owners: [3]Home = undefined,
    homes: [3]*LaneLink = undefined,
    messages: [2]Message = undefined,

    const Message = struct {
        command: wire_request.MessageCommand,
        reply: store_module.MessageReply = undefined,
        job: store_module.testing.LaneMessage = undefined,

        fn enqueue(self: *Message, fixture: *PendingOverflowFixture, unit: *store_module.LaneUnit, session: []const u8, key: []const u8) !void {
            const file = try fixture.tmp.dir.createFile(std.testing.io, key, .{ .read = true });
            try file.writeStreamingAll(std.testing.io, "newer");
            try file.sync(std.testing.io);
            self.command = try store_module.testing.completeMessage(key, session, file, "newer");
            self.job = .{ .input = .{
                .io = std.testing.io,
                .served = fixture.storage.servedSet(),
                .tools = fixture.storage.hostTools(),
                .command = &self.command,
                .committed = null,
                .initial_skills = null,
                .captured = null,
                .reply = &self.reply,
                .receipt = null,
            }, .faults = .{} };
            try std.testing.expect(try unit.lane.enqueue(&self.job.loan, session, .fixture));
        }

        fn receive(self: *Message, unit: *store_module.LaneUnit) !void {
            defer self.command.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(unit.receive(false));
            try finish(unit);
            try self.job.loan.result;
            try std.testing.expect(self.job.loan.done.isSet() and self.reply == .accepted and !self.reply.accepted.replayed);
        }
    };

    fn init(self: *LaunchHost, lanes: u8, with_bash: bool) !void {
        const fixture = &self.fixture;
        fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
        if (store_module.compiled_lanes < lanes) return error.SkipZigTest;
        fixture.tmp = std.testing.tmpDir(.{});
        errdefer fixture.tmp.cleanup();
        try store_module.testing.hostSchedule.open(&fixture.storage, &fixture.tmp);
        errdefer store_module.testing.hostSchedule.close(&fixture.storage);
        try fixture.initParts();
        errdefer fixture.deinitParts();
        for (0..lanes) |i| {
            const key = ([_][]const u8{ "first-home", "second-home", "third-home" })[i];
            const session = try store_module.testing.configureTestSessionHomedOn(&fixture.storage, @intCast(i), store_module.compiled_lanes, key);
            fixture.sessions[i] = session;
            if (with_bash) {
                if (i == 0) try store_module.testing.hostSchedule.queueBash(&fixture.storage, &fixture.tmp, session.slice(), "old-bash");
            } else try store_module.testingSubmitMessage(&fixture.storage, &fixture.tmp, key, key, session.slice(), "first");
        }
        for (self.owners[0..lanes], 0..) |*home, i| {
            home.* = .{ .link = .{ .unit = .{ .lane = &fixture.storage.lanes()[i] } }, .scratch = &fixture.work.value.lane0 };
            home.link.unit.attach(fixture.run.shared.lifecycle.dispatchSender());
            self.homes[i] = &home.link;
        }
        fixture.run.homes = self.homes[0..lanes];
        fixture.run.lane_count = lanes;
    }

    fn deinit(self: *LaunchHost) void {
        for (self.fixture.run.homes) |home| {
            home.unit.stop();
            home.unit.detach();
        }
        self.fixture.run.homes = &.{};
        self.fixture.deinitParts();
        store_module.testing.hostSchedule.close(&self.fixture.storage);
        self.fixture.tmp.cleanup();
    }

    fn finish(unit: *store_module.LaneUnit) !void {
        while (!unit.advance()) unit.awaitForTesting();
        try std.testing.expect(!unit.lost());
    }

    fn survey(unit: *store_module.LaneUnit) !void {
        _ = try unit.submit(.{ .survey = .{ .paused = false, .capacity = .fromFree(3, true) } });
        while (!unit.advance()) unit.awaitForTesting();
        try unit.completion().survey;
    }

    fn model(self: *LaunchHost, index: usize) !AttemptOwner {
        const unit = &self.homes[index].unit;
        try survey(unit);
        var prep: store_module.ModelAdmissionPreparation = .{};
        defer prep.deinit();
        try std.testing.expect(try unit.admit(.message, &prep, 1, null, .{}));
        try finish(unit);
        const result = unit.completion().admission;
        try std.testing.expectEqual(1, try result.result);
        var saved = result.saved[0];
        const slots = &self.fixture.run.slots;
        const token = slots.take().?;
        const slot = try slots.attachSlot(token, &saved.permit);
        const binding = slot.model_preparing.binding;
        try std.testing.expectEqualStrings(self.fixture.sessions[index].slice(), &binding.session);
        try std.testing.expect(unit.lane.authorized(binding));
        return .{ .token = token, .binding = binding, .purpose = .assistant_response, .watch = saved.watch };
    }
};

fn reconcileControlsLive(run: *Run, workspace: *Workspace) !void {
    var home: Home = .{ .link = .{ .unit = .{ .lane = run.shared.store.bind() } }, .scratch = &workspace.lane0 };
    const unit = &home.link.unit;
    unit.attach(run.shared.lifecycle.dispatchSender());
    defer {
        unit.stop();
        unit.detach();
    }
    inline for (.{ .model_preparing, .model_failure_preparing }) |kind| {
        var walk = run.slots.each(kind);
        while (walk.next()) |slot| {
            const binding, const watch = if (kind == .model_preparing)
                .{ slot.model_preparing.binding, slot.model_preparing.watch }
            else
                .{ slot.model_failure_preparing.owner.binding, slot.model_failure_preparing.owner.watch };
            try std.testing.expect(try unit.lane.beginAdmission(1));
            unit.lane.selectSession(binding.session);
            unit.lane.endAdmission();
            unit.lane.authorize(.{ .permit = .{ .binding = binding }, .watch = watch });
        }
    }
    var native: NativeTurn = .{ .run = run, .workspace = workspace, .reactor = null, .hosted = undefined, .measurement = undefined, .attempts = undefined };
    while (unit.reconcile()) {
        try LaunchHost.finish(unit);
        try home.finish(&native, false);
    }
}

test "a home with only future retries reserves no admission credit until one is due" {
    const mapped = try pages.Mapped(PendingOverflowFixture).map();
    defer mapped.unmap();
    const fixture = mapped.value;
    fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
    try fixture.init();
    defer fixture.deinit();
    const session = try store_module.testing.configureTestSession(&fixture.storage, "future-retry");
    try store_module.testingSubmitMessage(&fixture.storage, &fixture.tmp, "task", "task", session.slice(), "work");
    const binding = (try fixture.storage.admitNextModelAttempt(.{})).?.permit.binding;
    try fixture.storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "temporary" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
    var served: providers.Providers = .{};
    try served.table.set(provider_route.nameOf(.codex), .{ .formats = .testingResponses("http://127.0.0.1:1/responses"), .credential = .none });
    fixture.run.settings.providers = &served;
    var memo_entries: [fixture.records.len]model_adapter.HistoryMemos.Entry = undefined;
    fixture.run.history_memos = .of(&memo_entries, "");
    defer fixture.run.history_memos.deinit(std.testing.io);
    var home: Home = .{ .link = .{ .unit = .{ .lane = fixture.storage.bind() } }, .scratch = &fixture.work.value.lane0 };
    const unit = &home.link.unit;
    unit.attach(fixture.run.shared.lifecycle.dispatchSender());
    defer {
        unit.stop();
        unit.detach();
    }
    while (unit.discovering()) {
        try std.testing.expect(try unit.submit(.{ .recover = .{ .actions = .empty(), .models = .empty() } }));
        try LaunchHost.finish(unit);
        _ = try unit.completion().recovery;
    }
    try LaunchHost.survey(unit);
    var native: NativeTurn = .{ .run = &fixture.run, .workspace = fixture.work.value, .reactor = null, .hosted = undefined, .measurement = undefined, .attempts = undefined };
    try std.testing.expect(unit.lane.current() and unit.lane.ready.set.retryWaiting());
    const now = native.unixMilliseconds().?;
    home.tokens = .{ .open = std.math.maxInt(usize) };
    try std.testing.expect(!try home.startAdmission(&native, .retry, now));
    try std.testing.expectEqual(std.math.maxInt(usize), home.tokens.open);
    try std.testing.expect(try home.startAdmission(&native, .retry, now + 600_000));
    try LaunchHost.finish(unit);
    fixture.run.slots.giveBack(home.tokens.tokens[0..home.tokens.width]);
    _ = unit.completion();
}

test "launch arbitration leaves two deferred models linked while a third home launches" {
    const mapped = try pages.Mapped(LaunchHost).map();
    defer mapped.unmap();
    const host = mapped.value;
    try host.init(3, false);
    defer host.deinit();
    const fixture = &host.fixture;
    const run = &fixture.run;
    var credentials: provider.Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer credentials.deinit();
    var reactor: provider.Reactor = undefined;
    try reactor.initForTesting(std.testing.allocator, std.testing.io, .{ .credentials = &credentials, .endpoints = provider.builtInEndpoints(.{ .codex = "http://127.0.0.1:1/responses", .openai = null, .chatgpt = null }), .capacity = 3, .inactivity_seconds = 1, .scratch_path = fixture.path(), .budget = fixture.budget() });
    defer reactor.deinit();
    defer shutdownExecution(run, fixture.work.value);
    for (0..3) |index| {
        const owner = try host.model(index);
        try fixture.parkTransfer(&reactor, owner);
        const ticket = try fixture.storage.durableTicketFor(&owner.binding.session, false);
        run.slots.setLaunchTicket(run.slots.at(owner.token.index), ticket);
    }
    for (&host.messages, 0..) |*message, i| try message.enqueue(fixture, &host.homes[i].unit, fixture.sessions[i].slice(), if (i == 0) "new-first" else "new-second");
    try std.testing.expect(advanceDurableLaunches(run, &reactor));
    try std.testing.expectEqual(2, run.slots.table.count(.launching));
    try std.testing.expect(run.slots.at(2).provider.awaiting_sync == null);
    try std.testing.expect(!advanceDurableLaunches(run, &reactor));
    for (&host.messages, 0..) |*message, i| {
        try std.testing.expect(run.slots.at(i).provider.awaiting_sync != null);
        try message.receive(&host.homes[i].unit);
    }
}

test "launch arbitration checks supersession before retrying parked Bash and proves failures before readmission" {
    const Case = enum { model, prepare, plan, spawn, superseded };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("failure case {t}\n", .{case});
        const mapped = try pages.Mapped(LaunchHost).map();
        defer mapped.unmap();
        const host = mapped.value;
        try host.init(2, case != .model);
        defer host.deinit();
        const fixture = &host.fixture;
        const run = &fixture.run;
        const unit = &host.homes[0].unit;
        const session = fixture.sessions[0].slice();
        const slot = run.slots.at(0);
        if (case == .model) {
            _ = try host.model(0);
            finishModelPreparationFailure(run, slot, slot.model_preparing, error.InjectedFirstPreparationFailure, .{}, null);
        } else {
            try LaunchHost.survey(unit);
            var input: store_module.ActionExecutionInput = undefined;
            try std.testing.expect(try unit.pickBash(.{ .out = &input, .capacity = .fromFree(2, true), .timeout_ms = 30_000 }, .{}));
            try LaunchHost.finish(unit);
            var saved = (try unit.completion().bash).?;
            const token = run.slots.take().?;
            const binding = try run.slots.pool.attach(token, &saved.permit);
            var attempt = testAttempt(run.shared, run.slots.pool, token, binding);
            attempt.admission = saved.watch;
            queueBashAttempt(run, 0, attempt);
            if (case == .prepare) {
                var failure: bash.PreparationFailure = .{ .cause = error.BashCommandTooLong, .cleanup = .{} };
                finishBashPreparationFailure(run, slot, &failure);
            } else {
                run.bash_scan = .fixed((&test_places)[0..1]);
                const prepared = &fixture.work.value.bash_lanes.at(0).prepared;
                prepared.* = .{
                    .scratch = bashScratch(run),
                    .allocator = std.testing.allocator,
                    .session = fixture.sessions[0],
                    .store_selector = "",
                    .workspace = .{},
                    .bash_path = "/nonexistent/rui-test-bash",
                    .timeout_ms = 1000,
                    .faults = .{ .spawn = case == .plan },
                    .command = try std.testing.allocator.dupeSentinel(u8, "true", 0),
                    .stdout_capture = null,
                    .stderr_capture = null,
                };
                try prepared.workspace.set(fixture.path());
                const ticket = try fixture.storage.durableTicketFor(&binding.session, false);
                if (case == .superseded) {
                    const message = &host.messages[0];
                    try message.enqueue(fixture, unit, session, "before-retry");
                    startDurableBash(run, slot, prepared, ticket);
                    try std.testing.expect(slot.bash_preparing.stage == .parked);
                    try message.receive(unit);
                    prepared.faults.spawn = true;
                    try std.testing.expect(!advanceBashPreparation(run, fixture.work.value));
                    try std.testing.expect(unit.failures.first == null);
                    var native = NativeTurn.init(run, fixture.work.value, null, undefined, undefined, attempt.parts);
                    const home = &host.owners[0];
                    try std.testing.expect(try home.start(&native, native.unixMilliseconds()));
                    try LaunchHost.finish(unit);
                    try home.finish(&native, false);
                    try fixture.expectReleased();
                    const next = try host.model(0);
                    try std.testing.expectEqual(message.reply.accepted.admission_id, next.watch.?.cutoff);
                    continue;
                }
                startDurableBash(run, slot, prepared, ticket);
            }
        }
        try std.testing.expect(slot.* == .saving_failure);
        try std.testing.expectEqual(1, run.slots.status().occupied);
        const original = unit.lane.pendingLaunch(session).?;
        const message = &host.messages[0];
        try message.enqueue(fixture, unit, session, "after-failure");
        try std.testing.expect(try unit.startFailure(false));
        try LaunchHost.finish(unit);
        try std.testing.expect(unit.lane.pendingLaunch(session) == null);
        try std.testing.expect(slot.* == .saving_failure);
        try Home.finishFailure(run, unit.completion().failure);
        try fixture.expectReleased();
        try message.receive(unit);
        try std.testing.expect(!unit.reconcile());
        const next = try host.model(0);
        try std.testing.expect(!std.meta.eql(original, execution.CustodyBinding.of(next.binding)));
        try std.testing.expectEqual(message.reply.accepted.admission_id, next.watch.?.cutoff);
        unit.lane.finishAttempt(original, null);
        try std.testing.expect(unit.lane.authorized(next.binding));
        try std.testing.expect(!fixture.storage.isFenced());
    }
}

const Arrival = enum { host_stop, session_stop, new_message };

const ModelPath = enum { admission, retry };

test "an event after any step of a model admission or retry leaves nothing held" {
    for (std.enums.values(ModelPath)) |path| for (std.enums.values(Arrival)) |arrival| {
        var steps: usize = 0;
        errdefer std.debug.print("path {t}, {t} after {d} steps\n", .{ path, arrival, steps });
        while (try interruptedRun(path, arrival, steps)) : (steps += 1) try std.testing.expect(steps < 64);
        try std.testing.expect(steps > 1);
    };
}

const Schedule = struct {
    native: *NativeTurn,
    home: *Home,
    session: []const u8,
    observed_ms: u64,

    fn step(self: Schedule) !bool {
        const unit = &self.home.link.unit;
        if (!unit.idle()) {
            try LaunchHost.finish(unit);
            try self.home.finish(self.native, false);
            return true;
        }
        if (unit.receive(false)) return true;
        if (try store_module.MailLoop.advance(self.home.mail.?)) return true;
        if (unit.lane.available() and try self.home.start(self.native, self.observed_ms)) return true;
        if (self.native.advanceDurableLaunches()) return true;
        const run = self.native.run;
        var launching = run.slots.each(.launching);
        const slot = launching.next() orelse return false;
        try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(5)), .{ .store = run.shared.store, .ticket = slot.provider.awaiting_sync.? }, struct {
            fn settled(context: anytype) !bool {
                return context.store.ticketState(context.ticket) != .pending;
            }
        }.settled);
        return self.native.advanceDurableLaunches();
    }

    fn handedOver(self: Schedule) usize {
        var count: usize = 0;
        var walk = self.native.run.slots.each(.provider);
        while (walk.next()) |slot| {
            if (slot.provider.awaiting_sync == null and std.mem.eql(u8, &slot.provider.owner.binding.session, self.session)) count += 1;
        }
        return count;
    }

    fn runningRequest(self: Schedule) ?store_module.AttemptBinding {
        inline for (.{ .provider, .launching }) |kind| {
            var walk = self.native.run.slots.each(kind);
            while (walk.next()) |slot| {
                if (std.mem.eql(u8, &slot.provider.owner.binding.session, self.session)) return slot.provider.owner.binding;
            }
        }
        return null;
    }
};

fn settleArrival(schedule: Schedule, arrival: Arrival, stop: *store_module.testing.LaneStop, message: *LaunchHost.Message) !void {
    var handed_over: ?usize = null;
    var answered = false;
    for (0..256) |_| {
        if (!try schedule.step()) {
            if (answered) break;
            answered = true;
            const loan = if (arrival == .session_stop) &stop.job.loan else &message.job.loan;
            try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(5)), loan, store_module.LaneLoan.returned);
            try loan.wait(std.testing.io);
        } else if (arrival == .session_stop and schedule.home.link.unit.idle() and stop.job.reply == .accepted) {
            if (handed_over) |before| try std.testing.expect(schedule.handedOver() <= before) else handed_over = schedule.handedOver();
        }
    } else return error.NeverSettled;
    if (arrival == .new_message) return std.testing.expect(message.reply == .accepted);
    try std.testing.expect(handed_over != null);
    try std.testing.expectEqual(0, schedule.handedOver());
}

fn expectHomeIdle(home: *Home) !void {
    try std.testing.expect(home.link.unit.idle());
    try std.testing.expect(home.core_call == null);
    try std.testing.expect(home.round == null);
    try std.testing.expect(home.link.bash == null);
    try std.testing.expect(home.messages.next() == .idle);
    try std.testing.expect(home.continuations.next() == .idle);
}

fn messageQueued(storage: *store_module.Store) !bool {
    const observed = try std.testing.allocator.create(store_module.Observed);
    defer std.testing.allocator.destroy(observed);
    try storage.observeCommand("arriving-message", null, observed);
    return observed.full.observation.kind.message.?.queue.?.state == .queued;
}

fn expectArrivedMessage(storage: *store_module.Store, running: ?store_module.AttemptBinding) !void {
    if (try messageQueued(storage)) {
        try storage.settleModelAttemptFailure(running orelse return error.NoRunningRequest, .{ .uncorrelated = "temporary" }, .ordinary, .{});
        _ = try storage.admitNextModelAttempt(.{});
    }
    try std.testing.expect(!try messageQueued(storage));
}

fn interruptedRun(path: ModelPath, arrival: Arrival, after: usize) !bool {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const mapped = try pages.Mapped(PendingOverflowFixture).map();
    defer mapped.unmap();
    const fixture = mapped.value;
    fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
    try fixture.init();
    defer fixture.deinit();
    const run = &fixture.run;
    const storage = &fixture.storage;
    const configured = try store_module.testing.configureTestSession(storage, "interrupted");
    const session = configured.slice();
    try store_module.testingSubmitMessage(storage, &fixture.tmp, "task", "task", session, "work");
    const peer = try http.testing.Peer.start(gpa, .{});
    defer peer.stop();
    var served: providers.Providers = .{};
    try served.table.set(provider_route.nameOf(.codex), .{ .formats = .testingResponses(peer.url()), .credential = .none });
    run.settings.providers = &served;
    run.scratch_budget = fixture.budget();
    run.credentials = .{ .allocator = gpa, .io = io };
    defer run.credentials.deinit();
    var memo_entries: [fixture.records.len]model_adapter.HistoryMemos.Entry = undefined;
    run.history_memos = .of(&memo_entries, "");
    defer run.history_memos.deinit(io);
    var reactor: provider.Reactor = undefined;
    try reactor.initForTesting(gpa, io, .{ .credentials = &run.credentials, .endpoints = provider.builtInEndpoints(.{ .codex = peer.url(), .openai = null, .chatgpt = null }), .capacity = 1, .inactivity_seconds = 5, .scratch_path = fixture.path(), .budget = fixture.budget() });
    defer reactor.deinit();
    if (path == .retry) {
        const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "temporary" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
    }
    var measurement: lifecycle_measurement.Measurement = .{};
    var hosted: HostedActions = .{};
    var native = NativeTurn.init(run, fixture.work.value, &reactor, &measurement, &hosted, fixture.execution.attempts(storage, run.shared.probes, 30_000));
    const homes = try heap_unfilled.allocUnfilled(run.shared.allocator, Home, 1);
    const home = &homes[0];
    home.init(&storage.lanes()[0], &fixture.work.value.lane0);
    const unit = &home.link.unit;
    var links = [_]*LaneLink{&home.link};
    run.homes = &links;
    run.lane_count = 1;
    unit.attach(run.shared.lifecycle.dispatchSender());
    home.startMail(storage, .{});
    run.shared.lifecycle.finishHomeStartup();
    var drained = false;
    defer if (!drained) {
        drainHomes(&native, homes);
        shutdownExecution(run, fixture.work.value);
    };
    while (unit.discovering()) {
        try std.testing.expect(try unit.submit(.{ .recover = .{ .actions = .empty(), .models = .empty() } }));
        try LaunchHost.finish(unit);
        _ = try unit.completion().recovery;
    }
    const now = native.unixMilliseconds().?;
    const schedule: Schedule = .{ .native = &native, .home = home, .session = session, .observed_ms = if (path == .retry) now + 600_000 else now };
    const reached = for (0..after) |_| {
        if (!try schedule.step()) break false;
    } else true;
    if (!reached) try std.testing.expectEqual(1, schedule.handedOver());

    var stop: store_module.testing.LaneStop = .{};
    var message: LaunchHost.Message = undefined;
    switch (arrival) {
        .host_stop => _ = run.shared.lifecycle.advance(.ending),
        .session_stop => try stop.enqueue(unit.lane, session),
        .new_message => try message.enqueue(fixture, unit, session, "arriving-message"),
    }
    defer if (arrival == .new_message) message.command.removeTemporaryContent(io) catch unreachable;
    if (arrival != .host_stop) {
        try settleArrival(schedule, arrival, &stop, &message);
        try std.testing.expect(run.shared.lifecycle.launchAllowed());
        try expectHomeIdle(home);
        try std.testing.expect(!fixture.work.value.lane0.model_preparation.state.active);
        try std.testing.expectEqual(schedule.handedOver(), run.slots.status().occupied);
    }
    drained = true;
    drainHomes(&native, homes);
    const running = schedule.runningRequest();
    shutdownExecution(run, fixture.work.value);
    try std.testing.expect(!fixture.work.value.lane0.model_preparation.state.active);
    try fixture.expectReleased();
    if (arrival == .new_message) try expectArrivedMessage(storage, running);
    return reached;
}

test "prepared requests require the saved family before authentication or dispatch" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_]bool{ true, false }) |leased| {
        for ([_]bool{ false, true }) |supported| {
            const mapped = try pages.Mapped(PendingOverflowFixture).map();
            defer mapped.unmap();
            const fixture = mapped.value;
            fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
            try fixture.init();
            defer fixture.deinit();
            const owner = try fixture.admit(0, "saved-family", false);
            const run = &fixture.run;
            const slot = run.slots.at(0);
            const peer = try http.testing.Peer.start(gpa, .{});
            defer peer.stop();
            const name = provider_route.nameOf(.codex);
            const formats: provider.Formats = if (supported) .testingResponses(peer.url()) else .one(.{ .url = peer.url(), .codec = .@"anthropic-messages/1" });
            var served: providers.Providers = .{};
            try served.table.set(name, .{ .formats = formats, .credential = if (leased) .{ .chatgpt_device = .{ .path = "/unused", .refresh = .synthetic } } else .none });
            run.settings.providers = &served;
            var worker: AuthWorker = .{ .io = io };
            run.auth_worker = &worker;
            run.scratch_budget = fixture.budget();
            run.credentials = .{ .allocator = gpa, .io = io };
            defer run.credentials.deinit();
            var endpoints: provider.Endpoints = .{};
            try endpoints.set(name, formats);
            var reactor: provider.Reactor = undefined;
            try reactor.initForTesting(gpa, io, .{ .credentials = &run.credentials, .endpoints = endpoints, .capacity = 1, .inactivity_seconds = 5, .scratch_path = fixture.path(), .budget = fixture.budget() });
            defer reactor.deinit();
            var preparation: model_adapter.Preparation = undefined;
            var retained: ?named_scratch.Owner = null;
            preparation.page.open(owner.binding);
            try preparation.init(io, fixture.path(), fixture.budget(), protocol.servedBuiltIns(.endpoint), null, .{}, &retained);
            defer if (preparation.state.active) preparation.cancel();
            defer if (slot.* == .model_authenticating) {
                preparation.request.deinit(io, fixture.budget());
                run.release(slot);
            } else if (slot.* == .provider) {
                slot.provider.transfer.deinit();
                run.release(slot);
            };
            var listings: listing_slot.ListingArray(ListingWork) = .initFill(.{ .fetch = undefined, .credential = null, .response = null });
            var scratch_written = false;
            var advances: usize = 0;
            while (slot.* == .model_preparing) : (advances += 1) {
                try std.testing.expect(advances < 4096);
                try std.testing.expect(advanceOfflineModelPreparation(run, &reactor, 0, &preparation, .{ .fixed = &preparation.request }, &listings, 64, 4));
                scratch_written = scratch_written or fixture.host.scratch_used.load(.acquire) != 0;
            }
            try std.testing.expect(scratch_written);
            try std.testing.expect(retained == null);
            if (supported and leased) {
                try std.testing.expect(worker.state == .requested);
                try std.testing.expect(slot.* == .model_authenticating);
            } else try std.testing.expect(worker.state == .idle);
            if (supported and !leased) {
                try std.testing.expect(slot.* == .provider);
                try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), .{ .peer = peer, .reactor = &reactor }, struct {
                    fn sent(context: anytype) !bool {
                        try context.reactor.client.drive(context.reactor);
                        try context.peer.pump();
                        return context.peer.seen.requests == 1;
                    }
                }.sent);
            } else {
                try reactor.client.drive(&reactor);
                try peer.pump();
                try std.testing.expectEqual(0, peer.seen.requests);
            }
            if (!supported) {
                try fixture.expectReleased();
                try std.testing.expect(fixture.host.lifecycle.launchAllowed());
                var observed: store_module.Observed = undefined;
                try fixture.storage.observeCommand("saved-family-first", null, &observed);
                const failed = observed.full.observation.kind.message.?.queue.?.state.failed;
                try std.testing.expectEqualStrings("incompatible_saved_connection", failed.code.slice());
            }
        }
    }
}

test "a Session stopped while its claimed call waits at the handoff never launches" {
    if (!test_pause.enabled) return error.SkipZigTest;
    const mapped = try pages.Mapped(PendingOverflowFixture).map();
    defer mapped.unmap();
    const fixture = mapped.value;
    fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
    try fixture.init();
    defer fixture.deinit();
    const owner = try fixture.admit(0, "stopped-at-handoff", false);
    var credentials: provider.Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer credentials.deinit();
    var reactor: provider.Reactor = undefined;
    try reactor.initForTesting(std.testing.allocator, std.testing.io, .{ .credentials = &credentials, .endpoints = provider.builtInEndpoints(.{ .codex = "http://127.0.0.1:1/responses", .openai = null, .chatgpt = null }), .capacity = 1, .inactivity_seconds = 1, .scratch_path = fixture.path(), .budget = fixture.budget() });
    defer reactor.deinit();
    defer shutdownExecution(&fixture.run, fixture.work.value);
    var home: Home = .{ .link = .{ .unit = .{ .lane = fixture.storage.bind() } }, .scratch = &fixture.work.value.lane0 };
    const unit = &home.link.unit;
    try std.testing.expect(try unit.lane.beginAdmission(1));
    unit.lane.selectSession(owner.binding.session);
    unit.lane.endAdmission();
    unit.lane.authorize(.{ .permit = .{ .binding = owner.binding }, .watch = owner.watch });
    try fixture.parkTransfer(&reactor, owner);
    const slot = fixture.run.slots.at(0);
    fixture.run.slots.setLaunchTicket(slot, launchTicket(&fixture.run, &owner.binding.session, "test", false).?);
    slot.provider.gate = .holding_handoff;
    var stop: protocol.SessionStopCommand = .{};
    try stop.key.set("stop-at-handoff");
    try stop.session.set(fixture.sessions[0].slice());
    try std.testing.expect(fixture.storage.stopSession(&stop, .{}) == .accepted);
    unit.attach(fixture.run.shared.lifecycle.dispatchSender());
    defer {
        unit.stop();
        unit.detach();
    }
    var native: NativeTurn = .{ .run = &fixture.run, .workspace = fixture.work.value, .reactor = null, .hosted = undefined, .measurement = undefined, .attempts = undefined };
    while (unit.reconcile()) {
        try LaunchHost.finish(unit);
        try home.finish(&native, false);
    }
    try std.testing.expect(advanceDurableLaunches(&fixture.run, &reactor));
    try std.testing.expectEqual(@as(usize, 0), fixture.run.slots.status().occupied);
}

test "durable launches visit only the calls waiting for a sync" {
    const mapped = try pages.Mapped(PendingOverflowFixture).map();
    defer mapped.unmap();
    const fixture = mapped.value;
    fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
    try fixture.init();
    defer fixture.deinit();
    const owners = [_]AttemptOwner{ try fixture.admit(0, "walk-launched", false), try fixture.admit(1, "walk-parked", false) };
    var credentials: provider.Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer credentials.deinit();
    var reactor: provider.Reactor = undefined;
    try reactor.initForTesting(std.testing.allocator, std.testing.io, .{ .credentials = &credentials, .endpoints = provider.builtInEndpoints(.{ .codex = "http://127.0.0.1:1/responses", .openai = null, .chatgpt = null }), .capacity = 2, .inactivity_seconds = 1, .scratch_path = fixture.path(), .budget = fixture.budget() });
    defer reactor.deinit();
    defer shutdownExecution(&fixture.run, fixture.work.value);
    for (owners) |owner| try fixture.parkTransfer(&reactor, owner);
    const parked = fixture.run.slots.at(1);
    const ticket = launchTicket(&fixture.run, &owners[1].binding.session, "test", false).?;
    try std.testing.expectEqual(store_module.TicketState.durable, fixture.storage.ticketStateWithTiming(ticket, null));
    fixture.run.slots.setLaunchTicket(parked, ticket);
    try std.testing.expectEqual(@as(usize, 1), fixture.run.slots.table.count(.launching));
    try std.testing.expectEqual(@as(usize, 1), fixture.run.slots.table.count(.provider));
    try std.testing.expect(advanceDurableLaunches(&fixture.run, &reactor));
    try std.testing.expectEqual(@as(usize, 0), fixture.run.slots.table.count(.launching));
    var walk = fixture.run.slots.each(.provider);
    try std.testing.expectEqual(fixture.run.slots.at(0), walk.next().?);
    try std.testing.expectEqual(parked, walk.next().?);
    try std.testing.expect(walk.next() == null);
    try std.testing.expect(!advanceDurableLaunches(&fixture.run, &reactor));
}

test "a quiet command with no pipe event is stopped once supplied time reaches its deadline, earliest first" {
    const Sleeper = struct {
        extern "c" fn pause() c_int;

        fn start() !std.process.Child.Id {
            const child = std.c.fork();
            if (child < 0) return error.TestForkFailed;
            if (child == 0) {
                _ = std.c.setpgid(0, 0);
                while (true) _ = pause();
            }
            _ = std.c.setpgid(child, child);
            return child;
        }

        fn stop(child: std.process.Child.Id) void {
            _ = std.c.kill(child, std.posix.SIG.KILL);
            _ = std.c.waitpid(child, null, 0);
        }
    };
    const mapped = try pages.Mapped(PendingOverflowFixture).map();
    defer mapped.unmap();
    const fixture = mapped.value;
    fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
    try fixture.init();
    defer fixture.deinit();
    const run = &fixture.run;
    run.bash_ready = try bash.ReadySet.open();
    defer {
        run.bash_ready.?.close();
        run.bash_ready = null;
    }
    const age: std.Io.Duration = .fromSeconds(1);
    const live = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    if (live.raw.nanoseconds < age.nanoseconds) return error.SkipZigTest;
    const started = live.subDuration(.{ .raw = age, .clock = .awake });
    const later = try Sleeper.start();
    defer Sleeper.stop(later);
    const sooner = try Sleeper.start();
    defer Sleeper.stop(sooner);
    var commands = [_]bash.Execution{ Slots.testExecution(later, started, 20, (try bash.ReadySet.open()).handle), Slots.testExecution(sooner, started, 10, (try bash.ReadySet.open()).handle) };
    defer for (commands) |command| if (command.exit_watch) |idle| {
        _ = std.c.close(idle);
    };
    defer for (0..commands.len) |index| run.slots.table.set(run.slots.at(index), .free);
    for (&commands, 0..) |*command, index| {
        const slot = run.slots.at(index);
        run.slots.table.set(slot, .{ .bash_preparing = .{ .attempt = .{ .parts = undefined, .token = .{ .index = @intCast(index), .generation = 1 }, .labels = undefined, .background_after_ms = null, .binding = .{ .session = "abcdef".*, .turn_id = 1, .parent_operation_id = 1, .action_id = index } } } });
        run.slots.startBash(run.shared.lifecycle, slot, command, run.bash_ready);
    }
    const later_deadline = commands[0].lifecycle.view().deadline.?;
    const sooner_deadline = commands[1].lifecycle.view().deadline.?;
    const tick: std.Io.Clock.Duration = .{ .raw = .fromNanoseconds(1), .clock = .awake };

    try std.testing.expect(!advanceBash(run, fixture.work.value, sooner_deadline.subDuration(tick)));
    try std.testing.expectEqual(@as(usize, 2), run.slots.table.count(.bash_quiet));
    try std.testing.expectEqual(commands[1].deadlineNs(), run.slots.quiet_deadline_ns);

    try std.testing.expect(advanceBash(run, fixture.work.value, sooner_deadline));
    try std.testing.expect(commands[1].lifecycle.view().phase != .running);
    try std.testing.expectEqual(.running, commands[0].lifecycle.view().phase);
    try std.testing.expectEqual(run.slots.at(1), run.slots.table.first(.bash).?);
    try std.testing.expectEqual(run.slots.at(0), run.slots.table.first(.bash_quiet).?);
    try std.testing.expectEqual(commands[0].deadlineNs(), run.slots.quiet_deadline_ns);
    run.slots.table.set(run.slots.at(1), .free);

    try std.testing.expect(!advanceBash(run, fixture.work.value, later_deadline.subDuration(tick)));
    try std.testing.expectEqual(.running, commands[0].lifecycle.view().phase);
    try std.testing.expectEqual(@as(usize, 1), run.slots.table.count(.bash_quiet));

    try std.testing.expect(advanceBash(run, fixture.work.value, later_deadline));
    try std.testing.expect(commands[0].lifecycle.view().phase != .running);
    try std.testing.expectEqual(@as(usize, 0), run.slots.table.count(.bash_quiet));
    try std.testing.expectEqual(std.math.maxInt(u64), run.slots.quiet_deadline_ns);
}

test "a settlement that a Stop superseded on the lane leaves the Host serving" {
    const mapped = try pages.Mapped(PendingOverflowFixture).map();
    defer mapped.unmap();
    const fixture = mapped.value;
    fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
    try fixture.init();
    defer fixture.deinit();
    const owner = try fixture.admit(0, "superseded-settlement", false);
    const run = &fixture.run;
    const work = fixture.work.value;
    var credentials: provider.Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer credentials.deinit();
    var reactor: provider.Reactor = undefined;
    try reactor.initForTesting(std.testing.allocator, std.testing.io, .{ .credentials = &credentials, .endpoints = provider.builtInEndpoints(.{ .codex = "http://127.0.0.1:1/responses", .openai = null, .chatgpt = null }), .capacity = 1, .inactivity_seconds = 1, .scratch_path = fixture.path(), .budget = fixture.budget() });
    defer reactor.deinit();
    const item = "{\"type\":\"message\",\"id\":\"late-answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"late\"}]}";
    const body = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ item ++ "}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"late-response\",\"status\":\"completed\",\"output\":[" ++ item ++ "]}}\n\n";
    var retained: ?named_scratch.Owner = null;
    const request_file = try fixture.tmp.dir.createFile(std.testing.io, "late-request", .{ .read = true });
    const request: provider.PreparedRequest = .{ .file = request_file, .length = 0, .charged = 0, .structured_output = false, .provider = provider_route.nameOf(.codex), .codec = .@"openai-responses/2", .headers = .{ .count = 0 } };
    var transfer: provider.Transfer = undefined;
    try transfer.start(&reactor, &request, owner.binding, .{ .response_workspace_bytes = body.len }, &retained);
    const slot = run.slots.at(0);
    run.slots.moveSlot(run.shared.lifecycle, slot, .provider, .{ .owner = owner, .transfer = transfer });
    try slot.provider.transfer.response.file.writePositionalAll(std.testing.io, body, 0);
    try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&slot.provider.transfer.stream, .{ .body = body.len }));
    try slot.provider.transfer.response.seal(std.testing.io, false, body.len);
    var loan: SettlementLoan = .{ .model = null };
    completeTransfer(run, work, slot, .{ .transfer = &slot.provider.transfer, .outcome = .{ .transport_finished = .{ .disposition = .success, .http_status = 200 } }, .fact = provider_facts.answered(200), .queued_after = 0 }, &loan.model);
    var stop: protocol.SessionStopCommand = .{};
    try stop.key.set("superseding-stop");
    try stop.session.set(fixture.sessions[0].slice());
    try std.testing.expect(fixture.storage.stopSession(&stop, .{}) == .accepted);

    var wake = try DispatchWake.init();
    defer wake.deinit();
    var link: LaneLink = .{ .unit = .{ .lane = &fixture.storage.lanes()[0] } };
    var links = [_]*LaneLink{&link};
    var registration: store_module.Store.DispatchRegistration = undefined;
    fixture.storage.attachDispatch(&registration, fixture.storage.lanes(), wake.sender());
    defer fixture.storage.detachDispatch(&registration);
    link.unit.attach(wake.sender());
    defer {
        link.unit.stop();
        link.unit.detach();
    }
    run.homes = &links;
    try link.unit.settleModel(settleItemOf(run, work, &loan.model.?), false);
    while (!link.unit.idle()) if (!link.unit.advance()) link.unit.awaitForTesting();
    var native = NativeTurn.init(run, work, null, undefined, undefined, undefined);
    try loan.finish(&native, link.unit.nextDelivery().?, false);
    try fixture.expectReleased();
}

test "pending compound overflow advances round robin while another completion settles" {
    var phase: []const u8 = "stage pending failures";
    errdefer std.debug.print("pending fairness phase {s}\n", .{phase});
    const mapped = try pages.Mapped(PendingOverflowFixture).map();
    defer mapped.unmap();
    const fixture = mapped.value;
    fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
    try fixture.init();
    defer fixture.deinit();
    const first = try fixture.admit(0, "pending-first", true);
    try fixture.stage(0, first);
    const second = try fixture.admit(1, "pending-second", true);
    try fixture.stage(1, second);
    const work = fixture.work.value;
    try std.testing.expect(advancePendingFailure(&fixture.run));
    try std.testing.expect(fixture.run.slots.at(0).model_failure_preparing.response.state(PendingFailure).floor.facts != null);
    try std.testing.expect(fixture.run.slots.at(1).model_failure_preparing.response.state(PendingFailure).floor.facts == null);
    try std.testing.expect(advancePendingFailure(&fixture.run));
    try std.testing.expect(fixture.run.slots.at(1).model_failure_preparing.response.state(PendingFailure).floor.facts != null);
    const normal = try fixture.admit(2, "pending-normal", false);
    var credentials: provider.Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer credentials.deinit();
    var reactor: provider.Reactor = undefined;
    try reactor.initForTesting(std.testing.allocator, std.testing.io, .{ .credentials = &credentials, .endpoints = provider.builtInEndpoints(.{ .codex = "http://127.0.0.1:1/responses", .openai = null, .chatgpt = null }), .capacity = 1, .inactivity_seconds = 1, .scratch_path = fixture.path(), .budget = fixture.budget() });
    defer reactor.deinit();
    const item = "{\"type\":\"message\",\"id\":\"normal-answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"normal completed\"}]}";
    const body = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ item ++ "}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"normal-response\",\"status\":\"completed\",\"output\":[" ++ item ++ "]}}\n\n";
    var retained: ?named_scratch.Owner = null;
    const request_file = try fixture.tmp.dir.createFile(std.testing.io, "normal-request", .{ .read = true });
    const request: provider.PreparedRequest = .{ .file = request_file, .length = 0, .charged = 0, .structured_output = false, .provider = provider_route.nameOf(.codex), .codec = .@"openai-responses/2", .headers = .{ .count = 0 } };
    var transfer: provider.Transfer = undefined;
    try transfer.start(&reactor, &request, normal.binding, .{ .response_workspace_bytes = body.len }, &retained);
    fixture.run.slots.moveSlot(fixture.run.shared.lifecycle, fixture.run.slots.at(2), .provider, .{ .owner = normal, .transfer = transfer });
    try fixture.run.slots.at(2).provider.transfer.response.file.writePositionalAll(std.testing.io, body, 0);
    try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&fixture.run.slots.at(2).provider.transfer.stream, .{ .body = body.len }));
    try fixture.run.slots.at(2).provider.transfer.response.seal(std.testing.io, false, body.len);
    completeTransferNow(&fixture.run, work, fixture.run.slots.at(2), .{ .transfer = &fixture.run.slots.at(2).provider.transfer, .outcome = .{ .transport_finished = .{ .disposition = .success, .http_status = 200 } }, .fact = provider_facts.answered(200), .queued_after = 0 });
    try std.testing.expect(fixture.run.slots.at(2).* == .free);
    phase = "normal completion committed its authoritative final output";
    try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&fixture.storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND resolution_code='answer' AND output_item_count=1", .{normal.binding.operation_id}));
    try std.testing.expectEqual(@as(usize, 2), fixture.execution.custody.occupied());
    var steps: usize = 0;
    while (fixture.execution.custody.occupied() != 0) : (steps += 1) {
        try std.testing.expect(steps < 512);
        try std.testing.expect(advancePendingFailure(&fixture.run));
    }
    try std.testing.expect(steps > 4);
    phase = "retained original failure committed";
    for ([_]AttemptOwner{ first, second }) |owner| {
        try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&fixture.storage, "SELECT count(*) FROM model_call o JOIN content c ON c.content_id=o.resolution_content_id WHERE o.operation_id=?1 AND resolution_code='context_overflow' AND last_failure_code='provider_context_overflow' AND request_id='original-overflow-request' AND c.digest=?2", .{ owner.binding.operation_id, store_module.testing.Blob{ .bytes = &protocol.contentDigest("ddddddddddddddddddddddddddddddddddddd") } }));
    }
    try fixture.expectReleased();
    try std.testing.expect(fixture.host.lifecycle.launchAllowed());
}

test "pending compound overflow cancellation fence and shutdown release partial floor owners" {
    for ([_]enum { damaged, stop_cursor, stop_ready, fence, shutdown }{ .damaged, .stop_cursor, .stop_ready, .fence, .shutdown }) |mode| {
        const mapped = try pages.Mapped(PendingOverflowFixture).map();
        defer mapped.unmap();
        const fixture = mapped.value;
        fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
        try fixture.init();
        defer fixture.deinit();
        const owner = try fixture.admit(0, "pending-control", true);
        try fixture.stage(0, owner);
        const pending = fixture.run.slots.at(0).model_failure_preparing.response.state(PendingFailure);
        var steps: usize = 0;
        while (if (mode == .stop_ready) !pending.floor.ready else mode != .damaged and pending.floor.cursor == null) : (steps += 1) {
            try std.testing.expect(steps < 256);
            try std.testing.expect(advancePendingFailure(&fixture.run));
        }
        try std.testing.expect(fixture.host.scratch_used.load(.acquire) >= @sizeOf(PendingFailure));
        switch (mode) {
            .damaged => {
                try store_module.testing.handDelete(&fixture.storage, "DELETE FROM session_revision WHERE session_ref=?1", .{fixture.sessions[0].slice()});
                try std.testing.expect(advancePendingFailure(&fixture.run));
                try std.testing.expect(fixture.host.lifecycle.launchAllowed());
                try std.testing.expect(fixture.storage.leavesOut(&owner.binding.session));
            },
            .stop_cursor, .stop_ready => {
                var stop: protocol.SessionStopCommand = .{};
                try stop.key.set("pending-stop");
                try stop.session.set(fixture.sessions[0].slice());
                try std.testing.expect(fixture.storage.stopSession(&stop, .{}) == .accepted);
                try reconcileControlsLive(&fixture.run, fixture.work.value);
            },
            .fence => {
                _ = fixture.host.lifecycle.advance(.fenced);
                try std.testing.expect(advancePendingFailure(&fixture.run));
            },
            .shutdown => shutdownExecution(&fixture.run, fixture.work.value),
        }
        try fixture.expectReleased();
        const changes = fixture.run.slots.status().revision;
        releaseSlots(&fixture.run, fixture.work.value);
        try std.testing.expectEqual(changes, fixture.run.slots.status().revision);
        try fixture.expectReleased();
        try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&fixture.storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND last_failure_code IS NULL", .{owner.binding.operation_id}));
    }
}

test "pending compound overflow sent through immediate failure fences without a history scan" {
    const mapped = try pages.Mapped(PendingOverflowFixture).map();
    defer mapped.unmap();
    const fixture = mapped.value;
    fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
    try fixture.init();
    defer fixture.deinit();
    const owner = try fixture.admit(0, "pending-immediate", true);
    saveImmediateFailure(&fixture.run, owner.binding, .{ .uncorrelated = "provider_context_overflow" }, .context_overflow);
    try std.testing.expect(!fixture.host.lifecycle.launchAllowed());
    try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&fixture.storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND resolution_code IS NULL AND last_failure_code IS NULL AND history_level IS NULL", .{owner.binding.operation_id}));
    try std.testing.expectEqual(@as(u64, 0), fixture.host.scratch_used.load(.acquire));
    try std.testing.expect(!fixture.storage.isFenced());
}

test "pending compound overflow from HTTP and SSE retains original failure through response ownership transfer" {
    const Transport = enum { http, sse };
    for ([_]Transport{ .http, .sse }) |transport| {
        var phase: []const u8 = "prepare real transfer";
        errdefer std.debug.print("pending {s} overflow phase {s}\n", .{ @tagName(transport), phase });
        const mapped = try pages.Mapped(PendingOverflowFixture).map();
        defer mapped.unmap();
        const fixture = mapped.value;
        fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
        try fixture.init();
        defer fixture.deinit();
        const owner = try fixture.admit(0, if (transport == .http) "pending-http" else "pending-sse", true);
        var credentials: provider.Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
        defer credentials.deinit();
        var reactor: provider.Reactor = undefined;
        try reactor.initForTesting(std.testing.allocator, std.testing.io, .{
            .endpoints = provider.builtInEndpoints(.{ .codex = "http://127.0.0.1:1/responses", .openai = null, .chatgpt = null }),
            .credentials = &credentials,
            .capacity = 1,
            .inactivity_seconds = 1,
            .scratch_path = fixture.path(),
            .budget = fixture.budget(),
            .observation = .{},
        });
        defer reactor.deinit();
        defer shutdownExecution(&fixture.run, fixture.work.value);
        const body: []const u8 = if (transport == .http)
            "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"original HTTP report\"}}"
        else
            "data: {\"type\":\"error\",\"code\":\"context_length_exceeded\",\"message\":\"original SSE report\"}\n\n";
        const report: []const u8 = if (transport == .http) "context_length_exceeded: original HTTP report" else "context_length_exceeded: original SSE report";
        const correlation: []const u8 = if (transport == .http) "original-http-request" else "original-sse-request";
        const status: u16 = if (transport == .http) 400 else 200;
        var retained: ?named_scratch.Owner = null;
        const request_file = try fixture.tmp.dir.createFile(std.testing.io, "pending-overflow-request", .{ .read = true });
        const request: provider.PreparedRequest = .{ .file = request_file, .length = 0, .charged = 0, .structured_output = false, .provider = provider_route.nameOf(.codex), .codec = .@"openai-responses/2", .headers = .{ .count = 0 } };
        var transfer: provider.Transfer = undefined;
        try transfer.start(&reactor, &request, owner.binding, .{ .response_workspace_bytes = @sizeOf(PendingFailure) }, &retained);
        const slot = fixture.run.slots.at(0);
        fixture.run.slots.moveSlot(fixture.run.shared.lifecycle, slot, .provider, .{ .owner = owner, .transfer = transfer });
        try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&slot.provider.transfer.stream, .{ .head = .{
            .kind = .final,
            .status = status,
            .fields = &.{.{ .name = "x-request-id", .value = correlation }},
        } }));
        try std.testing.expectEqual(http.Verdict.accept, reactor.observe(&slot.provider.transfer.stream, .{ .body = body.len }));
        try slot.provider.transfer.response.file.writePositionalAll(std.testing.io, body, 0);
        try slot.provider.transfer.response.seal(std.testing.io, false, body.len);
        const response_fd = slot.provider.transfer.response.file.handle;
        try std.testing.expect(std.c.fcntl(response_fd, std.c.F.GETFD) >= 0);
        phase = "decode provider failure and hand response to pending owner";
        completeTransferNow(&fixture.run, fixture.work.value, slot, .{
            .transfer = &slot.provider.transfer,
            .outcome = .{ .transport_finished = .{ .disposition = if (transport == .http) .permanent_http else .success, .http_status = status } },
            .fact = provider_facts.answered(status),
            .queued_after = 0,
        });
        try std.testing.expect(slot.* == .model_failure_preparing);
        try std.testing.expectEqual(response_fd, slot.model_failure_preparing.response.file.handle);
        try std.testing.expect(std.c.fcntl(response_fd, std.c.F.GETFD) >= 0);
        try fixture.execution.custody.checkAttached(owner.token, .{ .model = owner.binding });
        try Slots.checkSlotCustodyAgreement(fixture.run.slots.table.entries(), &fixture.execution.custody, null);
        const pending = slot.model_failure_preparing.response.state(PendingFailure);
        const expected_kind: std.meta.Tag(store_module.ModelFailure) = if (transport == .http) .correlated else .rejected;
        try std.testing.expectEqual(expected_kind, pending.kind);
        const restored = pending.value().evidence();
        try std.testing.expectEqual(diagnostics.Effect.answered, restored.primary.effect);
        try std.testing.expectEqual(diagnostics.Capture.disabled, restored.capture);
        if (transport == .http) {
            try std.testing.expectEqualDeep(provider_facts.answered(status), restored.primary);
        } else try std.testing.expectEqual(status, restored.primary.status.?);
        try std.testing.expectEqualStrings("provider_context_overflow", pending.code.slice());
        try std.testing.expectEqualStrings(correlation, pending.request_id.slice());
        try expectPendingReport(report, &pending.report);
        var diagnostic: protocol.Bounded(512) = .{};
        if (transport == .sse) {
            try std.testing.expectEqual(error.ContextOverflow, fixture.work.value.interpretation.rejected.reason);
            var expected_buffer: [512]u8 = undefined;
            try diagnostic.set(fixture.work.value.interpretation.rejected.format(&expected_buffer));
        }
        try std.testing.expectEqualStrings(diagnostic.slice(), pending.diagnostic.slice());
        try std.testing.expectEqual(@as(u64, @sizeOf(PendingFailure)), fixture.host.scratch_used.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), fixture.execution.custody.occupied());
        fixture.work.value.provider_failure.clear();
        fixture.work.value.provider_failure.report = .ofMessage("later unrelated provider report");
        if (transport == .sse) fixture.work.value.interpretation.rejected.code = "later_unrelated_rejection";
        phase = "finish bounded floor walk with retained original failure";
        var steps: usize = 0;
        while (slot.* == .model_failure_preparing) : (steps += 1) {
            try std.testing.expect(steps < 512);
            try std.testing.expect(std.c.fcntl(response_fd, std.c.F.GETFD) >= 0);
            try fixture.execution.custody.checkAttached(owner.token, .{ .model = owner.binding });
            const saved = slot.model_failure_preparing.response.state(PendingFailure);
            try std.testing.expectEqual(expected_kind, saved.kind);
            try std.testing.expectEqualStrings("provider_context_overflow", saved.code.slice());
            try std.testing.expectEqualStrings(correlation, saved.request_id.slice());
            try expectPendingReport(report, &saved.report);
            try std.testing.expectEqualStrings(diagnostic.slice(), saved.diagnostic.slice());
            try std.testing.expect(advancePendingFailure(&fixture.run));
        }
        try std.testing.expect(steps > 1);
        try expectSavedEvidence(&fixture.storage, fixture.sessions[0].slice(), owner.binding, restored);
        try std.testing.expect(std.c.fcntl(response_fd, std.c.F.GETFD) < 0);
        if (transport == .http) {
            try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&fixture.storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND resolution_code='context_overflow' AND last_failure_code='provider_context_overflow' AND request_id=?2 AND resolution_content_id IS NULL", .{ owner.binding.operation_id, correlation }));
        } else {
            try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&fixture.storage, "SELECT count(*) FROM model_call o JOIN content c ON c.content_id=o.resolution_content_id WHERE o.operation_id=?1 AND resolution_code='context_overflow' AND last_failure_code='provider_context_overflow' AND request_id=?2 AND c.digest=?3", .{ owner.binding.operation_id, correlation, store_module.testing.Blob{ .bytes = &protocol.contentDigest(diagnostic.slice()) } }));
        }
        try fixture.expectReleased();
        try std.testing.expect(fixture.host.lifecycle.launchAllowed());
    }
}

test "EXR-92 a Host started before its MCP server serves holds the server's new tool after a pushed list change" {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const Script = @import("mcp/test_server.zig");
    const poll = @import("test_poll");
    const testing = store_module.testing;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var listening: Script.Listening = .{};
    var script: Script = .{ .reply = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n", .more = &.{
        listOf(&.{ "alpha", "beta" }),
        listOf(&.{ "alpha", "beta", "gamma" }),
    }, .listening = &listening };
    try script.start();
    defer script.stop();
    var url: [128]u8 = undefined;
    var server: server_mcp_settings.Server = .{ .background_after_ms = null };
    try server.label.set("docs");
    @memcpy(server.transport.http.token.bytes[0..6], "secret");
    server.transport.http.token.len = 6;
    try server.transport.http.url.set(try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/mcp", .{script.port}));
    try server.attach(&mcp_client);
    var servers = [_]server_mcp_settings.Server{server};
    var owner = try server_mcp_relist.Relist.init(std.testing.allocator, &servers, 1);
    defer owner.deinit();
    var storage: store_module.Store = undefined;
    try testing.testingStoreToolSet(&storage, &tmp, io, null);
    defer storage.close() catch unreachable;
    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
    var host_parts: TestParts = undefined;
    host_parts.attach(&host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&.{}, &owner, &host_parts.lifecycle, &host.scratch_used, null);
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .slots = .{ .pool = &execution_state.custody } };

    try owner.startup(io, &storage, null, null);
    try std.testing.expect(!(try store_module.testing.hasHostTool(&storage, "beta")));

    const Drive = struct {
        run: *Run,
        storage: *store_module.Store,
        script: *const Script,
        listening: *const Script.Listening,
        target: ?[]const u8,
        fn reached(drive: *@This()) bool {
            _ = serviceRelist(drive.run);
            if (drive.listening.opens.load(.acquire) < 1) return false;
            if (drive.target) |name| return store_module.testing.hasHostTool(drive.storage, name) catch unreachable;
            return false;
        }
    };
    var first: Drive = .{ .run = &run, .storage = &storage, .script = &script, .listening = &listening, .target = "beta" };
    try poll.waitUntil(io, poll.after(io, .fromSeconds(30)), &first, Drive.reached);
    try std.testing.expectEqual(@as(usize, 2), script.requests.load(.acquire));

    listening.push("data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}\n\n");
    var second: Drive = .{ .run = &run, .storage = &storage, .script = &script, .listening = &listening, .target = "gamma" };
    try poll.waitUntil(io, poll.after(io, .fromSeconds(30)), &second, Drive.reached);
    try std.testing.expectEqual(@as(usize, 3), script.requests.load(.acquire));
    listening.finish();
}

test "list_models accepts one selector and a refresh flag" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try std.testing.expectEqual(ListModels.Request{}, (try ListModels.parse(arena, "{}")).?);
    const explicit = (try ListModels.parse(arena, "{\"connection\":\"work\",\"refresh\":true}")).?;
    try std.testing.expect(explicit.connection.?.eql(connection.Name.parse("work").?));
    try std.testing.expect(explicit.refresh);
    const model = (try ListModels.parse(arena, "{\"model\":\"gpt-6.2-sol\"}")).?;
    try std.testing.expectEqualStrings("gpt-6.2-sol", model.model.?);
    for ([_][]const u8{
        "{\"connection\":\"work\",\"model\":\"gpt-6.2-sol\"}",
        "{\"connection\":\"bad name\"}",
        "{\"model\":\"\"}",
        "{\"refresh\":\"yes\"}",
        "{\"unknown\":true}",
    }) |input| try std.testing.expect((try ListModels.parse(arena, input)) == null);
}

fn settleBody(comptime text: []const u8, comptime id: []const u8) []const u8 {
    const item = "{\"type\":\"message\",\"id\":\"" ++ id ++ "\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"" ++ text ++ "\"}]}";
    return "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ item ++ "}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"" ++ id ++ "-response\",\"status\":\"completed\",\"output\":[" ++ item ++ "]}}\n\n";
}

fn prepareSettleRequest(fix: *PendingOverflowFixture, transport: *provider.Reactor, index: usize, owner: AttemptOwner, content: []const u8, response_bytes: usize) !void {
    var name: [32]u8 = undefined;
    const file = try fix.tmp.dir.createFile(std.testing.io, try std.fmt.bufPrint(&name, "settle-request-{d}", .{index}), .{ .read = true });
    try file.writeStreamingAll(std.testing.io, content);
    try file.sync(std.testing.io);
    try std.testing.expect(fix.budget().allocate(content.len));
    const request: provider.PreparedRequest = .{ .file = file, .length = content.len, .charged = content.len, .structured_output = false, .provider = provider_route.nameOf(.codex), .codec = .@"openai-responses/2", .headers = .{ .count = 0 } };
    var retained: ?named_scratch.Owner = null;
    var transfer: provider.Transfer = undefined;
    try transfer.start(transport, &request, owner.binding, .{ .response_workspace_bytes = response_bytes }, &retained);
    fix.run.slots.moveSlot(fix.run.shared.lifecycle, fix.run.slots.at(index), .provider, .{ .owner = owner, .transfer = transfer });
}

fn waitForAnswers(peer: *http.testing.Peer, reactor: *provider.Reactor, count: usize) !void {
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(5)), .{
        .peer = peer,
        .reactor = reactor,
        .count = count,
    }, struct {
        fn finished(context: anytype) !bool {
            try context.reactor.client.drive(context.reactor);
            try context.peer.pump();
            try context.reactor.client.drive(context.reactor);
            return context.reactor.finishedCount() == context.count;
        }
    }.finished);
}

test "one completion call settles each answer once on its own binding with or without a lane group" {
    for ([_]bool{ false, true }) |grouped| {
        if (grouped and store_module.compiled_lanes < 2) continue;
        const mapped = try pages.Mapped(PendingOverflowFixture).map();
        defer mapped.unmap();
        const fixture = mapped.value;
        fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
        fixture.initForBurst(grouped) catch |err| switch (err) {
            error.SkipZigTest => continue,
            else => return err,
        };
        defer fixture.deinit();
        defer fixture.work.value.closeLanes(std.testing.io);
        const owners = try driveCompletions(fixture, grouped);
        try Slots.checkSlotCustodyAgreement(fixture.run.slots.table.entries(), &fixture.execution.custody, null);
        for (owners[0..if (grouped) @as(usize, 17) else 2], 0..) |owner, index| {
            const text = if (index == 1) "second completed" else "first completed";
            try store_module.testing.hostSchedule.expectAnswer(&fixture.storage, owner.binding.operation_id, text);
        }
    }
}

fn driveCompletions(fixture: *PendingOverflowFixture, grouped: bool) ![17]AttemptOwner {
    var phase: []const u8 = "admit two attempts on lane zero";
    errdefer std.debug.print("settlement phase {s}\n", .{phase});
    const Bodies = struct {
        first: []const u8,
        second: []const u8,
    };
    var bodies: Bodies = .{ .first = settleBody("first completed", "first-answer"), .second = settleBody("second completed", "second-answer") };
    var owners: [17]AttemptOwner = undefined;
    for (owners[0..if (grouped) @as(usize, 17) else 2], 0..) |*owner, i| {
        var buffer: [48]u8 = undefined;
        owner.* = try fixture.admitOn(@intFromBool(i == 16), i, try std.fmt.bufPrint(&buffer, "settle-{d}", .{i}), false);
    }
    const peer = try http.testing.Peer.start(std.testing.allocator, .{
        .context = &bodies,
        .on_request = struct {
            fn received(peer: *http.testing.Peer, stream: *http.testing.Peer.Stream) void {
                const chosen: *const Bodies = @ptrCast(@alignCast(peer.options.context.?));
                const body = if (std.mem.indexOf(u8, stream.body.items, "second") != null) chosen.second else chosen.first;
                peer.respondHeaders(stream, 200, body, &.{.{ .name = "content-type", .value = "text/event-stream" }});
            }
        }.received,
    });
    defer peer.stop();
    var credentials: provider.Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer credentials.deinit();
    var reactor: provider.Reactor = undefined;
    try reactor.initForTesting(std.testing.allocator, std.testing.io, .{ .credentials = &credentials, .endpoints = provider.builtInEndpoints(.{ .codex = peer.url(), .openai = null, .chatgpt = null }), .capacity = 2, .inactivity_seconds = 5, .scratch_path = fixture.path(), .budget = fixture.budget() });
    defer reactor.deinit();
    const response_bytes = @max(bodies.first.len, bodies.second.len);
    phase = "launch both transfers";
    try prepareSettleRequest(fixture, &reactor, 0, owners[0], "{\"marker\":\"first\"}", response_bytes);
    try prepareSettleRequest(fixture, &reactor, 1, owners[1], "{\"marker\":\"second\"}", response_bytes);
    for (0..2) |index| reactor.launch(&fixture.run.slots.at(index).provider.transfer);
    phase = "both transfers finished before one completion call";
    try waitForAnswers(peer, &reactor, 2);
    {
        const homes = try std.testing.allocator.alloc(Home, if (grouped) 2 else 1);
        const work = fixture.work.value;
        work.lane0.idle();
        var wake = try DispatchWake.init();
        defer wake.deinit();
        for (homes, 0..) |*home, index| {
            home.* = .{ .link = .{ .unit = .{ .lane = &fixture.storage.lanes()[index] } }, .scratch = &work.lane0 };
            home.link.unit.attach(wake.sender());
        }
        var links: [2]*LaneLink = undefined;
        for (homes, 0..) |*home, i| links[i] = &home.link;
        fixture.run.homes = links[0..homes.len];
        fixture.run.lane_count = @intCast(homes.len);
        fixture.host.probes.arm(.lane_scratch_map);
        var native: NativeTurn = .{ .run = &fixture.run, .workspace = work, .reactor = &reactor, .hosted = undefined, .measurement = undefined, .attempts = undefined };
        defer {
            drainHomes(&native, homes);
            fixture.run.homes = &.{};
        }
        const delayed = &homes[0].link.unit;
        if (!grouped) {
            try std.testing.expect(try native.collectCompletions());
            const home = &homes[0];
            while (home.link.ready.first != null or !delayed.idle()) {
                if (delayed.idle()) try std.testing.expect(try home.complete(&native));
                delayed.awaitForTesting();
                var sweep: independent.Sweep = .{};
                try home.advanceUnit(&native, &sweep);
            }
        } else {
            const Delay = @TypeOf(delayed.closing.delay);
            Delay.watch(@TypeOf(delayed.closing));
            defer _ = Delay.stop();
            const before = fixture.storage.commitGeneration();
            phase = "hold sixteen sealed answers while another home proves its answer";
            for (0..16) |index| {
                const following = index + 1;
                if (following >= 2) {
                    try prepareSettleRequest(fixture, &reactor, following, owners[following], "{}", response_bytes);
                    reactor.launch(&fixture.run.slots.at(following).provider.transfer);
                    try waitForAnswers(peer, &reactor, 1);
                }
                while (reactor.finishedCount() != 0) try std.testing.expect(try native.collectCompletions());
                const home = &homes[0];
                const unit = &home.link.unit;
                try std.testing.expect(try home.complete(&native));
                while (unit.phase == .running) {
                    unit.awaitForTesting();
                    var sweep: independent.Sweep = .{};
                    try home.advanceUnit(&native, &sweep);
                }
                try std.testing.expectEqual(index != 15, unit.held());
                try std.testing.expectEqual(before, fixture.storage.commitGeneration());
                try std.testing.expectEqual(17, fixture.execution.custody.occupied());
                try std.testing.expect(!work.lane0.settlingArmed());
                for (home.loans[0..unit.retained.members().len]) |*loan| try std.testing.expect(loan.model.?.output.source_length > 0);
            }
            try std.testing.expect(!work.extra.mapped(1));
            try std.testing.expect(delayed.phase == .closing);
            const ticket = delayed.retained.ticket.?;
            try std.testing.expect(try homes[1].complete(&native));
            for ([_]usize{ 1, 0 }) |index| {
                const home = &homes[index];
                while (!home.link.unit.idle()) {
                    home.link.unit.awaitForTesting();
                    var sweep: independent.Sweep = .{};
                    try home.advanceUnit(&native, &sweep);
                }
                if (index == 1) {
                    try std.testing.expectEqual(before + 1, fixture.storage.commitGeneration());
                    try std.testing.expect(fixture.storage.ticketState(ticket) == .pending);
                    try std.testing.expectEqual(16, fixture.execution.custody.occupied());
                    try std.testing.expect(fixture.run.slots.at(16).* == .free);
                }
            }
            try std.testing.expectEqual(before + 2, fixture.storage.commitGeneration());
            try fixture.expectReleased();
        }
    }
    phase = "both slots and custody released";
    try std.testing.expect(fixture.run.slots.at(0).* == .free);
    try std.testing.expect(fixture.run.slots.at(1).* == .free);
    try std.testing.expectEqual(@as(usize, 0), fixture.run.slots.status().occupied);
    try std.testing.expectEqual(@as(usize, 0), fixture.execution.custody.occupied());
    try std.testing.expect(!fixture.storage.isFenced());
    return owners;
}

fn stageGroupBash(fixture: *PendingOverflowFixture, home: *Home, binding: store_module.ActionAttemptBinding, comptime label: []const u8, line: []const u8) !void {
    const io = std.testing.io;
    const run = &fixture.run;
    const token = run.slots.take().?;
    var permit: store_module.ActionDispatchPermit = .{ .binding = binding };
    const attempt = try testBashAttempt(run.shared, &fixture.execution.custody, token, &permit);
    const now = std.Io.Clock.Timestamp.now(io, .awake);
    const command = try std.testing.allocator.create(bash.Execution);
    command.* = Slots.testExecution(1, now, 5000, null);
    command.leader = null;
    _ = command.lifecycle.apply(.{ .leader = .{ .term = .{ .exited = 0 }, .at = now } });
    _ = command.lifecycle.apply(.{ .grace = now.addDuration(.{ .raw = .fromMilliseconds(100), .clock = .awake }) });
    _ = command.lifecycle.apply(.{ .reap = .{ .term = .{ .exited = 0 }, .at = now } });
    _ = command.lifecycle.apply(.group_absent);
    try command.checkRetired();
    try command.session.set(&binding.session);
    var places: bash_paths.Places = .{};
    places.scan(line, fixture.path(), null);
    command.named = try .keep(std.testing.allocator, &places);
    const output = try fixture.tmp.dir.createFile(io, label ++ ".out", .{ .read = true });
    const bytes: [24_000]u8 = @splat('x');
    try std.testing.expect(fixture.budget().charge(bytes.len));
    try output.writeStreamingAll(io, &bytes);
    command.stdout_capture = .{ .file = output, .name = .{}, .charged = bytes.len };
    try command.stdout_capture.name.set(label ++ ".out");
    command.stderr_capture = .{ .file = try fixture.tmp.dir.createFile(io, label ++ ".err", .{ .read = true }), .name = .{} };
    try command.stderr_capture.name.set(label ++ ".err");
    const slot = run.slots.at(token.index);
    run.slots.moveSlot(run.shared.lifecycle, slot, .bash, .{ .attempt = attempt, .execution = command, .completed = .{ .slot = token.index } });
    home.link.ready.append(&slot.bash.completed.?.node);
}

test "Bash cleanup failure during a sibling replacement greeting keeps dispatch fenced after recovery" {
    if (store_module.compiled_lanes < 2) return error.SkipZigTest;
    const testing = store_module.testing;
    const io = std.testing.io;
    const mapped = try pages.Mapped(PendingOverflowFixture).map();
    defer mapped.unmap();
    const fixture = mapped.value;
    fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
    try fixture.initForBurst(true);
    defer fixture.deinit();
    const db = &fixture.storage;
    const run = &fixture.run;
    const lifecycle = run.shared.lifecycle;
    lifecycle.store_gate = db.launchGate();
    const local = try testing.configureTestSessionHomedOn(db, 0, store_module.compiled_lanes, "cleanup");
    const peer = try testing.configureTestSessionHomedOn(db, 1, store_module.compiled_lanes, "replacement");
    const first = try testing.hostSchedule.admitBash(db, &fixture.tmp, local.slice(), "cleanup");
    const other = try testing.hostSchedule.admitBash(db, &fixture.tmp, peer.slice(), "replacement");
    const home = try std.testing.allocator.create(Home);
    defer std.testing.allocator.destroy(home);
    home.* = .{ .link = .{ .unit = .{ .lane = &db.lanes()[0] } }, .scratch = &fixture.work.value.lane0 };
    try stageGroupBash(fixture, home, first, "cleanup", "true");
    _ = home.link.ready.popFirst();
    const slot = run.slots.at(0);
    try std.testing.expect(run.slots.claimTerminalDelivery(slot.bash.attempt.token));
    closeBashDelivery(run, slot);

    var sockets = try @import("socket_fixture.zig").Directory.init();
    defer sockets.cleanup();
    var path: [std.Io.net.UnixAddress.max_len]u8 = undefined;
    const address = try sockets.address("greeting", &path);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var wake = try DispatchWake.init();
    defer wake.deinit();
    var sibling: store_module.LaneUnit = .{ .lane = &db.lanes()[1] };
    sibling.attach(wake.sender());
    defer {
        sibling.stop();
        while (!sibling.idle() and !sibling.advance()) sibling.awaitForTesting();
        sibling.detach();
    }
    const state = testing.engineOf(sibling.lane).mysql.state;
    const original = state.target.?.address;
    defer state.target.?.address = original;
    state.target.?.address = .{ .unix_socket = address.path };
    state.testing_drop = .before_commit;
    try sibling.settleAction(.{ .binding = other, .code = .succeeded, .result = .{ .value = .{ .text = "saved" } }, .faults = .{} }, false);
    while (sibling.phase != .reclaiming) {
        try std.testing.expect(!sibling.advance());
        if (sibling.phase == .running or sibling.phase == .closing) sibling.awaitForTesting();
    }
    try std.testing.expect(state.connection.login_phase == .greeting);
    try std.testing.expect(db.redoPending() and lifecycle.acceptsPreparation() and !lifecycle.launchAllowed());
    try std.testing.expectError(error.LaunchPendingRecovery, lifecycle.tryLaunch());
    slot.bash.execution.stdout_capture.cleanup_fault = .persistent;
    defer if (slot.* == .bash) {
        slot.bash.execution.stdout_capture.cleanup_fault = .none;
    };
    try std.testing.expect(reclaimBash(run, slot, .now(io, .awake)));
    try std.testing.expect(!reclaimBash(run, slot, slot.bash.delivery.closed.reclaim_at));
    state.target.?.address = original;
    const stalled = try listener.accept(io);
    stalled.close(io);
    while (!sibling.advance()) sibling.awaitForTesting();
    try std.testing.expect((try sibling.completion().action.result).kept);
    try std.testing.expect(!db.redoPending() and !db.isFenced());
    try std.testing.expect(!lifecycle.launchAllowed());
    try std.testing.expectError(error.HostDispatchSuppressed, lifecycle.tryLaunch());
    const cause = lifecycle.retainedCause() orelse return error.MissingCleanupFence;
    try std.testing.expectEqualStrings("Bash resource reclamation", cause.phase.slice());
    slot.bash.execution.stdout_capture.cleanup_fault = .none;
    try std.testing.expect(reclaimBash(run, slot, slot.bash.delivery.closed.reclaim_at));
    try std.testing.expect(!lifecycle.launchAllowed());
    try std.testing.expectEqual(0, fixture.execution.custody.occupied());
}

test "lane group releases and accounts for a proved model before a replayed Action fences" {
    if (store_module.compiled_lanes < 2) return error.SkipZigTest;
    const testing = store_module.testing;
    const io = std.testing.io;
    const mapped = try pages.Mapped(PendingOverflowFixture).map();
    defer mapped.unmap();
    const fixture = mapped.value;
    fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
    try fixture.initForBurst(true);
    defer fixture.deinit();
    const work = fixture.work.value;
    defer work.closeLanes(io);
    const db = &fixture.storage;
    const run = &fixture.run;
    const session = try testing.configureTestSessionHomedOn(db, 0, store_module.compiled_lanes, "suffix");
    const action = try testing.hostSchedule.admitBash(db, &fixture.tmp, session.slice(), "suffix");
    var owner = try fixture.admit(0, "prefix", false);
    try owner.model.set("gpt-6.1-sol");
    const body = comptime settleBody("proved answer", "prefix-answer");
    const peer = try http.testing.Peer.start(std.testing.allocator, .{ .on_request = struct {
        fn received(peer: *http.testing.Peer, stream: *http.testing.Peer.Stream) void {
            peer.respondHeaders(stream, 200, body, &.{.{ .name = "content-type", .value = "text/event-stream" }});
        }
    }.received });
    defer peer.stop();
    var credentials: provider.Credentials = .{ .allocator = std.testing.allocator, .io = io };
    defer credentials.deinit();
    var reactor: provider.Reactor = undefined;
    try reactor.initForTesting(std.testing.allocator, io, .{ .credentials = &credentials, .endpoints = provider.builtInEndpoints(.{ .codex = peer.url(), .openai = null, .chatgpt = null }), .capacity = 2, .inactivity_seconds = 5, .scratch_path = fixture.path(), .budget = fixture.budget() });
    defer reactor.deinit();
    try prepareSettleRequest(fixture, &reactor, 0, owner, "{}", body.len);
    reactor.launch(&run.slots.at(0).provider.transfer);
    try waitForAnswers(peer, &reactor, 1);

    work.lane0.idle();
    var wake = try DispatchWake.init();
    defer wake.deinit();
    const homes = try std.testing.allocator.alloc(Home, 1);
    const home = &homes[0];
    home.* = .{ .link = .{ .unit = .{ .lane = &db.lanes()[0] } }, .scratch = &work.lane0 };
    const unit = &home.link.unit;
    unit.attach(wake.sender());
    run.homes = &.{&home.link};
    run.lane_count = store_module.compiled_lanes;
    var native: NativeTurn = .{ .run = run, .workspace = work, .reactor = &reactor, .hosted = undefined, .measurement = undefined, .attempts = undefined };
    defer drainHomes(&native, homes);
    const Delay = @TypeOf(unit.closing.delay);
    Delay.watch(@TypeOf(unit.closing));
    defer _ = Delay.stop();
    try std.testing.expect(try native.collectCompletions());
    try stageGroupBash(fixture, home, action, "suffix", "true");
    for (0..2) |_| {
        try std.testing.expect(try home.complete(&native));
        while (unit.phase == .running) {
            unit.awaitForTesting();
            try std.testing.expect(!unit.advanceGrouped(true));
        }
        try std.testing.expect(unit.held());
    }
    const codex = provider_route.nameOf(.codex);
    const usage = run.shared.usage;
    usage.begin(codex, 4);
    home.loans[0].model.?.routed = .{ .provider = codex, .turn_id = 9, .epoch = 4 };
    usage.noteModelOutcome(codex, owner.model.slice(), 4, .refused);
    try std.testing.expect(usage.modelRefused(codex, owner.model.slice()));
    const before = fixture.host.scratch_used.load(.acquire);
    const original = unit.retained.ticket.?;
    testing.engineOf(unit.lane).mysql.state.testing_drop = .before_commit;
    while (run.slots.at(0).* != .free) {
        try std.testing.expect(!unit.idle());
        unit.awaitForTesting();
        var sweep: independent.Sweep = .{};
        try home.advanceUnit(&native, &sweep);
    }
    try std.testing.expect(!unit.idle());
    try std.testing.expect(db.ticketState(original) == .redone);
    try std.testing.expect(!usage.modelRefused(codex, owner.model.slice()));
    try std.testing.expect(fixture.host.scratch_used.load(.acquire) < before);
    try std.testing.expectEqual(1, fixture.execution.custody.occupied());
    try std.testing.expectEqual(1, fixture.retention.occupied());

    testing.engineOf(unit.lane).mysql.state.testing_drop = .before_commit;
    testing.engineOf(unit.lane).mysql.state.epoch += 1;
    while (!unit.idle()) {
        unit.awaitForTesting();
        var sweep: independent.Sweep = .{};
        home.advanceUnit(&native, &sweep) catch |err| {
            try std.testing.expect(err == error.StoreFenced);
            break;
        };
    } else return error.ExpectedActionFence;
    try std.testing.expect(unit.idle() and db.isFenced());
    try testing.hostSchedule.expectAnswer(db, owner.binding.operation_id, "proved answer");
    try std.testing.expectEqual(@as(u64, 0), try testing.queryU64(db, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='succeeded'", .{action.action_id}));
    try std.testing.expect(reclaimBash(run, run.slots.at(1), .now(io, .awake)));
    try std.testing.expectEqual(0, fixture.retention.occupied());
    try std.testing.expectEqual(0, fixture.execution.custody.occupied());
    try std.testing.expectEqual(0, fixture.host.scratch_used.load(.acquire));
}

test "lane group saves unseen Bash instructions and keeps spills according to its own proof" {
    if (store_module.compiled_lanes < 2) return error.SkipZigTest;
    const testing = store_module.testing;
    const io = std.testing.io;
    const Clock = struct {
        threadlocal var ms: i96 = 0;
        fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            return .fromNanoseconds(ms * std.time.ns_per_ms);
        }
    };
    var vtable = io.vtable.*;
    vtable.now = Clock.now;
    var file_io = io;
    file_io.vtable = &vtable;
    const Case = enum { saved, sibling_lost, own_loss, replayed };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("grouped Bash {s}\n", .{@tagName(case)});
        const mapped = try pages.Mapped(PendingOverflowFixture).map();
        defer mapped.unmap();
        const fixture = mapped.value;
        fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
        try fixture.initForBurst(true);
        defer fixture.deinit();
        const db = &fixture.storage;
        const tmp = &fixture.tmp;
        try tmp.dir.createDir(io, ".git", .fromMode(0o700));
        try tmp.dir.createDir(io, "sub", .fromMode(0o700));
        try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "changed" });
        try tmp.dir.writeFile(io, .{ .sub_path = "sub/AGENTS.md", .data = "unseen" });
        const one = try testing.configureTestSessionHomedOn(db, 0, store_module.compiled_lanes, "first");
        const two = try testing.configureTestSessionHomedOn(db, 0, store_module.compiled_lanes, "second");
        const peer = try testing.configureTestSessionHomedOn(db, 1, store_module.compiled_lanes, "other");
        const first = try testing.hostSchedule.admitBash(db, tmp, one.slice(), "first");
        const second = try testing.hostSchedule.admitBash(db, tmp, two.slice(), "second");
        const other = try testing.hostSchedule.admitBash(db, tmp, peer.slice(), "other");
        var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer memory.deinit();
        const arena = memory.allocator();
        var seen: [14]store_module.AgentsMdCandidate = undefined;
        seen[0] = .{ .directory = fixture.path(), .text = "previous" };
        var line: std.Io.Writer.Allocating = .init(arena);
        try line.writer.writeAll("cat");
        const large = try arena.alloc(u8, agents_md.max_file_bytes);
        @memset(large, 'x');
        for (seen[1..], 0..) |*file, i| {
            const name = try std.fmt.allocPrint(arena, "seen{d}", .{i});
            try tmp.dir.createDir(io, name, .fromMode(0o700));
            try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ name, agents_md.file_name }), .data = large });
            file.* = .{ .directory = try std.fs.path.join(arena, &.{ fixture.path(), name }), .text = "previous" };
            try line.writer.print(" {s}/AGENTS.md", .{name});
        }
        try line.writer.writeAll(" sub/AGENTS.md");
        for ([_][]const u8{ "alpha", "beta" }) |name| {
            try tmp.dir.createDir(io, name, .fromMode(0o700));
            try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ name, agents_md.file_name }), .data = name });
            try line.writer.print(" {s}/AGENTS.md", .{name});
        }
        try testing.submitTestMessageBound(db, tmp, "seen", "seen", two.slice(), "meanwhile", .{ .agents_md = &seen });
        var places: bash_paths.Places = .{};
        places.scan(line.written(), fixture.path(), null);
        const named = try bash_paths.Named.keep(arena, &places);
        var paths: [bash_paths.max_paths][]const u8 = undefined;
        const single = (try agents_md.unshown(arena, file_io, db, two.slice(), named.list(&paths), agents_md.bashLimits(file_io))).?;
        try std.testing.expectEqual(3, single.len);
        const home = try std.testing.allocator.create(Home);
        defer std.testing.allocator.destroy(home);
        home.* = .{ .link = .{ .unit = .{ .lane = &db.lanes()[0] } }, .scratch = &fixture.work.value.lane0 };
        const unit = &home.link.unit;
        var sibling: store_module.LaneUnit = .{ .lane = &db.lanes()[1] };
        var wake = try DispatchWake.init();
        defer wake.deinit();
        unit.attach(wake.sender());
        sibling.attach(wake.sender());
        fixture.run.homes = &.{&home.link};
        defer {
            sibling.stop();
            unit.stop();
            sibling.detach();
            unit.detach();
            fixture.run.homes = &.{};
        }
        var native: NativeTurn = .{ .run = &fixture.run, .workspace = fixture.work.value, .reactor = null, .hosted = undefined, .measurement = undefined, .attempts = undefined };
        const Delay = @TypeOf(unit.closing.delay);
        Delay.watch(@TypeOf(unit.closing));
        defer _ = Delay.stop();
        try stageGroupBash(fixture, home, first, "first", "cat sub/AGENTS.md");
        try stageGroupBash(fixture, home, second, "second", line.written());
        for (0..2) |_| {
            fixture.run.shared.io = file_io;
            defer fixture.run.shared.io = io;
            try std.testing.expect(try home.complete(&native));
            while (unit.phase == .running) {
                unit.awaitForTesting();
                Clock.ms += 200;
                try std.testing.expect(!unit.advanceGrouped(true));
            }
            try std.testing.expect(unit.held());
        }
        const reached = unit.retained.members()[1].action.input.reached.?;
        try tmp.dir.writeFile(io, .{ .sub_path = "sub/AGENTS.md", .data = "edited after settlement" });
        const ticket = unit.retained.ticket.?;
        if (case == .own_loss or case == .replayed) testing.engineOf(unit.lane).mysql.state.testing_drop = .before_commit;
        if (case == .own_loss) testing.engineOf(unit.lane).mysql.state.epoch += 1;
        try std.testing.expect(!unit.advance());
        try std.testing.expectEqual(2, fixture.retention.occupied());
        try std.testing.expectEqual(2, fixture.execution.custody.occupied());
        if (case == .sibling_lost) {
            testing.engineOf(sibling.lane).mysql.state.testing_drop = .before_commit;
            testing.engineOf(sibling.lane).mysql.state.epoch += 1;
            try sibling.settleAction(.{ .binding = other, .code = .succeeded, .result = .{ .value = .{ .text = "lost" } }, .faults = .{} }, false);
            while (!sibling.advance()) sibling.awaitForTesting();
            try std.testing.expect(sibling.lost() and db.isFenced());
        }
        while (!unit.advance()) unit.awaitForTesting();
        const frozen = try reached.files();
        try std.testing.expectEqual(single.len, frozen.len);
        for (single, frozen) |expected, actual| {
            try std.testing.expectEqualStrings(expected.directory, actual.directory);
            try std.testing.expectEqualStrings(expected.text, actual.text);
        }
        const child = try std.fs.path.join(std.testing.allocator, &.{ fixture.path(), "sub" });
        defer std.testing.allocator.free(child);
        const rendered = try agents_md.render(std.testing.allocator, .{ .path = "sub/AGENTS.md", .directory = child, .text = .{ .bytes = "unseen" } });
        defer std.testing.allocator.free(rendered);
        const digest = protocol.contentDigest(rendered);
        const saved = case != .own_loss;
        try std.testing.expectEqual(saved and case != .replayed, db.ticketState(ticket) == .durable);
        if (case == .replayed) {
            try std.testing.expect(db.ticketState(ticket) == .redone);
            try std.testing.expect(db.ticketState(unit.retained.ticket.?) == .durable);
        }
        if (!saved) {
            var copy = std.testing.tmpDir(.{});
            defer copy.cleanup();
            const reopened = try std.testing.allocator.create(store_module.Store);
            defer std.testing.allocator.destroy(reopened);
            try testing.StoreFork.openCurrent(&.{ .engine = .mysql }, db, tmp, reopened, &copy);
            defer reopened.close() catch unreachable;
            var replay: store_module.LaneUnit = .{ .lane = &reopened.lanes()[0] };
            replay.attach(wake.sender());
            defer replay.detach();
            defer replay.stop();
            try replay.settleAction(unit.retained.members()[1].action.input, false);
            while (!replay.advance()) replay.awaitForTesting();
            try std.testing.expect((try replay.completion().action.result).kept);
            try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(reopened, "SELECT count(*) FROM context_capture c JOIN content b ON b.content_id=c.content_id WHERE c.session_ref=?1 AND c.directory=?2 AND b.digest=?3", .{ two.slice(), child, testing.Blob{ .bytes = &digest } }));
        }
        if (saved) {
            try home.finish(&native, db.isFenced());
        } else try std.testing.expectError(error.StoreFenced, home.finish(&native, true));
        try std.testing.expectEqual(case == .own_loss or case == .sibling_lost, db.isFenced());
        try std.testing.expectEqual(case == .sibling_lost, unit.settlement == .committed_but_fenced);
        for ([_][]const u8{ "first.out", "second.out" }, 0..) |path, i| {
            try std.testing.expect(reclaimBash(&fixture.run, fixture.run.slots.at(i), .now(io, .awake)));
            if (saved) {
                const stat = try tmp.dir.statFile(io, path, .{});
                try std.testing.expectEqual(24_000, stat.size);
            } else try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, path, .{}));
        }
        try std.testing.expectEqual(0, fixture.execution.custody.occupied());
        try std.testing.expectEqual(if (saved) @as(usize, 2) else 0, fixture.retention.occupied());
        try std.testing.expectEqual(@as(u64, @intFromBool(saved)), try testing.queryU64(db, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='succeeded'", .{second.action_id}));
        try std.testing.expectEqual(@as(u64, seen.len) + (if (saved) single.len else 0), try testing.queryU64(db, "SELECT count(*) FROM context_capture WHERE session_ref=?1 AND kind='agents_md'", .{two.slice()}));
        try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(db, "SELECT count(*) FROM context_capture WHERE session_ref=?1 AND directory=?2", .{ two.slice(), fixture.path() }));
        try std.testing.expectEqual(@as(u64, @intFromBool(saved)), try testing.queryU64(db, "SELECT count(*) FROM context_capture c JOIN content b ON b.content_id=c.content_id WHERE c.session_ref=?1 AND c.directory=?2 AND b.digest=?3", .{ two.slice(), child, testing.Blob{ .bytes = &digest } }));
        fixture.retention.cleanupAll();
        try std.testing.expectEqual(0, fixture.host.scratch_used.load(.acquire));
    }
}

test "provider pause follows arrival order across independent homes and service order on a single lane" {
    const mapped = try pages.Mapped(PendingOverflowFixture).map();
    defer mapped.unmap();
    const fixture = mapped.value;
    fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
    try fixture.init();
    defer fixture.deinit();
    const run = &fixture.run;
    const pauses = fixture.storage.connectionPauses();
    const limited = execution.transferDecision(.{ .transport_finished = .{ .disposition = .temporary_http, .http_status = 429, .retry_after_ms = 60000 } }, .ordinary, .{ .ms = 60000 });
    const success: execution.TransferDecision = .interpret_output;
    var home: LaneLink = .{ .unit = .{ .lane = &fixture.storage.lanes()[0] } };
    for ([_]bool{ false, true }) |independent_dispatch| {
        if (independent_dispatch) run.homes = &.{&home};
        defer run.homes = &.{};
        for ([_]bool{ false, true }) |success_last| {
            fixture.storage.changePauses(.{ .lift = "codex" });
            const earlier = if (success_last) limited else success;
            const later = if (success_last) success else limited;
            observePause(run, .arrival, "codex", earlier);
            observePause(run, .arrival, "codex", later);
            try std.testing.expectEqual(independent_dispatch and !success_last, pauses.holds("codex"));
            observePause(run, .service, "codex", later);
            observePause(run, .service, "codex", earlier);
            try std.testing.expectEqual(independent_dispatch != success_last, pauses.holds("codex"));
        }
    }
}

const HostSchedule = struct {
    const mysql = store_module.testing.hostSchedule;
    const replies = @import("server_replies.zig");
    const reply_wire = @import("server_reply.zig");
    const Scenario = enum { cohort, limited, damage, saved, rejected, damaged_answer, failed, direct, declined, shutdown, queued_failure };
    const Stall = enum { admission, arguments, commit, page };
    const PageStage = @FieldType(@FieldType(model_adapter.Preparation, "state"), "stage");
    const markers = [_][]const u8{ "lane-question-one", "lane-question-two", "lane-question-three", "lane-question-four" };
    const Session = struct {
        id: change_ring.Id,
        binding: ?store_module.AttemptBinding = null,
        page_stages: std.EnumSet(PageStage) = .empty,
        began: bool = false,
        requests: usize = 0,
        proof: ?store_module.Ticket = null,
        settled: bool = false,
    };

    scenario: Scenario = .cohort,
    stall: Stall,
    slow: u8,
    storage: *store_module.Store = undefined,
    slow_id: change_ring.Id = undefined,
    fast: u8,
    held: bool = false,
    slow_proof: ?store_module.Ticket = null,
    held_stage: ?PageStage = null,
    admission: ?store_module.Ticket = null,
    message: ?store_module.Ticket = null,
    cohort: [4]Session = undefined,
    sessions: []Session = undefined,
    peer: *http.testing.Peer = undefined,
    deadline: u64 = undefined,
    client: Client = undefined,
    thread: ?std.Thread = null,
    preflight: bool = false,
    loans: [2]store_module.Store.PreflightRead = undefined,
    workspaces: [2]protocol.Bounded(protocol.max_workspace_bytes) = undefined,
    stopping: bool = false,

    const Client = struct {
        service: replies.Replies,
        wake: DispatchWake.Sender,
        request: wire_request.Request,
        done: std.atomic.Value(bool) = .init(false),
        result: anyerror!void = undefined,

        fn serve(self: *Client) void {
            self.result = self.exchange();
            self.done.store(true, .release);
            self.wake.signal();
        }

        fn exchange(self: *Client) !void {
            const io = std.testing.io;
            const allocator = std.testing.allocator;
            var reply: reply_wire.Reply = undefined;
            reply.init(io, allocator, null);
            defer reply.deinit();
            var retained: ?named_scratch.Owner = null;
            var offer = try SessionEnvironments.Offer.init(allocator, 0);
            defer offer.deinit(allocator);
            try self.service.prepare(&reply, .{ .socket = -1, .drop = .none, .instance = null, .needs_instance = false, .number = 1, .accepted_at_ns = 0, .request = &self.request, .environment = &offer, .parts = null, .retained_scratch = &retained });
            const wire = try reply_wire.sentWire(io, allocator, &reply);
            defer allocator.free(wire);
            try std.testing.expect(std.mem.startsWith(u8, wire, "HTTP/1.1 200 "));
            const body = reply_wire.bodyOf(wire);
            try std.testing.expect(std.mem.indexOf(u8, body, "\"status\":\"accepted\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, body, self.request.message.session.slice()) != null);
        }
    };

    fn respondCall(peer: *http.testing.Peer, stream: *http.testing.Peer.Stream, comptime name: []const u8) void {
        const call = "{\"type\":\"function_call\",\"id\":\"item-one\",\"call_id\":\"call-one\",\"name\":\"" ++ name ++ "\",\"arguments\":\"{\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}\"}";
        const body = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ call ++ "}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"call-response\",\"status\":\"completed\",\"output\":[" ++ call ++ "]}}\n\n";
        peer.respondHeaders(stream, 200, body, &.{.{ .name = "content-type", .value = "text/event-stream" }});
    }

    fn respond(peer: *http.testing.Peer, stream: *http.testing.Peer.Stream) void {
        const self: *HostSchedule = @ptrCast(@alignCast(peer.options.context.?));
        inline for (markers, 0..) |text, i| {
            if (std.mem.indexOf(u8, stream.body.items, text) != null) {
                self.sessions[i].requests += 1;
                if (self.scenario == .rejected) {
                    const repeated = "{\"type\":\"message\",\"id\":\"repeated\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}";
                    const body = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ repeated ++ "}\n\ndata: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":" ++ repeated ++ "}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"repeated-response\",\"status\":\"completed\",\"output\":[" ++ repeated ++ "," ++ repeated ++ "]}}\n\n";
                    peer.respondHeaders(stream, 200, body, &.{.{ .name = "content-type", .value = "text/event-stream" }});
                    return;
                }
                if (self.scenario == .direct or self.scenario == .declined or self.scenario == .shutdown or self.scenario == .failed) {
                    if (self.scenario == .declined or self.scenario == .failed) respondCall(peer, stream, "unknown_tool") else respondCall(peer, stream, "bash");
                    return;
                }
                const item = "{\"type\":\"message\",\"id\":\"" ++ text ++ "-answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"" ++ text ++ "\"}]}";
                const body = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ item ++ "}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"" ++ text ++ "-response\",\"status\":\"completed\",\"output\":[" ++ item ++ "]}}\n\n";
                if (self.scenario == .damaged_answer) mysql.deleteRevisions(self.storage, &self.sessions[i].id) catch |err| std.debug.panic("deleting revisions: {s}", .{@errorName(err)});
                peer.respondHeaders(stream, 200, body, &.{ .{ .name = "content-type", .value = "text/event-stream" }, .{ .name = "x-request-id", .value = text ++ "-request" } });
                return;
            }
        }
        peer.respondHeaders(stream, 400, "unexpected Session", &.{});
    }

    fn sessionFor(self: *HostSchedule, binding: store_module.AttemptBinding) !*Session {
        for (self.sessions) |*session| if (std.mem.eql(u8, &session.id, &binding.session)) {
            if (session.binding) |expected| try std.testing.expectEqualDeep(expected, binding);
            return session;
        };
        return error.UnexpectedSession;
    }

    pub fn beforeSweep(self: *HostSchedule, native: *NativeTurn, homes: []Home) !?[]Home {
        if (try self.shouldStop(native, homes)) return null;
        const index = if (self.held) self.fast else self.slow;
        return homes[index..][0..1];
    }

    fn atStall(self: *HostSchedule, unit: *store_module.LaneUnit) bool {
        if (self.scenario == .damage) return unit.phase == .running and unit.work == .failure;
        if (self.stall == .arguments and self.scenario != .cohort) return unit.phase == .running and unit.work == .bash;
        return switch (self.stall) {
            .admission => unit.phase == .running and unit.work == .admission,
            .arguments => unit.phase == .arguments,
            .page => unit.phase == .running and (unit.work == .page or unit.work == .query or unit.work == .seal),
            .commit => unit.phase == .closing and unit.group.started and unit.work == .admission,
        };
    }

    fn observe(self: *HostSchedule, native: *NativeTurn, home: *Home) !void {
        const storage = native.run.shared.store;
        const unit = &home.link.unit;
        for (self.sessions) |*session| if (session.proof) |proof| {
            session.settled = storage.durable(proof);
        };
        if (unit.phase == .preflight) self.preflight = true;
        if (unit.phase == .running) switch (unit.work) {
            .admission => if (self.admission == null) {
                self.admission = unit.lane.pendingTicketForTesting();
            },
            .page, .query, .seal => {
                const round = home.round.?;
                const session = try self.sessionFor(round.owner.binding);
                try std.testing.expect(session.binding != null and storage.durable(self.admission.?));
                try std.testing.expectEqualDeep(round.owner.binding, round.preparation.page.binding);
                try std.testing.expect(round.preparation == &home.scratch.model_preparation);
                try std.testing.expectEqualDeep(round.owner.binding, round.slot.model_preparing.binding);
                session.page_stages.insert(round.preparation.state.stage);
            },
            .model => {
                const session = try self.sessionFor(unit.work.model.t.input.binding);
                try std.testing.expect(session.began and session.requests == 1 and !session.settled);
                session.proof = unit.lane.pendingTicketForTesting();
            },
            .mutation => if (unit.work.mutation == .message and self.message == null) {
                try std.testing.expect(self.preflight);
                self.message = unit.lane.pendingTicketForTesting();
            },
            .failure => return error.UnexpectedHostFailure,
            else => {},
        };
        if (unit.phase == .closing) switch (unit.work) {
            .admission => {
                try std.testing.expectEqual(store_module.TicketState.pending, storage.ticketState(self.admission.?));
                const batch = &unit.work.admission;
                try std.testing.expectEqual(self.sessions.len, try batch.result);
                try std.testing.expectEqual(self.sessions.len, batch.n);
                for (batch.admitted[0..batch.n]) |answer| {
                    const session = try self.sessionFor(answer.permit.binding);
                    try std.testing.expectEqual(session.id, answer.session);
                    session.binding = answer.permit.binding;
                }
                for (self.sessions) |session| try std.testing.expect(session.binding != null);
            },
            .model => try std.testing.expectEqual(store_module.TicketState.pending, storage.ticketState(unit.retained.ticket.?)),
            .mutation => if (unit.work.mutation == .message) {
                try std.testing.expectEqual(store_module.TicketState.pending, storage.ticketState(self.message.?));
                try std.testing.expect(!self.client.done.load(.acquire));
            },
            else => {},
        };
        var walk = native.run.slots.each(.provider);
        while (walk.next()) |slot| {
            const session = try self.sessionFor(slot.provider.owner.binding);
            try std.testing.expect(session.page_stages.count() != 0 and storage.durable(self.admission.?));
            session.began = true;
        }
    }

    fn stop(self: *HostSchedule, native: *NativeTurn) !bool {
        try std.testing.expect(native.run.shared.lifecycle.stopAsked());
        self.stopping = true;
        return true;
    }

    fn offers(self: *HostSchedule, native: *NativeTurn, queued: *Home, direct: *Home) !bool {
        const run = native.run;
        const unit = &direct.link.unit;
        if (self.scenario == .saved or self.scenario == .rejected or self.scenario == .damaged_answer) return self.stop(native);
        const a = queued.link.bash.?.buffer;
        const b = direct.loans[0].model.?.bash_lane;
        try std.testing.expect(a != b);
        var free: [store_module.cohort_max]u8 = undefined;
        try std.testing.expectEqual(free.len - 2, freeBashLanes(run, &native.workspace.bash_lanes, &free).len);
        const draining = self.scenario == .shutdown or self.scenario == .failed;
        if (draining) _ = try self.stop(native);
        while (!unit.advance()) unit.awaitForTesting();
        if (self.scenario == .failed) {
            try std.testing.expectError(error.InjectedOutputImportFailure, direct.finish(native, true));
        } else try direct.finish(native, draining);
        try std.testing.expectEqual(a, queued.link.bash.?.buffer);
        try std.testing.expect(unit.idle());
        const available = freeBashLanes(run, &native.workspace.bash_lanes, &free);
        try std.testing.expect(std.mem.indexOfScalar(u8, available, a) == null);
        try std.testing.expectEqual(self.scenario != .direct, std.mem.indexOfScalar(u8, available, b) != null);
        while (!queued.link.unit.advance()) queued.link.unit.awaitForTesting();
        try queued.finish(native, draining);
        if (!draining) _ = try self.stop(native);
        try std.testing.expect(queued.link.bash == null);
        try std.testing.expectEqual(draining or self.scenario == .declined, std.mem.indexOfScalar(u8, freeBashLanes(run, &native.workspace.bash_lanes, &free), a) != null);
        return true;
    }

    fn shouldStop(self: *HostSchedule, native: *NativeTurn, homes: []Home) !bool {
        if (server_host.nowNs(std.testing.io) >= self.deadline) return error.HostScheduleTimeout;
        const blocked = &homes[self.slow].link.unit;
        const storage = native.run.shared.store;
        if (!self.held) {
            if (self.stall == .commit and blocked.phase == .running and blocked.work == .admission and self.slow_proof == null) self.slow_proof = blocked.lane.pendingTicketForTesting();
            self.held = self.atStall(blocked);
            if (!self.held) return false;
            if (self.stall == .page) self.held_stage = homes[self.slow].round.?.preparation.state.stage;
            if (self.scenario == .damage) {
                const damaged = &homes[self.slow];
                try std.testing.expect(damaged.round == null and oldestLaneModel(native.run, self.slow) == null);
                try std.testing.expect(!damaged.scratch.model_preparation.state.active and !damaged.scratch.model_preparation.page.isActive());
            }
            if (self.scenario == .limited) try std.testing.expectEqual(3, native.run.slots.freeSlots());
            if (self.scenario == .queued_failure) {
                const queued = &homes[self.slow];
                const buffer = queued.link.bash.?.buffer;
                while (!blocked.advance()) blocked.awaitForTesting();
                try std.testing.expectError(error.InjectedAttemptCommitFailure, queued.finish(native, false));
                var free: [store_module.cohort_max]u8 = undefined;
                try std.testing.expect(std.mem.indexOfScalar(u8, freeBashLanes(native.run, &native.workspace.bash_lanes, &free), buffer) != null);
                return self.stop(native);
            }
            if (self.scenario == .declined) blocked.work.bash.input[0].capacity = .fromFree(0, false);
        }
        try std.testing.expect(self.atStall(blocked) and !blocked.lane.available());
        if (self.slow_proof) |proof| try std.testing.expectEqual(store_module.TicketState.pending, storage.ticketState(proof));
        if (self.held_stage) |stage| {
            const round = homes[self.slow].round.?;
            try std.testing.expectEqual(stage, round.preparation.state.stage);
            try std.testing.expect(round.progress == .read and round.preparation.state.active);
            try std.testing.expectEqual(self.slow_id, round.owner.binding.session);
            try std.testing.expectEqualDeep(round.owner.binding, round.preparation.page.binding);
        }
        const fast = &homes[self.fast];
        if (self.stopping) {
            if (fast.link.unit.phase != .preflight) return false;
            for (&self.loans) |*read| try std.testing.expect(!read.loan.done.isSet());
            try std.testing.expect(native.run.shared.lifecycle.stopAsked());
            return true;
        }
        try self.observe(native, fast);
        if (self.stall == .arguments and self.scenario != .cohort and fast.link.unit.phase == .running and fast.link.unit.work == .model) {
            return self.offers(native, &homes[self.slow], fast);
        }
        const reactor = native.reactor.?;
        try reactor.client.drive(reactor);
        try self.peer.pump();
        try reactor.client.drive(reactor);
        for (self.sessions) |session| if (!session.settled) return false;
        if (self.scenario != .cohort) {
            try self.checkAnswers(storage);
            return self.stop(native);
        }
        if (self.thread == null) {
            try self.checkAnswers(storage);
            native.run.shared.lifecycle.setTurnsPaused(true);
            self.thread = try std.Thread.spawn(.{}, Client.serve, .{&self.client});
            return false;
        }
        if (!self.client.done.load(.acquire)) return false;
        try self.client.result;
        try std.testing.expect(self.message != null and storage.durable(self.message.?));
        for (&self.loans, &self.workspaces, self.sessions[0..2]) |*read, *workspace, *session| {
            read.* = .{ .key = "during-shutdown", .session = &session.id, .row = .{ .workspace = workspace } };
            try std.testing.expect(try fast.link.unit.lane.enqueue(&read.loan, &session.id, .fixture));
        }
        self.stopping = true;
        return false;
    }

    fn check(self: *HostSchedule, storage: *store_module.Store) !void {
        try std.testing.expectEqual(self.scenario == .failed or self.scenario == .queued_failure, storage.isFenced());
        if (self.scenario != .cohort) {
            if (self.scenario == .damage) try mysql.expectResolution(storage, &self.slow_id, "session_damaged");
            if (self.scenario == .rejected) try mysql.expectResolution(storage, &self.sessions[0].id, "contradictory_provider_output");
            if (self.scenario == .damaged_answer) {
                try mysql.expectResolution(storage, &self.sessions[0].id, "session_damaged");
                try mysql.expectRequest(storage, &self.sessions[0].id, markers[0] ++ "-request");
            }
            if (self.scenario == .saved) try mysql.expectAnswer(storage, self.sessions[0].binding.?.operation_id, markers[0]);
            return;
        }
        if (self.stall == .commit) try std.testing.expect(storage.durable(self.slow_proof.?));
        for (&self.loans) |*read| try std.testing.expect(read.loan.done.isSet());
        try self.loans[0].loan.result;
        try std.testing.expect(self.loans[0].found.get());
        try std.testing.expectError(error.MultiLaneDispatchUnavailable, self.loans[1].loan.result);
    }

    fn checkAnswers(self: *HostSchedule, storage: *store_module.Store) !void {
        for (self.sessions, markers[0..self.sessions.len]) |session, text| {
            try std.testing.expect(session.page_stages.count() != 0 and session.began and session.settled);
            if (self.stall == .page) try std.testing.expect(session.page_stages.count() > 1);
            try std.testing.expectEqual(1, session.requests);
            try mysql.expectAnswer(storage, session.binding.?.operation_id, text);
        }
    }

    fn configure(storage: *store_module.Store, root: []const u8, lane: u8, label: []const u8) !change_ring.Id {
        const testing = store_module.testing;
        for (0..testing.homeDraws(store_module.compiled_lanes)) |i| {
            var key: [64]u8 = undefined;
            var command = try testing.completeConfiguration(try std.fmt.bufPrint(&key, "{s}-{d}", .{ label, i }), "", root, "model-a");
            const result = try storage.configure(&command, .{});
            try std.testing.expect(result == .accepted);
            const id = result.accepted.session.slice()[0..change_ring.id_bytes].*;
            if (store_slice.home(&id, store_module.compiled_lanes) == lane) return id;
        }
        return error.MissingHomedSession;
    }

    fn exercise(self: *HostSchedule) !void {
        self.sessions = self.cohort[0..if (self.scenario == .cohort) @as(usize, 4) else 1];
        const io = std.testing.io;
        const allocator = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const marker = try tmp.dir.createFile(io, ".git", .{});
        marker.close(io);
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
        var storage: store_module.Store = undefined;
        try mysql.open(&storage, &tmp);
        defer mysql.close(&storage);
        try std.testing.expectEqual(store_module.compiled_lanes, storage.lanes().len);
        self.storage = &storage;
        self.slow_id = try configure(&storage, root, self.slow, "blocked");
        if (self.stall == .arguments) {
            try mysql.queueBash(&storage, &tmp, &self.slow_id, "blocked-bash");
        } else {
            try store_module.testing.submitTestMessage(&storage, &tmp, "blocked-message", "blocked-message", &self.slow_id, "wait");
        }
        if (self.scenario == .damage) try mysql.damageMessage(&storage, "wait");
        for (self.sessions, markers[0..self.sessions.len]) |*session, text| {
            session.* = .{ .id = try configure(&storage, root, self.fast, text) };
            try store_module.testing.submitTestMessage(&storage, &tmp, text, text, &session.id, text);
        }
        self.peer = try http.testing.Peer.start(allocator, .{ .context = self, .on_request = respond });
        defer self.peer.stop();
        var served: providers.Providers = .{};
        try served.table.set(provider_route.nameOf(.codex), .{ .formats = .one(.{ .url = self.peer.url(), .codec = .@"openai-responses/2", .web_search = true }), .credential = .none });
        var lease: platform.StoreLease = .{ .io = io, .paths = .{}, .store_dir = tmp.dir, .lock_file = null };
        try lease.paths.scratch.set(root);
        try lease.paths.store_identity.set(root);
        var host: Fixture = .{ .io = io, .allocator = allocator, .lease = &lease, .store = &storage, .instance = @splat(1), .providers = &served, .model_lists = .init(io, allocator, &served) };
        defer host.model_lists.deinit();
        var parts: TestParts = undefined;
        parts.attach(&host, &lease);
        if (self.scenario == .failed) host.probes.arm(.response_import);
        if (self.scenario == .queued_failure) host.probes.arm(.attempt_before_commit);
        host.lifecycle.dispatch_wake = try DispatchWake.init();
        defer host.lifecycle.dispatch_wake.deinit();
        var registration: store_module.Store.DispatchRegistration = undefined;
        storage.attachDispatch(&registration, storage.lanes(), host.lifecycle.dispatchSender());
        defer storage.detachDispatch(&registration);
        const budget: ScratchBudget = .{ .used = &host.scratch_used, .limit = 32 * 1024 * 1024 };
        var entries: [8]output_retention.Entry = @splat(.{});
        var retention = output_retention.Queue.initialize(io, root, budget, &entries);
        defer retention.cleanupAll();
        host.retention = &retention;
        var records: [8]execution.CustodyRecord = @splat(.{});
        var owner: execution_owner.Execution = undefined;
        const capacity: usize = if (self.scenario == .cohort) 8 else 4;
        owner.init(records[0..capacity], null, host.lifecycle, &host.scratch_used, null);
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &owner, .slots = .{ .pool = &owner.custody }, .lane_count = store_module.compiled_lanes, .scratch_budget = budget, .credentials = .{ .allocator = allocator, .io = io } };
        defer run.credentials.deinit();
        try reserveCallTables(&run);
        defer releaseCallTables(&run);
        try run.turn_states.init(served.table.names[0..served.table.len], run.shared.usage, run.slots.capacity());
        defer run.turn_states.deinit();
        const mapped = try pages.Mapped(Workspace).map();
        defer mapped.unmap();
        const workspace = mapped.value;
        workspace.lane_files = @splat(.{});
        defer workspace.closeLanes(io);
        defer workspace.extra.unmapAll();
        defer workspace.bash_lanes.releaseAll();
        const file = try tmp.dir.createFile(io, "client", .{ .read = true });
        try file.writeStreamingAll(io, "follow up");
        try file.sync(io);
        self.client = .{
            .wake = host.lifecycle.dispatchSender(),
            .service = replies.Replies.init(replies.testing_parts.sharedOf(&host), replies.testing_parts.factsOf(&host), &owner),
            .request = .{ .message = try store_module.testing.completeMessage("client-follow-up", &self.sessions[0].id, file, "follow up") },
        };
        defer self.client.request.message.removeTemporaryContent(io) catch unreachable;
        try self.client.request.message.store.set(root);
        var reactor: provider.Reactor = undefined;
        try reactor.initForTesting(allocator, io, .{ .credentials = &run.credentials, .endpoints = provider.builtInEndpoints(.{ .codex = self.peer.url(), .openai = null, .chatgpt = null }), .capacity = capacity, .inactivity_seconds = 5, .scratch_path = root, .budget = budget });
        defer reactor.deinit();
        var measurement: lifecycle_measurement.Measurement = .{};
        var hosted: HostedActions = .{};
        var native: NativeTurn = .{ .run = &run, .workspace = workspace, .reactor = &reactor, .measurement = &measurement, .hosted = &hosted, .attempts = owner.attempts(&storage, host.probes, null) };
        {
            defer shutdownExecution(&run, workspace);
            defer if (self.thread) |thread| thread.join();
            self.deadline = server_host.nowNs(io) + 15 * std.time.ns_per_s;
            try serveHomes(&native, storage.lanes(), self);
            try std.testing.expect(self.held and self.stopping);
        }
        var buffers: [store_module.cohort_max]u8 = undefined;
        try std.testing.expectEqual(buffers.len, freeBashLanes(&run, &workspace.bash_lanes, &buffers).len);
        try std.testing.expectEqual(0, owner.custody.occupied());
        try std.testing.expectEqual(0, run.slots.status().occupied);
        try std.testing.expect(host.lifecycle.endsAsAsked());
        try self.check(&storage);
    }
};

test "independent lane Host admits four Sessions, reads history, launches, settles and answers before shutdown" {
    const count = store_module.compiled_lanes;
    if (count < 2 or store_module.cohort_max < 4) return error.SkipZigTest;
    for (std.enums.values(HostSchedule.Stall)) |stall| {
        for ([_]u8{ 0, count - 1 }) |slow| {
            const mapped = try pages.Mapped(HostSchedule).map();
            defer mapped.unmap();
            mapped.value.* = .{ .stall = stall, .slow = slow, .fast = count - 1 - slow };
            errdefer std.debug.print("Host schedule lanes={d} slow={d} stall={s} held={} preflight={} stopping={}\n", .{ count, slow, @tagName(stall), mapped.value.held, mapped.value.preflight, mapped.value.stopping });
            try mapped.value.exercise();
        }
    }
}

fn exerciseHostScenario(scenario: HostSchedule.Scenario, stall: HostSchedule.Stall) !void {
    if (store_module.compiled_lanes < 2 or store_module.cohort_max < 4) return error.SkipZigTest;
    const mapped = try pages.Mapped(HostSchedule).map();
    defer mapped.unmap();
    mapped.value.* = .{ .scenario = scenario, .stall = stall, .slow = 0, .fast = store_module.compiled_lanes - 1 };
    errdefer std.debug.print("Host scenario {s} stall {s} held={}\n", .{ @tagName(scenario), @tagName(stall), mapped.value.held });
    try mapped.value.exercise();
}

test "independent lane Host returns spare admission slots before admission or COMMIT completes" {
    try exerciseHostScenario(.limited, .admission);
    try exerciseHostScenario(.limited, .commit);
}

test "independent lane Host settles damaged history while its sibling launches and saves" {
    try exerciseHostScenario(.damage, .admission);
}

test "independent lane Host drains saved, rejected and failed model settlements" {
    try exerciseHostScenario(.saved, .arguments);
    try exerciseHostScenario(.rejected, .arguments);
    try exerciseHostScenario(.damaged_answer, .arguments);
    try exerciseHostScenario(.failed, .arguments);
}

test "independent Bash frees buffers as individual owners depart" {
    try exerciseHostScenario(.direct, .arguments);
    try exerciseHostScenario(.declined, .arguments);
    try exerciseHostScenario(.shutdown, .arguments);
    try exerciseHostScenario(.queued_failure, .arguments);
}

test "independent Bash buffers follow queued and direct owners through declines, failure and drain" {
    const memory = try pages.Mapped(BashLaneMemory).map();
    defer memory.unmap();
    const lanes = memory.value;
    defer lanes.releaseAll();
    try std.testing.expect(lanes.reserve(1));
    var links = [_]LaneLink{ .{ .unit = .{ .lane = undefined } }, .{ .unit = .{ .lane = undefined, .phase = .held } } };
    var entries: [1]Slots.Entry = undefined;
    var run: Run = .{ .shared = undefined, .settings = .{}, .execution = undefined, .homes = &.{ &links[0], &links[1] }, .slots = .{ .pool = undefined, .table = Slots.testSlots(&entries, &.{}) } };
    var free: [store_module.cohort_max]u8 = undefined;
    const token: execution.CustodyToken = .{ .index = 0, .generation = 1 };
    links[0].bash = .{ .token = token, .buffer = 0 };
    const group = &links[1].unit.retained;
    group.reserve(.{ .model = .{ .input = undefined } });
    const direct = &group.entries[0].model.input;
    const offer: @TypeOf(direct.bash) = .{ .out = &lanes.at(1).input, .capacity = .fromFree(2, true), .timeout_ms = 30_000 };
    direct.bash = offer;
    run.slots.table.set(run.slots.at(0), .{ .bash_preparing = .{ .attempt = undefined, .lane = 2, .stage = .preparing } });
    try std.testing.expectEqual(store_module.cohort_max - 3, freeBashLanes(&run, lanes, &free).len);
    try std.testing.expectEqual(3, free[0]);
    direct.bash = null;
    try std.testing.expectEqual(1, freeBashLanes(&run, lanes, &free)[0]);
    direct.bash = offer;
    links[1].unit.phase = .idle;
    try std.testing.expectEqual(1, freeBashLanes(&run, lanes, &free)[0]);
    links[0].bash = null;
    run.slots.table.set(run.slots.at(0), .free);
    try std.testing.expectEqual(store_module.cohort_max, freeBashLanes(&run, lanes, &free).len);
}

test "Home core continuation keeps captured inputs through settlement" {
    try coreContinuation(.normal, &.{ .engine = .sqlite });
}

test "Home core continuation on MySQL keeps one result across retries and remote transcript waits" {
    for ([_]bool{ false, true }) |rerun| try mysqlCoreContinuation(.normal, rerun);
}

test "recovery merge returns parked transcript loans after loss and drains a lost borrower before shutdown" {
    if (store_module.compiled_lanes < 2) return error.SkipZigTest;
    try mysqlCoreContinuation(.retry, false);
    try mysqlCoreContinuation(.shutdown, false);
}

const TranscriptLoss = enum { normal, retry, shutdown };

fn mysqlCoreContinuation(loss: TranscriptLoss, rerun: bool) !void {
    coreContinuation(loss, &.{ .engine = .mysql, .rerun = rerun }) catch |err| return if (err == error.MysqlRequired) error.SkipZigTest else err;
}

fn coreContinuation(loss: TranscriptLoss, engine: *const store_module.testing.Case) !void {
    const testing = store_module.testing;
    const io = std.testing.io;
    const Case = struct { name: []const u8, args: []const u8 = "", peer: enum { none, intact, damaged } = .none, expected: []const u8 = "succeeded", mysql: ?[]const u8 = null };
    for ([_]Case{
        .{ .name = "skill", .args = "{\"operation\":\"invoke\",\"name\":\"demo\"}" },
        .{ .name = "skill", .args = "{\"operation\":\"reload\"}" },
        .{ .name = "skill", .args = "{\"operation\":\"invoke\",\"name\":\"absent\"}", .expected = "failed" },
        .{ .name = "find_tools", .args = "{\"words\":\"alpha\"}" },
        .{ .name = "list_models", .args = "{}" },
        .{ .name = "search_sessions", .args = "{\"query\":\"work\"}" },
        .{ .name = "search_sessions", .args = "{}", .expected = "failed" },
        .{ .name = "search_sessions", .args = "{\"query\":\"!!!\"}", .expected = "failed", .mysql = "succeeded" },
        .{ .name = "search_sessions", .args = "{\"cursor\":\"bogus\"}", .expected = "failed", .mysql = "succeeded" },
        .{ .name = "stop_action", .args = "{\"action\":\"99999\"}", .expected = "failed" },
        .{ .name = "read_transcript", .args = "{\"kinds\":[\"received\"],\"limit\":2}" },
        .{ .name = "read_transcript", .args = "{}" },
        .{ .name = "read_transcript", .args = "{\"query\":\"work\"}" },
        .{ .name = "read_transcript", .peer = .intact },
        .{ .name = "read_transcript", .peer = .damaged, .expected = "failed" },
    }) |case| {
        if (loss != .normal and case.peer != .intact) continue;
        errdefer std.debug.print("failed tool {s} {s}\n", .{ case.name, case.args });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store_module.Store = undefined;
        try testing.testingStoreLanes(engine, &storage, &tmp, io);
        defer storage.close() catch unreachable;
        try tmp.dir.createDirPath(io, ".git");
        try @import("skills.zig").fixtureSkill(tmp.dir, ".agents/skills/demo", "demo", "Test skill");
        var workspace: [protocol.max_workspace_bytes]u8 = undefined;
        const path = workspace[0..try tmp.dir.realPath(io, &workspace)];
        var config = try store_module.testingCompleteConfiguration("core-target", "", path, "model-a");
        config.configuration.tools = try .of(&.{case.name});
        var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer memory.deinit();
        const initial = try session_skills.captureInitial(memory.allocator(), std.testing.allocator, io, path, null);
        const session = (try storage.configureWithInitialSkills(&config, null, initial, .{})).accepted.session;
        try testing.submitTestMessage(&storage, &tmp, "task", "task", session.slice(), "work");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        const caller = storage.bindToRef(session.slice());
        const unrelated = if (case.peer != .none and storage.lanes().len > 1) blk: {
            const second = try testing.configureTestSessionHomedOn(&storage, @intCast(caller.index), @intCast(storage.lanes().len), "other");
            var update: @import("wire_request.zig").ConfigureCommand = .{ .session = second };
            try update.key.set("other-tools");
            update.configuration.tools = try .of(&.{"list_models"});
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try testing.submitTestMessage(&storage, &tmp, "other", "other", second.slice(), "time");
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            break :blk next;
        } else null;
        while (try storage.catchUpCorpus()) {}
        const homes = try std.testing.allocator.alloc(Home, 2);
        var drained = false;
        defer if (!drained) std.testing.allocator.free(homes);
        var target: ?*store_module.LaneUnit = null;
        var expected_text: ?[]const u8 = null;
        const args = if (case.peer != .none) blk: {
            const index: u8 = if (storage.lanes().len > 1 and caller.index == 0) 1 else 0;
            const peer = try testing.configureTestSessionHomedOn(&storage, index, @intCast(storage.lanes().len), "peer");
            try testing.submitTestMessageParts(&storage, &tmp, "peer-task", peer.slice(), &.{
                .{ .bytes = "first" }, .{ .bytes = @embedFile("codecs/fixtures/image-input/pixel.png"), .kind = .{ .image = .{} } }, .{ .bytes = "last" },
            });
            const page = try memory.allocator().create(protocol.ActivityFacts);
            try storage.activityPage(&.{ .session = peer, .direction = .backward }, page);
            const display = "first\n[image 1: PNG 1x1, 70 B]\nlast";
            if (case.peer == .damaged) {
                try testing.zeroContent(&storage, "SELECT part_content_id FROM content_part WHERE ordinal=2");
                expected_text = try read_transcript.refusal(memory.allocator(), @import("transcript_read.zig").failure(error.SessionDamaged, true).?);
            } else expected_text = try std.fmt.allocPrint(memory.allocator(), "Entry {d}.0 admission, bytes 0 to {d} of {d}:\n{s}", .{ page.items[0].position, display.len, display.len, display });
            if (storage.lanes().len > 1) {
                const borrower = &homes[1];
                borrower.* = .{ .link = .{ .unit = .{ .lane = storage.bindToRef(peer.slice()) } }, .scratch = undefined };
                target = &borrower.link.unit;
            }
            break :blk try std.fmt.allocPrint(memory.allocator(), "{{\"id\":\"{s}\",\"full\":\"{d}.0\"}}", .{ peer.slice(), page.items[0].position });
        } else case.args;
        const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, args, .{});
        defer std.testing.allocator.free(encoded);
        try store_module.settleCallsForTesting(&storage, &tmp, model, "call", &.{.{
            .item_id = "item",
            .name = case.name,
            .encoded_call_id = "call",
            .decoded_call_id = "call",
            .encoded_arguments = encoded[1 .. encoded.len - 1],
            .decoded_arguments = args,
        }});
        if (unrelated) |next| try store_module.settleCallsForTesting(&storage, &tmp, next, "other-call", &.{.{ .item_id = "time", .name = "list_models", .encoded_call_id = "time", .decoded_call_id = "time", .encoded_arguments = "{}", .decoded_arguments = "{}" }});
        var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
        defer host.model_lists.deinit();
        var parts: TestParts = undefined;
        parts.attach(&host, undefined);
        var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .slots = .{ .pool = undefined } };
        var native: NativeTurn = .{ .run = &dispatch, .reactor = null, .workspace = undefined, .measurement = undefined, .hosted = undefined, .attempts = undefined };
        const home = &homes[0];
        home.* = .{ .link = .{ .unit = .{ .lane = caller } }, .scratch = undefined };
        defer if (!drained) home.clearCore();
        const unit = &home.link.unit;
        {
            if (target) |other| other.attach(parts.lifecycle.dispatchSender());
            defer if (!drained) if (target) |other| {
                other.stop();
                other.detach();
            };
            const multiple_lanes = storage.lanes().len > 1;
            if (multiple_lanes) unit.attach(parts.lifecycle.dispatchSender());
            defer if (multiple_lanes and !drained) {
                unit.stop();
                unit.detach();
            };
            if (multiple_lanes) {
                if (target) |other| try std.testing.expect(try testing.pickHomeTool(other) == null);
                const work = (try testing.pickHomeTool(unit)) orelse return error.MissingCoreCall;
                try std.testing.expectEqual(model.operation_id, work.action.binding.parent_operation_id);
                try home.picked(&native, work);
            } else try std.testing.expect(try unit.submit(.{ .pick_core = .fromFree(1, true) }));
            var other_saved = false;
            while (!unit.idle() or home.core_call != null or caller.ready.parked != null) {
                if (!unit.idle()) {
                    while (!unit.advance()) {}
                    try home.finish(&native, false);
                } else {
                    const other = target.?;
                    const cut = loss != .normal and !other_saved;
                    if (cut) {
                        testing.engineOf(other.lane).mysql.state.testing_drop = .next_pass;
                        try std.testing.expect(other.receive(false));
                        while (other.phase != .reclaiming) {
                            try std.testing.expect(!other.advance());
                            if (other.phase != .reclaiming) other.awaitForTesting();
                        }
                        try std.testing.expect(storage.redoPending() and home.takeParked() == null);
                        if (loss == .shutdown) {
                            drained = true;
                            drainHomes(&native, homes);
                            try std.testing.expect(caller.ready.parked == null and !storage.redoPending());
                            try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE parent_operation_id=?1 AND resolution_code IS NOT NULL", .{model.operation_id}));
                            return;
                        }
                    }
                    if (!other_saved) {
                        const work = (try testing.pickHomeTool(unit)) orelse return error.MissingCoreCall;
                        try std.testing.expectEqual(unrelated.?.operation_id, work.action.binding.parent_operation_id);
                        try home.picked(&native, work);
                        while (!unit.idle()) {
                            while (!unit.advance()) unit.awaitForTesting();
                            try home.finish(&native, false);
                        }
                        try std.testing.expect(home.core_call == null and caller.ready.parked != null);
                        try std.testing.expect(home.takeParked() == null);
                        other_saved = true;
                    }
                    if (!cut) try std.testing.expect(other.receive(false));
                    while (!other.advance()) other.awaitForTesting();
                    try std.testing.expect(other.completion() == .client);
                    try std.testing.expect(try home.start(&native, null));
                }
            }
        }
        try std.testing.expect(home.core_call == null and caller.ready.parked == null);
        if (unrelated) |other| try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE parent_operation_id=?1 AND resolution_code='succeeded'", .{other.operation_id}));
        if (expected_text) |text| {
            const id = try testing.queryU64(&storage, "SELECT resolution_content_id FROM action_operation WHERE resolution_code=?1 AND parent_operation_id=?2", .{ case.expected, model.operation_id });
            const reference = try store_module.testingContentReference(&storage, id);
            try std.testing.expectEqual(protocol.contentDigest(text), reference.digest);
        }
        const expected = if (engine.engine == .mysql) case.mysql orelse case.expected else case.expected;
        try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code=?1 AND parent_operation_id=?2", .{ expected, model.operation_id }));
        if (std.mem.eql(u8, case.name, "search_sessions") and std.mem.eql(u8, expected, "succeeded")) {
            const result = try memory.allocator().create(action_page.Read);
            const action_id = try testing.queryU64(&storage, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1", .{model.operation_id});
            try storage.readAction(&.{ .session = session, .action_id = action_id }, result);
            const page = (try std.json.parseFromSliceLeaky(std.json.Value, memory.allocator(), result.status.resolved.window.text.slice(), .{})).object;
            const searched = engine.engine == .sqlite;
            try std.testing.expectEqualStrings(if (searched) "ready" else "unsupported", page.get("status").?.string);
            try std.testing.expectEqual(searched, page.get("hits").?.array.items.len != 0);
        }
    }
}

test "Home agent tools create and reach sessions through lane loans and mail" {
    try AgentTools.run(&.{ .engine = .sqlite });
}

test "Home agent tools on MySQL create and reach sessions through lane loans and mail" {
    for ([_]bool{ false, true }) |rerun| try onMysql(AgentTools.run, rerun);
}

const AgentTools = struct {
    fn run(engine: *const store_module.testing.Case) !void {
        for (std.enums.values(AgentCase)) |case| {
            errdefer std.debug.print("failed agent case {s}\n", .{@tagName(case)});
            try exerciseAgentTool(engine, case);
        }
    }
};

const AgentCase = enum { message, message_unknown, start, start_lookup, start_refused, drained_birth };

fn exerciseAgentTool(engine: *const store_module.testing.Case, case: AgentCase) !void {
    const testing = store_module.testing;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try testing.testingStoreLanes(engine, &storage, &tmp, io);
    defer storage.close() catch unreachable;
    try tmp.dir.createDirPath(io, ".git");
    var workspace: [protocol.max_workspace_bytes]u8 = undefined;
    const path = workspace[0..try tmp.dir.realPath(io, &workspace)];
    const name: []const u8 = switch (case) {
        .message, .message_unknown => "message_agent",
        else => "start_agent",
    };
    var config = try store_module.testingCompleteConfiguration("parent", "", path, "model-a");
    config.configuration.tools = try .of(&.{name});
    config.configuration.permission_mode.state = .value;
    try config.configuration.permission_mode.value.set("bypass");
    const session = (try storage.configure(&config, .{})).accepted.session;
    try testing.submitTestMessage(&storage, &tmp, "task", "task", session.slice(), "work");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const caller = storage.bindToRef(session.slice());
    const count: u8 = @intCast(storage.lanes().len);
    const peer = try testing.configureTestSessionHomedOn(&storage, @intCast((caller.index + 1) % count), count, "peer");
    var buffer: [256]u8 = undefined;
    const args = switch (case) {
        .message => try std.fmt.bufPrint(&buffer, "{{\"id\":\"{s}\",\"text\":\"hello\"}}", .{peer.slice()}),
        .message_unknown => "{\"id\":\"zzzzz9\",\"text\":\"hello\"}",
        .start, .drained_birth => "{\"task\":\"help\",\"attached\":false}",
        .start_lookup => "{\"task\":\"help\",\"attached\":false,\"spec\":{\"model\":\"model-a\"}}",
        .start_refused => "{\"task\":\"help\",\"attached\":false,\"preset\":\"absent\"}",
    };
    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, args, .{});
    defer std.testing.allocator.free(encoded);
    try store_module.settleCallsForTesting(&storage, &tmp, model, "call", &.{.{
        .item_id = "item",
        .name = name,
        .encoded_call_id = "call",
        .decoded_call_id = "call",
        .encoded_arguments = encoded[1 .. encoded.len - 1],
        .decoded_arguments = args,
    }});
    const sessions_before = try testing.queryU64(&storage, "SELECT count(*) FROM session", .{});
    var served: providers.Providers = .{};
    try served.table.set(provider_route.nameOf(.codex), .{ .formats = .testingResponses("https://example.test/v1/responses"), .credential = .none, .list = .openai });
    var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage, .model_lists = .init(io, std.testing.allocator, &served) };
    defer host.model_lists.deinit();
    if (case == .start_lookup) {
        const listed = provider_route.nameOf(.codex);
        _ = host.model_lists.request(.{ .live = listed });
        host.model_lists.finish(.{ .live = .{ .name = listed, .generation = host.model_lists.startRefresh(listed).?, .body = "{\"data\":[{\"id\":\"model-a\"}]}" } });
    }
    var parts: TestParts = undefined;
    parts.attach(&host, undefined);
    var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .slots = .{ .pool = undefined } };
    var native: NativeTurn = .{ .run = &dispatch, .reactor = null, .workspace = undefined, .measurement = undefined, .hosted = undefined, .attempts = undefined };
    const homes = try std.testing.allocator.alloc(Home, count);
    var drained = false;
    defer if (!drained) std.testing.allocator.free(homes);
    for (homes, storage.lanes()) |*home, *lane| {
        home.* = .{ .link = .{ .unit = .{ .lane = lane } }, .scratch = undefined };
        home.link.unit.attach(parts.lifecycle.dispatchSender());
        home.startMail(&storage, .{});
    }
    defer if (!drained) for (homes) |*home| {
        home.clearCore();
        while (!store_module.MailLoop.drain(home.mail.?)) {}
        home.link.unit.stop();
        home.link.unit.detach();
    };
    const home = &homes[caller.index];
    const work = (try testing.pickHomeTool(&home.link.unit)) orelse return error.MissingCoreCall;
    parts.lifecycle.phase.store(.ending, .release);
    try home.picked(&native, work);
    var rounds: usize = 0;
    var busy = true;
    while (busy) : (rounds += 1) {
        try std.testing.expect(rounds < 1000);
        busy = false;
        for (homes) |*each| {
            const unit = &each.link.unit;
            while (!unit.idle()) {
                while (!unit.advance()) unit.awaitForTesting();
                try each.finish(&native, false);
                busy = true;
            }
            if (case == .drained_birth) {
                if (caller.ready.parked) |node| {
                    const call: *CoreCall = @alignCast(@fieldParentPtr("parked", node));
                    if (call.spawn.?.birth != null) {
                        drained = true;
                        drainHomes(&native, homes);
                        try std.testing.expectEqual(sessions_before, try testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
                        return;
                    }
                }
            } else if (try each.mail.?.advance()) busy = true;
            if (unit.idle() and unit.lane.available() and try each.start(&native, null)) busy = true;
        }
    }
    try std.testing.expect(case != .drained_birth);
    try std.testing.expect(home.core_call == null and caller.ready.parked == null);
    const expected: []const u8 = switch (case) {
        .message, .start, .start_lookup => "succeeded",
        else => "failed",
    };
    try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code=?1 AND parent_operation_id=?2", .{ expected, model.operation_id }));
    const created: u64 = switch (case) {
        .start, .start_lookup => 1,
        else => 0,
    };
    try std.testing.expectEqual(sessions_before + created, try testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
}

fn onMysql(comptime run: anytype, rerun: bool) !void {
    run(&.{ .engine = .mysql, .rerun = rerun }) catch |err| return if (err == error.MysqlRequired) error.SkipZigTest else err;
}
