const provider_facts = @import("provider_diagnostics.zig");
const diagnostics = @import("diagnostic.zig");
const std = @import("std");
const provider_route = @import("provider_route.zig");
const connection = @import("connection.zig");
const connection_names = @import("connection_names.zig");
const listing_slot = @import("listing_slot.zig");
const tool_result = @import("tool_result.zig");
const server_mcp = @import("server_mcp.zig");
const server_timer = @import("server_timer.zig");
const server_github_pr_watch = @import("server_github_pr_watch.zig");
const server_mcp_relist = @import("server_mcp_relist.zig");
const server_mcp_settings = @import("server_mcp_settings.zig");
const tool_record = @import("tool_record.zig");
const server_read_image = @import("server_read_image.zig");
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
const admission_rule = @import("admission_rule.zig");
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
const agents_md = @import("agents_md.zig");
const bash_paths = @import("bash_paths.zig");
const bash_group_scan = @import("bash_group_scan.zig");
const Fixture = if (@import("builtin").is_test) @import("server_host_testing.zig").Fixture else void;
const auth_refresh = @import("mcp/auth_refresh.zig");
const auth_machine = @import("mcp/auth_machine.zig");
const AuthWorker = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    state: State = .idle,
    credential: providers.Lease = undefined,
    stopping: bool = false,
    mcp: McpLane = .idle,

    const McpLane = union(enum) {
        idle,
        requested: server_mcp_settings.Connections.Refresh,
        running,
        ended: McpEnded,

        const Event = union(enum) { request: server_mcp_settings.Connections.Refresh, start, end: McpEnded, taken };

        fn next(self: McpLane, event: Event) McpLane {
            return switch (event) {
                .request => |refresh| request: {
                    std.debug.assert(self == .idle);
                    break :request .{ .requested = refresh };
                },
                .start => start: {
                    std.debug.assert(self == .requested);
                    break :start .running;
                },
                .end => |ended| end: {
                    std.debug.assert(self == .running);
                    break :end .{ .ended = ended };
                },
                .taken => taken: {
                    std.debug.assert(self == .ended);
                    break :taken .idle;
                },
            };
        }
    };
    const McpEnded = struct { server: *server_mcp_settings.Server, ended: auth_machine.Ended };

    const Job = union(enum) { acquire: providers.Authentication, refresh: providers.Credential.Refresh };
    const Failure = struct { err: anyerror, evidence: diagnostics.Evidence = .{} };
    const Refreshed = struct { changed: bool, evidence: diagnostics.Evidence = .{} };
    const State = union(enum) { idle, requested: Job, ready, in_use, refreshed: Refreshed, failed: Failure };
    const Result = union(enum) { ready: *const providers.Lease, refreshed: Refreshed, failed: Failure };

    pub fn idle(self: *AuthWorker) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.state == .idle;
    }

    pub fn request(self: *AuthWorker, source: providers.Authentication) void {
        self.requestJob(.{ .acquire = source });
    }

    pub fn requestRefresh(self: *AuthWorker, refresh: providers.Credential.Refresh) void {
        self.requestJob(.{ .refresh = refresh });
    }

    fn requestJob(self: *AuthWorker, job: Job) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        std.debug.assert(self.state == .idle);
        self.state = .{ .requested = job };
        self.condition.broadcast(self.io);
    }

    pub fn requestMcp(self: *AuthWorker, refresh: server_mcp_settings.Connections.Refresh) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.mcp = self.mcp.next(.{ .request = refresh });
        self.condition.broadcast(self.io);
    }

    pub fn mcpIdle(self: *AuthWorker) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.mcp == .idle;
    }

    pub fn takeMcp(self: *AuthWorker) ?McpEnded {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const ended = if (self.mcp == .ended) self.mcp.ended else return null;
        self.mcp = self.mcp.next(.taken);
        return ended;
    }

    pub fn take(self: *AuthWorker) ?Result {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const result: Result = switch (self.state) {
            .idle, .requested, .in_use => return null,
            .ready => .{ .ready = &self.credential },
            .refreshed => |refreshed| .{ .refreshed = refreshed },
            .failed => |err| .{ .failed = err },
        };
        self.state = if (result == .ready) .in_use else .idle;
        return result;
    }

    pub fn finish(self: *AuthWorker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        std.debug.assert(self.state == .in_use);
        self.credential.release();
        self.state = .idle;
    }

    pub fn stop(self: *AuthWorker, thread: std.Thread) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.condition.broadcast(self.io);
        self.mutex.unlock(self.io);
        thread.join();
        std.debug.assert(self.state != .in_use);
        if (self.state == .ready) self.credential.release();
    }

    pub fn run(self: *AuthWorker) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (!self.stopping and self.state != .requested and self.mcp != .requested)
                self.condition.waitUncancelable(self.io, &self.mutex);
            if (self.stopping) {
                self.mutex.unlock(self.io);
                return;
            }
            if (self.state != .requested) {
                const refresh = self.mcp.requested;
                self.mcp = self.mcp.next(.start);
                self.mutex.unlock(self.io);
                const now_seconds: i64 = @intCast(@divTrunc(std.Io.Clock.Timestamp.now(self.io, .real).raw.nanoseconds, std.time.ns_per_s));
                const ended = auth_refresh.refresh(self.io, refresh.path, refresh.generation, refresh.trust, refresh.proxy, .{}, now_seconds);
                self.mutex.lockUncancelable(self.io);
                self.mcp = self.mcp.next(.{ .end = .{ .server = refresh.server, .ended = ended } });
                self.condition.broadcast(self.io);
                self.mutex.unlock(self.io);
                continue;
            }
            const job = self.state.requested;
            self.mutex.unlock(self.io);
            var evidence: diagnostics.Evidence = .{};
            const answer: State = switch (job) {
                .acquire => |source| if (providers.acquire(source, self.io, &self.credential, &evidence)) |_| .ready else |err| .{ .failed = .{ .err = err, .evidence = evidence } },
                .refresh => |refresh| if (providers.refresh(refresh.source, self.io, refresh.generation, &evidence)) |changed| .{ .refreshed = .{ .changed = changed, .evidence = evidence } } else |err| .{ .failed = .{ .err = err, .evidence = evidence } },
            };
            self.mutex.lockUncancelable(self.io);
            self.state = answer;
            self.condition.broadcast(self.io);
            self.mutex.unlock(self.io);
        }
    }
};

const McpToolCalls = @import("server_mcp_tools.zig").Calls;

const Run = struct {
    mcp_tools: McpToolCalls = .{},
    shared: Shared,
    settings: Settings,
    execution: *execution_owner.Execution,
    custody: *execution.CustodyPool,
    lane_count: u8 = 1,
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
    slots: SlotTable = .{},
    slot_changes: u64 = 0,
    quiet_deadline_ns: u64 = std.math.maxInt(u64),
    controls_through: u64 = 0,

    fn dispatchCapacity(self: *const Run) DispatchCapacity {
        var capacity = self.custody.dispatchCapacity(true);
        capacity.bash_open = capacity.bash_open and self.bashPreparationOpen();
        return capacity;
    }

    fn bashPreparationOpen(self: *const Run) bool {
        return self.slots.count(.bash_preparing) < store_module.cohort_max;
    }

    fn requestStart(self: *Run, preparation: *model_adapter.Preparation) ?store_module.HistoricalStart {
        if (self.lane_count > 1) return null;
        if (self.slots.count(.model_preparing) != 0 or self.slots.count(.model_authenticating) != 0) return null;
        return startOf(self, preparation);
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

const SlotTable = @import("slot_table.zig").Table(ExecutionSlot, Shelf, shelfOf);

comptime {
    const per_call = @sizeOf(execution.CustodyRecord) + @sizeOf(SlotTable.Entry) + @sizeOf(model_adapter.HistoryMemos.Entry) + @sizeOf(turn_states_module.TurnStates.Entry);
    if (per_call > 2048) @compileError(std.fmt.comptimePrint("per-call tables use {d} bytes, over the 2048-byte budget", .{per_call}));
}

fn coverNextCall(run: *Run) bool {
    run.custody.growWhenFull() catch return false;
    const wanted = run.custody.grown();
    run.slots.grow(wanted) catch return false;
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

const AttemptOwner = struct {
    renewal: ?diagnostics.Fact = null,
    token: execution.CustodyToken = undefined,
    binding: store_module.AttemptBinding = undefined,
    watch: ?store_module.Watch = null,
    purpose: store_module.ModelOperationKind = undefined,
    decoded: store_module.ModelOperationKind = .assistant_response,
    model: model_refusals.Model = .{},
};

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
    try served.table.set(name, .{ .endpoint = "https://example.test/v1/responses", .credential = .{ .key_file = .{ .key = "synthetic" } }, .list = .openai });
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

const ProviderSlot = struct {
    owner: AttemptOwner,
    rejection: providers.Credential.Rejection = .settle,
    refusals: []const connection.RefusalRule = &.{},
    transfer: provider.Transfer = undefined,
    awaiting_sync: ?store_module.Ticket = null,
};

fn transferFailureCode(rejection: providers.Credential.Rejection, failure: execution.TransferFailure, buffer: *[96]u8) []const u8 {
    if (execution.rejectsCredential(failure)) switch (rejection) {
        .key_rejected => return failure_class.api_key_rejected,
        .settle, .refresh_once => {},
    };
    return failure.codeText(buffer);
}

const NamedScratchSlot = struct {
    token: execution.CustodyToken,
    owner: named_scratch.Owner,
};

const BashSlot = struct {
    attempt: action_attempt.Attempt,
    session: ?change_ring.Id = null,
    execution: *bash.Execution,
    stop_accepted: bool = false,
    delivery: union(enum) {
        open,
        closed: struct {
            closing: action_attempt.Closing,
            reclaim_at: std.Io.Clock.Timestamp,
            reclaim_failed: bool = false,
        },
    } = .open,
};

const BashPreparedCleanupSlot = struct {
    closing: action_attempt.Closing,
    cleanup: bash.PreparedCleanup,
};

const BashPreparingSlot = struct {
    attempt: action_attempt.Attempt,
    lane: u8 = 0,
    stage: BashStage = .queued,
    awaiting_sync: ?store_module.Ticket = null,
    admitted: ?store_module.MessageCutoff = null,
};

const BashStage = bash_lanes.Stage;

const BashLane = struct {
    input: store_module.ActionExecutionInput,
    prepared: bash.Prepared,
};

const MappedBashLane = struct {
    lane: BashLane,
    arguments_head: store_module.ArgumentsHead,
};

comptime {
    const page = std.heap.page_size_min;
    if (std.mem.alignForward(usize, @sizeOf(MappedBashLane), page) != std.mem.alignForward(usize, @sizeOf(BashLane), page))
        @compileError("a mapped Bash lane's arguments head must fit in the slack of the lane's own pages");
}

const BashLaneMemory = struct {
    base: BashLane,
    base_head: ?*store_module.ArgumentsHead,
    mapped: [store_module.cohort_max - 1]?*MappedBashLane,

    fn at(memory: *BashLaneMemory, lane: u8) *BashLane {
        return if (lane == 0) &memory.base else &memory.mapped[lane - 1].?.lane;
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
        .preparing => workspace.bash_preparation.cancel(),
        .parked => workspace.bash_lanes.at(active.lane).prepared.takeCleanup(),
    };
}

const BashLanes = bash_lanes.Lanes(store_module.cohort_max);

const BashLaneUses = struct {
    uses: [store_module.cohort_max]bash_lanes.Use = undefined,
    slots: [store_module.cohort_max]*ExecutionSlot = undefined,
    len: usize = 0,

    fn of(run: *Run) BashLaneUses {
        var found: BashLaneUses = .{};
        var walk = run.slots.each(.bash_preparing);
        while (walk.next()) |slot| {
            const use: bash_lanes.Use = .{ .lane = slot.bash_preparing.lane, .stage = slot.bash_preparing.stage };
            found.uses[found.len] = use;
            found.slots[found.len] = slot;
            found.len += 1;
        }
        return found;
    }
};

fn freeBashLanes(run: *Run, into: *[store_module.cohort_max]u8) []u8 {
    const found = BashLaneUses.of(run);
    return BashLanes.free(found.uses[0..found.len], into);
}

fn reservedBashLanes(run: *Run, workspace: *Workspace, wanted: usize, into: *[store_module.cohort_max]u8) []u8 {
    return reserveLanes(&workspace.bash_lanes, freeBashLanes(run, into), wanted);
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

const ModelPreparingSlot = struct {
    token: execution.CustodyToken,
    binding: store_module.AttemptBinding,
    queued: bool = false,
    session: change_ring.Id = undefined,
    watch: ?store_module.Watch = null,
    purpose: ?store_module.ModelOperationKind = null,
    decoded: store_module.ModelOperationKind = .assistant_response,
    model: model_refusals.Model = .{},
};

const ModelAuthenticatingSlot = struct {
    owner: ModelPreparingSlot,
    requested: bool = false,
    cancelled: bool = false,
};

const RefreshReport = struct {
    const Part = struct { text: protocol.Bounded(failure_report.max_part_bytes) = .{}, cut: bool = false };
    code: Part = .{},
    message: Part = .{},

    fn init(report: *const failure_report.Report) RefreshReport {
        var saved: RefreshReport = .{};
        inline for (.{ "code", "message" }) |field| {
            const part = &@field(report, field);
            @field(saved, field).text.set(part.text.slice()) catch unreachable;
            @field(saved, field).cut = part.cut;
        }
        return saved;
    }

    fn restore(self: *const RefreshReport) failure_report.Report {
        return failure_report.Report.restore(
            if (self.code.text.len == 0) null else self.code.text.slice(),
            self.code.cut,
            if (self.message.text.len == 0) null else self.message.text.slice(),
            self.message.cut,
        ) catch unreachable;
    }
};

const ModelRefreshingSlot = struct {
    owner: struct {
        token: execution.CustodyToken,
        binding: store_module.AttemptBinding,
        watch: ?store_module.Watch = null,
    },
    name: ?connection.Name = null,
    refresh: providers.Credential.Refresh,
    evidence: diagnostics.Evidence = .{},
    request_id: protocol.Bounded(256),
    report: RefreshReport = .{},
    requested: bool = false,
    cancelled: bool = false,
};

const PendingFailure = struct {
    floor: store_module.HistoryFloorPreparation,
    code: protocol.Bounded(96),
    diagnostic: protocol.Bounded(512),
    report: failure_report.Report,
    request_id: protocol.Bounded(256),
    kind: std.meta.Tag(store_module.ModelFailure),
    evidence: diagnostics.Evidence,

    fn init(self: *PendingFailure, operation: u64, failure: store_module.ModelFailure) void {
        self.code = .{};
        self.diagnostic = .{};
        self.request_id = .{};
        self.kind = failure;
        self.evidence = failure.evidence();
        self.code.set(failure.code()) catch unreachable;
        self.report = failure.report().*;
        if (failure.diagnostic()) |detail| self.diagnostic.set(detail) catch unreachable;
        switch (failure) {
            .uncorrelated, .unanswered => {},
            .correlated => |record| self.request_id = record.request_id,
            .rejected => |record| self.request_id = record.request_id,
        }
        self.floor.init(operation);
    }

    fn value(self: *const PendingFailure) store_module.ModelFailure {
        return switch (self.kind) {
            .uncorrelated => .{ .uncorrelated = self.code.slice() },
            .unanswered => .{ .unanswered = .{ .code = self.code.slice(), .report = self.report, .evidence = self.evidence } },
            .correlated => .{ .correlated = .{ .code = self.code.slice(), .request_id = self.request_id, .report = self.report, .evidence = self.evidence } },
            .rejected => .{ .rejected = .{ .code = self.code.slice(), .request_id = self.request_id, .report = self.report, .diagnostic = self.diagnostic.slice(), .evidence = self.evidence } },
        };
    }
};

const ModelFailurePreparingSlot = struct {
    owner: AttemptOwner,
    response: provider.SealedResponse,

    fn deinit(self: *ModelFailurePreparingSlot) void {
        self.response.state(PendingFailure).floor.deinit();
        self.response.deinit();
    }
};

comptime {
    if (@sizeOf(ModelFailurePreparingSlot) > @sizeOf(ProviderSlot) or @alignOf(ModelFailurePreparingSlot) > @alignOf(ProviderSlot))
        @compileError("pending overflow failure exceeds an existing provider slot");
}

pub const ExecutionSlot = union(enum) {
    free,
    model_preparing: ModelPreparingSlot,
    model_authenticating: ModelAuthenticatingSlot,
    model_refreshing: ModelRefreshingSlot,
    model_failure_preparing: ModelFailurePreparingSlot,
    provider: ProviderSlot,
    bash_preparing: BashPreparingSlot,
    bash: BashSlot,
    bash_prepared_cleanup: BashPreparedCleanupSlot,
    named_scratch: NamedScratchSlot,
};

const Shelf = enum { free, model_preparing, model_authenticating, model_refreshing, model_failure_preparing, launching, provider, bash_preparing, bash, bash_quiet, bash_prepared_cleanup, named_scratch };

fn shelfOf(slot: *const ExecutionSlot) Shelf {
    return switch (slot.*) {
        .free => .free,
        .model_preparing => .model_preparing,
        .model_authenticating => .model_authenticating,
        .model_refreshing => .model_refreshing,
        .model_failure_preparing => .model_failure_preparing,
        .provider => |*active| if (active.awaiting_sync != null) .launching else .provider,
        .bash_preparing => .bash_preparing,
        .bash => |*active| if (active.execution.awaitsEvents()) .bash_quiet else .bash,
        .bash_prepared_cleanup => .bash_prepared_cleanup,
        .named_scratch => .named_scratch,
    };
}

fn testExecution(leader: std.process.Child.Id, started: std.Io.Clock.Timestamp, timeout_ms: u64, exit_watch: ?std.posix.fd_t) bash.Execution {
    comptime std.debug.assert(@import("builtin").is_test);
    var lifecycle: @import("BashLifecycle.zig") = .start(started, timeout_ms);
    for ([_]@TypeOf(lifecycle).Stream{ .stdout, .stderr }) |stream| _ = lifecycle.apply(.{ .pipe = .{ .stream = stream, .read = .end, .at = started } });
    return .{
        .lifecycle = lifecycle,
        .leader = leader,
        .exit_watch = exit_watch,
        .pgid = leader,
        .pipes = .initFill(null),
        .stdout_capture = undefined,
        .stderr_capture = undefined,
        .started = started,
        .timeout_ms = timeout_ms,
        .faults = .{},
    };
}

test "a slot's shelf is its tag, except for a provider call waiting for a sync and a Bash command awaiting events" {
    const ticket: store_module.Ticket = .{ .lane = 0, .serial = undefined };
    const started: std.Io.Clock.Timestamp = .{ .raw = .fromNanoseconds(1_000_000_000), .clock = .awake };
    const set: bash.ReadySet = try .open();
    defer set.close();
    const idle: bash.ReadySet = try .open();
    defer idle.close();
    var busy = testExecution(1, started, 100, null);
    var quiet = testExecution(1, started, 100, idle.handle);
    watchBash(&quiet, set, 0);
    const cases = [_]struct { slot: ExecutionSlot, shelf: Shelf }{
        .{ .slot = .free, .shelf = .free },
        .{ .slot = .{ .model_preparing = undefined }, .shelf = .model_preparing },
        .{ .slot = .{ .model_authenticating = undefined }, .shelf = .model_authenticating },
        .{ .slot = .{ .model_refreshing = undefined }, .shelf = .model_refreshing },
        .{ .slot = .{ .model_failure_preparing = undefined }, .shelf = .model_failure_preparing },
        .{ .slot = .{ .provider = .{ .owner = .{} } }, .shelf = .provider },
        .{ .slot = .{ .provider = .{ .owner = .{}, .awaiting_sync = ticket } }, .shelf = .launching },
        .{ .slot = .{ .bash_preparing = undefined }, .shelf = .bash_preparing },
        .{ .slot = .{ .bash = .{ .attempt = undefined, .execution = &busy } }, .shelf = .bash },
        .{ .slot = .{ .bash = .{ .attempt = undefined, .execution = &quiet } }, .shelf = .bash_quiet },
        .{ .slot = .{ .bash_prepared_cleanup = undefined }, .shelf = .bash_prepared_cleanup },
        .{ .slot = .{ .named_scratch = undefined }, .shelf = .named_scratch },
    };
    comptime std.debug.assert(cases.len == std.meta.fieldNames(ExecutionSlot).len + 2);
    for (cases) |case| try std.testing.expectEqual(case.shelf, shelfOf(&case.slot));
}

const SlotCustody = enum { free, attached, detached };

fn slotCustody(slot: *const ExecutionSlot) SlotCustody {
    return switch (slot.*) {
        .free => .free,
        .model_preparing, .model_authenticating, .model_refreshing, .model_failure_preparing, .provider, .bash_preparing => .attached,
        .bash => |*active| switch (active.delivery) {
            .open => .attached,
            .closed => .detached,
        },
        .bash_prepared_cleanup, .named_scratch => .detached,
    };
}

fn slotToken(slot: *const ExecutionSlot) ?execution.CustodyToken {
    return switch (slot.*) {
        .free => null,
        .model_preparing => |*active| active.token,
        .model_authenticating => |*active| active.owner.token,
        .model_refreshing => |*active| active.owner.token,
        .model_failure_preparing => |*active| active.owner.token,
        .provider => |*active| active.owner.token,
        .bash_preparing => |*active| active.attempt.token,
        .bash => |*active| active.attempt.token,
        .bash_prepared_cleanup => |*retained| retained.closing.token,
        .named_scratch => |*retained| retained.token,
    };
}

fn slotBinding(slot: *const ExecutionSlot) ?execution.CustodyBinding {
    return switch (slot.*) {
        .free, .bash_prepared_cleanup, .named_scratch => null,
        .model_preparing => |*active| .{ .model = active.binding },
        .model_authenticating => |*active| .{ .model = active.owner.binding },
        .model_refreshing => |*active| .{ .model = active.owner.binding },
        .model_failure_preparing => |*active| .{ .model = active.owner.binding },
        .provider => |*active| .{ .model = active.owner.binding },
        .bash_preparing => |*active| .{ .action = active.attempt.binding },
        .bash => |*active| .{ .action = active.attempt.binding },
    };
}

fn attachSlot(
    run: *Run,
    slot: *ExecutionSlot,
    token: execution.CustodyToken,
    permit: anytype,
) !@TypeOf(permit.binding) {
    std.debug.assert(slot.* == .free and run.slots.indexOf(slot) == token.index);
    const binding = try run.custody.attach(token, permit);
    run.slots.set(slot, switch (@TypeOf(binding)) {
        store_module.AttemptBinding => .{ .model_preparing = .{ .token = token, .binding = binding } },
        else => @compileError("not a model Attempt binding: " ++ @typeName(@TypeOf(binding))),
    });
    run.slot_changes +%= 1;
    return binding;
}

fn isActionSlot(slot: *const ExecutionSlot) bool {
    return switch (slot.*) {
        .bash_preparing, .bash, .bash_prepared_cleanup => true,
        else => false,
    };
}

fn moveSlot(
    run: *Run,
    slot: *ExecutionSlot,
    comptime arm: std.meta.Tag(ExecutionSlot),
    payload: @FieldType(ExecutionSlot, @tagName(arm)),
) void {
    const token = slotToken(slot);
    const from = slotCustody(slot);
    const action = isActionSlot(slot) or comptime switch (arm) {
        .bash_preparing, .bash, .bash_prepared_cleanup => true,
        else => false,
    };
    run.slots.set(slot, @unionInit(ExecutionSlot, @tagName(arm), payload));
    run.slot_changes +%= 1;
    if (slotToken(slot)) |kept| std.debug.assert(token == null or std.meta.eql(kept, token.?));
    if (action) return;
    const to = slotCustody(slot);
    if (from == .attached and to != .attached) {
        std.debug.assert(!run.custody.holdsUndeliveredAction(token.?) or !run.shared.lifecycle.launchAllowed());
        run.custody.detach(token.?) catch unreachable;
    }
    switch (to) {
        .attached => std.debug.assert(from == .attached),
        .detached => {},
        .free => run.custody.cleanupComplete(token.?) catch unreachable,
    }
}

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

test "execution slots change only through attachSlot and moveSlot" {
    const source = @embedFile("server_execution.zig");
    var production: std.ArrayList(u8) = .empty;
    defer production.deinit(std.testing.allocator);
    var rest: []const u8 = source;
    while (std.mem.indexOf(u8, rest, "\ntest \"")) |start| {
        try production.appendSlice(std.testing.allocator, rest[0..start]);
        const end = std.mem.indexOfPos(u8, rest, start, "\n}\n") orelse return error.UnterminatedTest;
        rest = rest[end + 2 ..];
    }
    try production.appendSlice(std.testing.allocator, rest);
    const code = production.items;
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, code, "run.slots" ++ ".set("));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, code, "slot.*" ++ " = "));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, code, "run.slot_changes" ++ " +%= 1;"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, code, "run.slots" ++ ".update("));
    for ([_][]const u8{ "service(", "requestStop(", "requestInfrastructureShutdown(", "askedGroupCheck(", "answerGroupCheck(" }) |change| {
        var path: [64]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, code, try std.fmt.bufPrint(&path, "execution.{s}", .{change})));
    }
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, code, "provider.awaiting_sync" ++ " = "));
    inline for (comptime std.meta.fieldNames(ExecutionSlot)) |arm| {
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, code, " = ." ++ arm ++ ";"));
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, code, " = .{ ." ++ arm ++ " ="));
    }
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, code, "]" ++ " = ."));
}

fn expectPendingReport(expected: []const u8, report: *const failure_report.Report) !void {
    comptime std.debug.assert(@import("builtin").is_test);
    var out: [protocol.max_report_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(expected, report.joined(&out));
}

fn checkSlotCustodyAgreement(slots: []const SlotTable.Entry, custody: *execution.CustodyPool, mcp: ?*const server_mcp.Calls) !void {
    var represented: usize = 0;
    for (slots, 0..) |*slot_entry, i| {
        const slot = &slot_entry.slot;
        const token = slotToken(slot) orelse continue;
        switch (slotCustody(slot)) {
            .free => unreachable,
            .attached => try custody.checkAttached(token, slotBinding(slot).?),
            .detached => try custody.checkDetached(token, slotBinding(slot)),
        }
        represented += 1;
        if (mcp) |calls| if (calls.holdsToken(token)) return error.DuplicateExecutionToken;
        for (slots[i + 1 ..]) |*later| {
            const other = slotToken(&later.slot) orelse continue;
            if (other.index == token.index and other.generation == token.generation) return error.DuplicateExecutionToken;
        }
    }
    if (mcp) |calls| represented += try calls.checkCustody(custody);
    if (represented != custody.occupied()) return error.OrphanedExecutionCustody;
}

fn checkSharedPreparation(
    slots: []const SlotTable.Entry,
    model_preparations: []const ?*model_adapter.Preparation,
    bash_preparation: ?*const bash.Preparation,
) !void {
    std.debug.assert(model_preparations.len <= store_module.max_lanes);
    var model_slots: [store_module.max_lanes]?store_module.AttemptBinding = @splat(null);
    var bash_slot: ?store_module.ActionAttemptBinding = null;
    for (slots) |*entry| switch (entry.slot) {
        .model_preparing => |*active| if (!active.queued) {
            if (model_preparations.len == 0) return error.PreparationOwnershipMismatch;
            const lane = store_slice.home(&active.binding.session, @intCast(model_preparations.len));
            if (model_slots[lane] != null) return error.PreparationOwnershipMismatch;
            model_slots[lane] = active.binding;
        },
        .bash_preparing => |*active| if (active.stage == .preparing) {
            if (bash_slot != null) return error.PreparationOwnershipMismatch;
            bash_slot = active.attempt.binding;
        },
        else => {},
    };
    for (model_preparations, model_slots[0..model_preparations.len]) |maybe_preparation, model_slot| {
        if (maybe_preparation) |preparation| {
            const binding = model_slot orelse return error.PreparationOwnershipMismatch;
            try preparation.checkIntegrity(binding);
        } else if (model_slot != null) {
            return error.PreparationOwnershipMismatch;
        }
    }
    if (bash_slot) |slot_binding| {
        const preparation = bash_preparation orelse return error.PreparationOwnershipMismatch;
        if (preparation.action_id != slot_binding.action_id) return error.PreparationOwnershipMismatch;
    }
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
    model_admission: store_module.ModelAdmissionPreparation,
    bash_window: [bash.copy_window_bytes]u8,
    auth_worker: AuthWorker,
    bash_lanes: BashLaneMemory,
    bash_preparation: bash.Preparation,
    interpret: output_decode.Interpret,
    interpretation: output_decode.Interpretation,
    provider_failure: output_decode.ProviderFailure,
    decode: output_decode.Decode,
    listings: listing_slot.ListingArray(ListingWork),
    image_calls: server_read_image.Calls,
    turn_state: execution_turn.State,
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

fn WorkspaceBefore(comptime skipped: []const []const u8) type {
    const fields = std.meta.fieldNames(Workspace);
    const lane_fields = std.meta.fieldNames(LaneScratch);
    var names: [fields.len + lane_fields.len + 1][:0]const u8 = undefined;
    var types: [names.len]type = undefined;
    var next: usize = 0;
    for (fields) |name| {
        var skip_field = std.mem.eql(u8, name, "extra");
        for (skipped) |skip| skip_field = skip_field or std.mem.eql(u8, name, skip);
        if (skip_field) continue;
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

const WorkspaceBeforeBashResult = WorkspaceBefore(&.{});
const WorkspaceBeforeAdmissionAndDispatch = WorkspaceBefore(&.{ "model_admission", "image_calls", "turn_state" });

comptime {
    const page = std.heap.page_size_min;
    if (@sizeOf(Workspace) >= @sizeOf(WorkspaceBeforeBashResult))
        @compileError("Bash result migration must reduce workspace allocation");
    if (std.mem.alignForward(usize, @sizeOf(Workspace), page) > std.mem.alignForward(usize, @sizeOf(WorkspaceBeforeAdmissionAndDispatch), page))
        @compileError(std.fmt.comptimePrint("admission and dispatch state must fit existing workspace pages: {d} -> {d} bytes", .{
            @sizeOf(WorkspaceBeforeAdmissionAndDispatch), @sizeOf(Workspace),
        }));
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
    const parts = execution_state.attempts(shared.store, shared.probes, settings.background_after_ms);
    var run: Run = .{ .shared = shared, .settings = settings, .execution = execution_state, .custody = parts.custody, .lane_count = @intCast(shared.store.lanes().len) };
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
    workspace.model_admission.init();
    defer workspace.model_admission.deinit();
    withAuthWorkers(&run, workspace);
}

fn withAuthWorkers(run: *Run, workspace: *Workspace) void {
    const mcp_sign_ins = run.settings.mcp_servers.scratch != null;
    const provider_sign_ins = run.settings.providers.anySignIn();
    const auth_worker: ?*AuthWorker = if (provider_sign_ins or mcp_sign_ins) worker: {
        workspace.auth_worker = .{ .io = run.shared.io };
        break :worker &workspace.auth_worker;
    } else null;
    const auth_thread: ?std.Thread = if (auth_worker) |worker|
        signal_stack.spawn(.{}, AuthWorker.run, .{worker}) catch |err| {
            run.shared.lifecycle.fenceDispatch("authentication worker initialization", err);
            return;
        }
    else
        null;
    run.auth_worker = if (provider_sign_ins) auth_worker else null;
    run.sign_in_worker = if (mcp_sign_ins) auth_worker else null;
    defer if (auth_thread) |thread| {
        run.auth_worker = null;
        run.sign_in_worker = null;
        auth_worker.?.stop(thread);
    };
    withCallRegions(run, workspace);
}

fn reserveCallTables(run: *Run) !void {
    const calls = run.custody.capacity();
    errdefer releaseCallTables(run);
    run.slots = try .reserve(calls);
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
    run.turn_states.init(served_names, run.shared.usage, run.custody.capacity()) catch |err| {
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
    resolveListingUrls(run, &listing_urls);
    listing_urls.set(.catalog, switch (run.settings.catalog_url) {
        .default => "https://models.dev/api.json",
        .off => null,
        .url => |url| url,
    });
    for (listing_urls.values, &workspace.listings.values) |url, *work| work.url = url;
    withReactor(run, workspace, budget, listing_urls);
}

fn resolveListingUrls(run: *Run, urls: *listing_slot.ListingArray(?[]const u8)) void {
    for (listing_slot.ListingSlot.all) |kind| {
        if (usageRead(run.settings.providers, kind)) |found| {
            var url_buffer: [providers.Connected.max_url_bytes]u8 = undefined;
            const url = usage_fetch.url(&url_buffer, found.served.endpoint).?;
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
    const initial_catalog = run.shared.model_lists.takeWork() orelse false;
    startListings(run, reactor, &workspace.listings, initial_catalog);
    defer if (reactor) |active| {
        for (listing_slot.ListingSlot.all) |kind| {
            const work = workspace.listings.getPtr(kind);
            if (work.generation != null or work.response != null) listingFailed(run, kind, work.generation, error.ListingCancelled);
            endListing(run, active, kind, work);
        }
    };
    run.shared.lifecycle.connectDispatchWake(run.shared.store);
    defer run.shared.store.commitWake().store(null, .release);
    const deferral = run.shared.store.queue().deferOnThisThread();
    defer deferral.end();
    const ownership = run.shared.store.mailOwnership();
    defer ownership.end();
    defer run.shared.lifecycle.finishParkedMailOnExit(run.shared.store);
    const child_wake: child_exit_wake.Wake = run.shared.lifecycle.dispatchWake();
    child_exit_wake.attach(&child_wake);
    defer child_exit_wake.detach(&child_wake);
    withTransport(run, workspace, reactor, budget, &child_wake);
}

fn initReactor(run: *Run, reactor_storage: *provider.Reactor, budget: ScratchBudget, listing_urls: listing_slot.ListingArray(?[]const u8)) error{Fenced}!?*provider.Reactor {
    const served_names = run.settings.providers.table.names[0..run.settings.providers.table.len];
    const call_capacity = run.custody.capacity();
    return reactor: {
        const any_listing = for (listing_urls.values) |url| {
            if (url != null) break true;
        } else false;
        if (call_capacity == 0 and !any_listing) break :reactor null;
        var endpoints: connection_names.NameArray([]const u8) = .{};
        for (served_names, run.settings.providers.table.values[0..run.settings.providers.table.len]) |name, served| {
            endpoints.set(name, served.endpoint) catch unreachable;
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
            .wake = run.shared.lifecycle.dispatchWake(),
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
    const group_scan = startBashGroupScan(run, child_wake.event);
    defer if (group_scan) |thread| {
        run.bash_groups.?.stop(thread);
        run.shared.allocator.destroy(run.bash_groups.?);
        run.bash_groups = null;
    };
    var mcp_calls: server_mcp.Calls = .{};
    var github_pr_watches: server_github_pr_watch.Calls = .{ .environment = run.shared.github_environment };
    github_pr_watches.useFixtureOrigin(run.shared.probes.githubFixtureOrigin());
    const attempts: action_attempt.Parts = run.execution.attempts(run.shared.store, run.shared.probes, run.settings.background_after_ms);
    workspace.image_calls = .{};
    defer workspace.image_calls.shutdown(toolResults(run));
    defer shutdownExecution(run, workspace);
    defer mcp_calls.shutdown(toolResults(run));
    defer github_pr_watches.shutdown(toolResults(run));
    var timers: server_timer.Calls = .{};
    defer timers.shutdown(run.shared.allocator);
    defer _ = run.mcp_tools.service(true);

    serveTurns(run, workspace, reactor, &mcp_calls, &github_pr_watches, &timers, attempts);
}

fn serveTurns(run: *Run, workspace: *Workspace, reactor: ?*provider.Reactor, mcp_calls: *server_mcp.Calls, github_pr_watches: *server_github_pr_watch.Calls, timers: *server_timer.Calls, attempts: action_attempt.Parts) void {
    workspace.turn_state = .{ .capacity_was_full = run.custody.capacity() == 0 };
    var measurement: lifecycle_measurement.Measurement = .{};
    var heap_release: HeapRelease = .{};
    var drain: host_drain.Watch = .{};
    const index_corpus = run.shared.store.kind() == .sqlite;
    var pace: corpus_pace.Pace = .{};
    while (!run.shared.lifecycle.executionEnding()) {
        var native = NativeTurn{
            .run = run,
            .reactor = reactor,
            .workspace = workspace,
            .measurement = &measurement,
            .mcp = mcp_calls,
            .watches = github_pr_watches,
            .timers = timers,
            .images = &workspace.image_calls,
            .attempts = attempts,
        };
        run.shared.lifecycle.resetDispatchWake();
        run.shared.store.passAlone(run.slots.occupied <= 1);
        run.shared.store.notePass(reactor);
        const outcome = execution_turn.run(&workspace.turn_state, &native);
        const drain_wait_ms = if (watchDrain(run, &drain, workspace, &native, outcome)) |wait| wait else break;
        const corpus: corpus_pace.Step = if (index_corpus and outcome != .terminate) catchUpCorpus(run, &pace) else .current;
        switch (outcome) {
            .continue_immediately => heap_release.worked = true,
            .wait => |kind| switch (waitForWork(run, reactor, mcp_calls, kind, drain_wait_ms, corpus, &heap_release, &measurement)) {
                .stop => break,
                .again => {
                    heap_release.worked = true;
                    continue;
                },
                .waited => {},
            },
            .terminate => break,
        }
    }
    traceStop(run, &measurement);
}

fn traceStop(run: *Run, measurement: *lifecycle_measurement.Measurement) void {
    const stop = measurement.stopped(std.Io.Clock.Timestamp.now(run.shared.io, .awake));
    if (stop.boundary) |boundary| run.shared.probes.traceServiceBoundary(boundary.start_ns, boundary.end_ns, boundary.wait_ns);
    run.shared.probes.traceLifecycleService(stop.lifecycle_gap_ns);
}

const WaitEnd = enum { waited, again, stop };

fn waitForWork(run: *Run, reactor: ?*provider.Reactor, mcp_calls: *server_mcp.Calls, kind: @FieldType(execution_turn.Outcome, "wait"), drain_wait_ms: u64, corpus: corpus_pace.Step, heap_release: *HeapRelease, measurement: *lifecycle_measurement.Measurement) WaitEnd {
    run.shared.store.requestSyncForLines() catch |err| {
        if (run.shared.store.redoPending()) return .again;
        run.shared.lifecycle.fenceDispatch("live line settlement", err);
        return .stop;
    };
    const listing = if (reactor) |active| active.listingPending() else false;
    if (heap_release.due(&run.slots, listing, corpus != .current)) {
        process.releaseFreeHeap();
        heap_release.releases +|= @intFromBool(@import("os").glibc_malloc);
    }
    run.shared.lifecycle.publishDispatch(.{ .occupied = @intCast(run.slots.occupied), .listing = listing, .indexing = corpus != .current, .releases = heap_release.releases });
    const corpus_ms: u64 = switch (corpus) {
        .index => return .again,
        .wait_ns => |ns| std.math.divCeil(u64, ns, std.time.ns_per_ms) catch unreachable,
        .current => std.math.maxInt(u64),
    };
    const wait_started = std.Io.Clock.Timestamp.now(run.shared.io, .awake);
    const kind_ms: u32 = switch (kind) {
        .transport => if (mcp_calls.any()) 25 else transportWaitMs(&run.slots),
        .bash => 25,
        .idle => 100,
    };
    awaitDispatchWake(run, @intCast(@min(drain_wait_ms, kind_ms, relistWaitMs(run), corpus_ms)));
    const wait_finished = std.Io.Clock.Timestamp.now(run.shared.io, .awake);
    measurement.waited(wait_started, wait_finished);
    return .waited;
}

fn catchUpCorpus(run: *Run, pace: *corpus_pace.Pace) corpus_pace.Step {
    const step = pace.step(server_host.nowNs(run.shared.io), run.shared.store.commitGeneration());
    if (step != .index) return step;
    const pending = run.shared.store.catchUpCorpus() catch |err| {
        run.shared.lifecycle.fenceDispatch("session search indexing", err);
        return pace.failed();
    };
    return pace.finished(pending);
}

fn watchDrain(run: *Run, drain: *host_drain.Watch, workspace: *Workspace, native: *NativeTurn, outcome: execution_turn.Outcome) ?u64 {
    const until = run.shared.lifecycle.drainUntil() orelse return std.math.maxInt(u64);
    const decision = drain.observe(.{
        .now_ns = server_host.nowNs(run.shared.io),
        .until_ns = until,
        .idle = outcome == .wait and !native.workInFlight(),
        .running = run.custody.running(),
        .retry = if (native.dispatchFenced()) .none else workspace.turn_state.retryOutlook(native.unixMilliseconds()),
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
    mcp: *server_mcp.Calls,
    watches: ?*server_github_pr_watch.Calls = null,
    timers: ?*server_timer.Calls = null,
    images: ?*server_read_image.Calls = null,
    attempts: action_attempt.Parts,
    scheduled_retry: execution_turn.ScheduledRetry = .unknown,

    pub fn now(self: *NativeTurn) std.Io.Clock.Timestamp {
        return std.Io.Clock.Timestamp.now(self.run.shared.io, .awake);
    }

    pub fn noteLifecycleOpportunity(self: *NativeTurn) void {
        if (self.run.shared.model_lists.takeWork()) |catalog| {
            startListings(self.run, self.reactor, &self.workspace.listings, catalog);
        }
        if (self.run.shared.usage_asks.take()) startUsageReads(self.run, self.reactor, &self.workspace.listings);
        const service = self.measurement.serviced(self.now());
        if (service.boundary) |boundary| self.run.shared.probes.traceServiceBoundary(boundary.start_ns, boundary.end_ns, boundary.wait_ns);
        if (service.lifecycle_gap_ns) |gap| self.run.shared.probes.traceLifecycleService(gap);
    }

    pub fn consumeControlHint(self: *NativeTurn) bool {
        return self.run.shared.lifecycle.takeControlsChanged();
    }

    pub fn releasePauses(self: *const NativeTurn) u64 {
        const pauses = self.run.shared.store.connectionPauses();
        if (pauses.nextEnd() != null) {
            if (store_module.readUnixMilliseconds(self.run.shared.io)) |now_ms| pauses.release(now_ms) else |_| {}
        }
        return pauses.pacing;
    }

    pub fn commitGeneration(self: *const NativeTurn) u64 {
        return self.run.shared.store.commitGeneration();
    }

    pub fn stagedWrites(self: *const NativeTurn) u64 {
        return self.run.shared.store.stagedWrites();
    }

    pub fn publishRetryCrossings(self: *NativeTurn, from: u64, now_ms: u64) error{Fence}!execution_turn.DeadlineRead {
        const read = self.run.shared.store.publishRetryCrossings(from, now_ms) catch |err| {
            self.run.shared.lifecycle.fenceDispatch("retry deadline read", err);
            return error.Fence;
        };
        return .{ .generation = read.generation, .next = read.next };
    }

    pub fn controlGeneration(self: *const NativeTurn) u64 {
        return self.run.shared.store.controlGeneration();
    }

    pub fn slotChanges(self: *const NativeTurn) u64 {
        return self.run.slot_changes;
    }

    pub noinline fn reconcileControls(self: *NativeTurn) void {
        self.workspace.model_admission.deinit();
        reconcileControlsSince(self.run, self.workspace);
    }

    pub noinline fn advanceDurableLaunches(self: *NativeTurn) bool {
        return callAdvanceDurableLaunches(self.run, self.reactor);
    }

    pub noinline fn advanceBashPreparation(self: *NativeTurn) bool {
        return callAdvanceBashPreparation(self.run, self.workspace);
    }

    pub noinline fn advanceLiveBash(self: *NativeTurn) bool {
        const observed = std.Io.Clock.Timestamp.now(self.run.shared.io, .awake);
        const store = self.run.shared.store;
        const generation = store.recordedGeneration();
        var cursor: execution.CustodyPool.WatchCursor = .{};
        while (self.run.custody.nextMessageWatch(&cursor, generation)) |watch| {
            if (!store.sessionMessaged(&watch.watch.session, watch.checked, generation, watch.watch.staged)) continue;
            const interrupt = store.messageAfterActionLaunch(watch.binding, watch.watch.cutoff) catch |err| {
                self.run.shared.lifecycle.fenceDispatch("Message Action selection", err);
                break;
            };
            if (!interrupt) continue;
            const reply = self.run.shared.store.backgroundAction(.{ .live_action = .{ .session = watch.binding.session, .action_id = watch.binding.action_id } }, self.run.shared.probes.storeFaults(.action_result));
            if (reply == .infrastructure_failure or reply == .conflict) {
                self.run.shared.lifecycle.fenceDispatch("Message Action promotion", error.ActionPromotionFailed);
                break;
            }
        }
        while (self.run.custody.nextBackgroundDue(observed)) |binding| {
            const reply = self.run.shared.store.backgroundAction(.{ .live_action = .{ .session = binding.session, .action_id = binding.action_id } }, self.run.shared.probes.storeFaults(.action_result));
            if (reply == .infrastructure_failure or reply == .conflict) {
                self.run.shared.lifecycle.fenceDispatch("automatic Action promotion", error.ActionPromotionFailed);
                break;
            }
        }
        const sign_in_progress = serviceSignIns(self.run);
        const mcp_progress = self.mcp.service(self.attempts, toolResults(self.run), self.run.settings.mcp_servers);
        const management_progress = self.run.mcp_tools.service(false);
        const relist_progress = serviceRelist(self.run);
        const image_progress = if (self.images) |images| images.service(toolResults(self.run)) else false;
        const watch_progress = if (self.watches) |watches| watches.service(toolResults(self.run)) else false;
        const timer_progress = if (self.timers) |timers| timers.service(self.run.shared.allocator, self.run.shared.lifecycle, self, self.controlGeneration()) else false;
        return advanceBash(self.run, self.workspace, .now(self.run.shared.io, .awake)) or mcp_progress or management_progress or relist_progress or image_progress or watch_progress or timer_progress or sign_in_progress;
    }

    pub noinline fn advanceRetainedCleanup(self: *NativeTurn, observed: std.Io.Clock.Timestamp, retry_at: *std.Io.Clock.Timestamp) bool {
        return callAdvanceRetainedCleanup(self.run, observed, retry_at);
    }

    pub fn redoPending(self: *const NativeTurn) bool {
        return self.run.shared.store.redoPending();
    }

    pub fn redoLostPass(self: *NativeTurn) bool {
        const lost = self.run.shared.store.redoLost() catch |err| {
            self.run.shared.lifecycle.fenceDispatch("lost Store connection", err);
            return false;
        };
        releaseLost(self.run, self.workspace, lost);
        self.workspace.turn_state = .{ .capacity_was_full = self.run.custody.capacity() == 0 };
        return true;
    }

    pub fn executionEnding(self: *const NativeTurn) bool {
        return self.run.shared.lifecycle.executionEnding();
    }

    pub fn closePass(self: *NativeTurn, reason: execution_turn.PassEnd) bool {
        self.run.shared.store.closePass(reason) catch |err| {
            if (self.run.shared.store.redoPending()) return true;
            self.run.shared.lifecycle.fenceDispatch("pass group commit", err);
            return false;
        };
        return true;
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

    pub fn freeSlots(self: *const NativeTurn) usize {
        return self.run.custody.freeSlots();
    }

    pub fn bashPreparationOpen(self: *const NativeTurn) bool {
        return self.run.bashPreparationOpen();
    }

    pub fn modelPreparationOpen(self: *const NativeTurn) bool {
        return modelRefillOpen(self.run.slots.count(.model_preparing) + self.run.slots.count(.model_authenticating), queuedModels(self.run));
    }

    pub fn workInFlight(self: *const NativeTurn) bool {
        if (self.run.slots.occupied != 0 or self.mcp.any() or self.run.mcp_tools.first != null) return true;
        if (self.watches) |watches| if (watches.any()) return true;
        if (self.timers) |timers| if (timers.any()) return true;
        return if (self.images) |images| images.any() else false;
    }

    pub fn hasTransport(self: *const NativeTurn) bool {
        if (self.run.slots.count(.launching) + self.run.slots.count(.provider) != 0) return true;
        const reactor = self.reactor orelse return false;
        return reactor.hasConnections() or reactor.listingPending();
    }

    pub fn hasBash(self: *const NativeTurn) bool {
        return runsBash(&self.run.slots) or self.mcp.any() or self.run.mcp_tools.first != null or (if (self.images) |images| images.any() else false) or (if (self.watches) |watches| watches.any() else false);
    }

    pub noinline fn pollMail(self: *NativeTurn) error{Fence}!bool {
        const store = self.run.shared.store;
        return store.pollMail(bindMail, self.run.shared.probes.storeFaults(.action_result)) catch |err| {
            try self.run.shared.lifecycle.mailRoundFailed(err);
            return false;
        };
    }

    fn activeOperations(self: *const NativeTurn) store_module.ActiveOperationFilter {
        return .{
            .context = self,
            .containsFn = activeOperationContains,
            .maximum_exclusions = self.run.slots.entries().len,
        };
    }

    fn activeActions(self: *const NativeTurn) store_module.ActiveOperationFilter {
        return .{
            .context = self,
            .containsFn = activeActionContains,
            .maximum_exclusions = self.run.custody.capacity(),
        };
    }

    pub noinline fn recoverUncertainAction(self: *NativeTurn) error{Fence}!bool {
        return self.run.shared.store.recoverOneUncertainAction(self.activeActions()) catch |err| {
            self.run.shared.lifecycle.fenceDispatch("uncertain Action recovery", err);
            return error.Fence;
        };
    }

    pub noinline fn recoverExhaustedRetry(self: *NativeTurn) error{Fence}!bool {
        if (self.run.shared.probes.releaseRetryRecovery()) return false;
        const active_filter = self.activeOperations();
        const recovered = self.run.shared.store.recoverOneExhaustedModelAttempt(active_filter) catch |err| {
            self.run.shared.lifecycle.fenceDispatch("exhausted retry recovery", err);
            return error.Fence;
        };
        if (recovered) self.run.shared.probes.retryRecovered();
        return recovered;
    }

    pub fn runCoreAction(self: *NativeTurn) execution_turn.Admission {
        return runNextCoreAction(self.run, self.dispatchCapacity(), self.attempts, self.mcp, self.images, self.watches, self.timers);
    }

    pub noinline fn admitBash(self: *NativeTurn) execution_turn.Admission {
        return admitBashAttempt(self.run, self.dispatchCapacity(), self.attempts, self.workspace);
    }

    pub noinline fn admitRetry(self: *NativeTurn) execution_turn.Admission {
        if (self.workspace.model_admission.pending()) return .no_work;
        const active_filter = self.activeOperations();
        self.scheduled_retry = .unknown;
        var scanned = false;
        var due_ms: ?u64 = null;
        const progress = admitRetryAttempt(
            self.run,
            active_filter,
            &self.workspace.lane0.model_preparation,
            &scanned,
            &due_ms,
        );
        if (scanned) self.scheduled_retry = if (due_ms) |ms| .{ .at_unix_ms = ms } else .none;
        return progress;
    }

    pub noinline fn scanWork(self: *NativeTurn, paused: bool, capacity: DispatchCapacity) error{Fence}!execution_turn.Work {
        const found = self.run.shared.store.dispatchWork(paused, capacity) catch |err| {
            self.run.shared.lifecycle.fenceDispatch("dispatch work read", err);
            return error.Fence;
        };
        return .{ .core = found.core, .mcp = found.mcp, .bash = found.bash, .message = found.message, .tool_continuation = found.tool_continuation, .retry = found.retry, .retry_waiting = found.retry_waiting };
    }

    pub fn appCallWaits(self: *const NativeTurn) u64 {
        return self.run.shared.store.appCallWaits();
    }

    pub noinline fn nextAppCallDue(self: *NativeTurn) error{Fence}!?u64 {
        return self.run.shared.store.nextAppCallDue() catch |err| {
            self.run.shared.lifecycle.fenceDispatch("app call deadline read", err);
            return error.Fence;
        };
    }

    pub fn appLineCloses(self: *const NativeTurn) u64 {
        const lines = self.run.shared.open_lines orelse return 0;
        return lines.closeCount();
    }

    pub noinline fn cutOffAppCall(self: *NativeTurn) error{Fence}!bool {
        const lines = self.run.shared.open_lines orelse return false;
        return self.run.shared.store.cutOffAppCall(lines.openLine()) catch |err| {
            self.run.shared.lifecycle.fenceDispatch("app call cut-off", err);
            return error.Fence;
        };
    }

    pub noinline fn expireAppCall(self: *NativeTurn, now_ms: u64) error{Fence}!bool {
        return self.run.shared.store.expireAppCall(now_ms, self.run.shared.probes.storeFaults(.action_result)) catch |err| {
            self.run.shared.lifecycle.fenceDispatch("app call expiry", err);
            return error.Fence;
        };
    }

    pub fn scheduledRetry(self: *const NativeTurn) execution_turn.ScheduledRetry {
        const pause_end: u64 = @intCast(@max(0, self.run.shared.store.connectionPauses().nextEnd() orelse return self.scheduled_retry));
        return switch (self.scheduled_retry) {
            .unknown => .unknown,
            .none => .{ .at_unix_ms = pause_end },
            .at_unix_ms => |due| .{ .at_unix_ms = @min(due, pause_end) },
        };
    }

    pub fn unixMilliseconds(self: *const NativeTurn) ?u64 {
        return std.math.cast(u64, store_module.readUnixMilliseconds(self.run.shared.io) catch return null);
    }

    pub fn admitNewModel(self: *NativeTurn, paused: bool) execution_turn.Admission {
        return self.admitModel(if (paused) .open_turn_message else .message);
    }

    pub fn turnsPaused(self: *const NativeTurn) bool {
        return self.run.shared.lifecycle.turnsHeld();
    }

    pub fn admitToolContinuation(self: *NativeTurn) execution_turn.Admission {
        return self.admitModel(.tool_continuation);
    }

    pub fn pendingModelAdmission(self: *const NativeTurn) ?execution_turn.PendingModelAdmission {
        const preparation = &self.workspace.model_admission;
        if (!preparation.pending()) return null;
        return switch (preparation.kind.?) {
            .message, .open_turn_message => .message,
            .tool_continuation => .tool_continuation,
        };
    }

    pub noinline fn advanceModelAdmission(self: *NativeTurn) bool {
        const preparation = &self.workspace.model_admission;
        if (!preparation.pending()) return false;
        if (!self.run.shared.lifecycle.launchAllowed() or admission_rule.heldByPause(preparation.kind, self.turnsPaused())) {
            preparation.deinit();
            return true;
        }
        return self.run.shared.store.advanceModelAdmissionReads(preparation) catch |err| {
            self.run.shared.lifecycle.fenceDispatch("Attempt admission preflight", err);
            return true;
        };
    }

    noinline fn admitModel(self: *NativeTurn, requested: store_module.ModelAdmissionKind) execution_turn.Admission {
        const pending = &self.workspace.model_admission;
        const preparation: admission_rule.Preparation = .{ .kind = pending.kind, .pending = pending.pending(), .ready = pending.pendingReady() };
        const kind = switch (admission_rule.gate(requested, preparation, self.turnsPaused())) {
            .yield => return .no_work,
            .drop => {
                pending.deinit();
                return .progress;
            },
            .wait => return .progress,
            .admit => |admitted| admitted,
        };
        return admitNewAttempt(self.run, kind, &self.workspace.lane0.model_preparation, pending);
    }

    pub fn driveTransport(self: *NativeTurn) error{Fence}!void {
        if (self.reactor.?.failed()) |err| {
            self.run.shared.lifecycle.stopDispatch("transport reactor", err);
            return error.Fence;
        }
        self.run.shared.probes.observeUnprocessedCompletions(self.reactor.?);
    }

    pub noinline fn serviceOneCompletion(self: *NativeTurn) bool {
        if (callServiceOneCompletion(self.run, self.reactor, self.workspace)) return true;
        const reactor = self.reactor orelse return false;
        for (listing_slot.ListingSlot.all) |kind| {
            if (reactor.finishedListing(kind) == null) continue;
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

    pub noinline fn advanceModelPreparation(self: *NativeTurn, byte_allowance: usize, item_allowance: usize) bool {
        const pending_progress = advancePendingFailure(self.run);
        const progress = advanceModelLanes(self.run, self.reactor, self.workspace, byte_allowance, item_allowance);
        releaseIdleLanes(self.run, self.workspace);
        return progress or pending_progress;
    }
};

const max_catalog_response_bytes = 16 * 1024 * 1024;

noinline fn startListings(run: *Run, reactor: ?*provider.Reactor, works: *listing_slot.ListingArray(ListingWork), catalog: bool) void {
    for (listing_slot.ListingSlot.all) |kind| {
        const work = works.getPtr(kind);
        if (kind == .catalog and !catalog) continue;
        if (kind != .catalog and run.settings.providers.listed(kind) == null) continue;
        const active = reactor orelse {
            if (kind == .catalog) run.shared.model_lists.finish(.{ .catalog = .failed });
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
            if (kind == .catalog) {
                run.shared.model_lists.finish(.{ .catalog = .failed });
            } else listingFailed(run, kind, work.generation, error.ListingUnavailable);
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
    _ = usage_fetch.url(&buffer, entry.endpoint) orelse return null;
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
    startListing(run, reactor, kind, work, lease) catch |err| {
        listingFailed(run, kind, work.generation, err);
        endListing(run, reactor, kind, work);
    };
}

noinline fn startListing(run: *Run, reactor: *provider.Reactor, kind: listing_slot.ListingSlot, work: *ListingWork, lease: ?*const providers.Lease) !void {
    var headers: providers.Headers = .{};
    defer headers.deinit();
    var source: ?store_module.ModelCatalogSource = null;
    var fields: [1]http.Field = undefined;
    const request_fields: []const http.Field = if (slotConnection(run, kind)) |found| fields: {
        try found.served.listingHeaders(work.url.?, run.settings.providers.ca_file, lease, &run.credentials, &headers);
        work.credential = headers.takeCredential();
        break :fields headers.fields();
    } else fields: {
        source = try run.shared.store.readModelCatalogSource();
        if (source) |*saved| if (catalogValidator(work.url.?, saved)) |etag| {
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
    saveCatalogAnswer(run.shared.store, work, fetch.stream.status().?, body) catch |err| return listingFailed(run, kind, work.generation, err);
    run.shared.model_lists.finish(.{ .catalog = .validated });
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

noinline fn saveCatalogAnswer(store: *store_module.Store, work: *ListingWork, status: u16, body: []const u8) !void {
    if (status == 304) {
        const generation = work.generation orelse return error.UnexpectedNotModified;
        const saved = try store.readModelCatalogSource() orelse return error.UnexpectedNotModified;
        if (saved.generation != generation or catalogValidator(work.url.?, &saved) == null) return error.UnexpectedNotModified;
        return;
    }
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

const callServiceOneCompletion = serviceOneCompletion;
const callAdvanceBashPreparation = advanceBashPreparation;
const callAdvanceDurableLaunches = advanceDurableLaunches;
const callAdvanceRetainedCleanup = advanceRetainedCleanup;

fn serviceOneCompletion(run: *Run, reactor: ?*provider.Reactor, workspace: *Workspace) bool {
    const active_reactor = reactor orelse return false;
    var pending: SettlePending = .{};
    var serviced = false;
    while (true) {
        const completion = active_reactor.nextCompletion(run.shared.probes.fails(.response_seal)) catch |err| {
            run.shared.lifecycle.stopDispatch("transport completion", err);
            break;
        } orelse break;
        var slot = slotOfTransfer(&run.slots, completion.transfer) orelse {
            run.shared.lifecycle.stopDispatch("transport completion", error.UnknownTransportCompletion);
            break;
        };
        if (settleConflicts(pending.lanes, laneOf(run, slot.provider.owner.binding))) {
            const index = run.slots.indexOf(slot);
            flushSettlements(run, workspace, &pending);
            slot = run.slots.at(index);
        }
        completeTransfer(run, workspace, slot, completion, &pending);
        serviced = true;
    }
    flushSettlements(run, workspace, &pending);
    return serviced;
}

fn slotOfTransfer(slots: *SlotTable, transfer: *provider.Transfer) ?*ExecutionSlot {
    const base = @intFromPtr(slots.entries().ptr);
    const address = @intFromPtr(transfer);
    if (address < base or address >= base + slots.entries().len * @sizeOf(SlotTable.Entry)) return null;
    const slot = slots.at((address - base) / @sizeOf(SlotTable.Entry));
    if (slot.* != .provider or &slot.provider.transfer != transfer) return null;
    return slot;
}

const HeapRelease = struct {
    releases: u32 = 0,
    worked: bool = false,

    fn due(self: *HeapRelease, slots: *const SlotTable, listing_pending: bool, indexing: bool) bool {
        if (indexing or listing_pending or !self.worked or slots.occupied != 0) return false;
        self.worked = false;
        return true;
    }
};

fn completeTransferNow(run: *Run, workspace: *Workspace, slot: *ExecutionSlot, completion: provider.Completion) void {
    comptime std.debug.assert(@import("builtin").is_test);
    var pending: SettlePending = .{};
    completeTransfer(run, workspace, slot, completion, &pending);
    flushSettlements(run, workspace, &pending);
}

fn testSlots(entries: []SlotTable.Entry, initial: []const ExecutionSlot) SlotTable {
    comptime std.debug.assert(@import("builtin").is_test);
    for (entries) |*entry| entry.* = .{};
    var table: SlotTable = .of(entries);
    for (initial, 0..) |slot, index| table.set(table.at(index), slot);
    return table;
}

fn testEntries(comptime n: usize, slots: [n]ExecutionSlot) [n]SlotTable.Entry {
    comptime std.debug.assert(@import("builtin").is_test);
    var entries: [n]SlotTable.Entry = undefined;
    for (&entries, slots) |*entry, slot| entry.* = .{ .slot = slot };
    return entries;
}

fn entryOf(slot: *const ExecutionSlot) []const SlotTable.Entry {
    comptime std.debug.assert(@import("builtin").is_test);
    const entry: *const SlotTable.Entry = @alignCast(@fieldParentPtr("slot", slot));
    return entry[0..1];
}

test "call state covers every token custody hands out as both grow, after a partly failed growth too" {
    var custody = try execution.CustodyPool.growing(2 * execution.CustodyPool.growth_step + 1);
    defer custody.deinit();
    var run: Run = .{ .shared = undefined, .settings = .{}, .execution = undefined, .custody = &custody };
    const names = [_]connection.Name{connection.Name.parse("work").?};
    const calls = custody.capacity();
    run.slots = try .reserve(calls);
    defer run.slots.deinit();
    run.history_memos = try .reserve(calls, "");
    defer run.history_memos.deinit(std.testing.io);
    try run.turn_states.init(&names, null, calls);
    defer run.turn_states.deinit();
    try custody.growWhenFull();
    try run.slots.grow(custody.grown());
    const first_slot = run.slots.at(0);
    for (0..calls) |_| {
        try std.testing.expect(coverNextCall(&run));
        try std.testing.expectEqual(first_slot, run.slots.at(0));
        const grown = custody.grown();
        for ([_]usize{ run.slots.entries().len, run.history_memos.entries().len, run.turn_states.get(names[0]).entries().len }) |len| {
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
    var entries: [2]SlotTable.Entry = undefined;
    var slots = testSlots(&entries, &.{});
    var release: HeapRelease = .{};
    try std.testing.expect(!release.due(&slots, false, false));
    release.worked = true;
    slots.set(slots.at(0), .{ .provider = .{ .owner = .{} } });
    for (0..3) |_| {
        try std.testing.expect(!release.due(&slots, false, false));
        release.worked = true;
    }
    slots.set(slots.at(0), .free);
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
    if (failure) |err| run.shared.lifecycle.fenceDispatch("MCP tool set publication", err);
    return progress;
}

fn relistWaitMs(run: *Run) u64 {
    const owner = run.execution.relist orelse return std.math.maxInt(u64);
    if (owner.listing()) return 25;
    const at = owner.wakeAt() orelse return std.math.maxInt(u64);
    return at -| server_host.nowNs(run.shared.io) / std.time.ns_per_ms;
}

fn awaitDispatchWake(run: *Run, timeout_ms: u32) void {
    run.shared.lifecycle.awaitDispatchWake(timeout_ms);
}

fn serviceSignIns(run: *Run) bool {
    const worker = run.sign_in_worker orelse return false;
    var progress = false;
    if (worker.takeMcp()) |done| {
        run.settings.mcp_servers.refreshEnded(done.server, done.ended);
        progress = true;
    }
    if (worker.mcpIdle()) if (run.settings.mcp_servers.nextRefresh()) |refresh| {
        worker.requestMcp(refresh);
        progress = true;
    };
    return progress;
}

fn transportWaitMs(slots: *const SlotTable) u32 {
    return if (runsBash(slots)) 25 else 100;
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
    signed.refused(first.generation.?, .unauthorized);
    try std.testing.expectEqual(server_mcp_settings.Server.HttpTarget.hold, servers[0].httpTarget().?);

    var worker: AuthWorker = .{ .io = io };
    const thread = try std.Thread.spawn(.{}, AuthWorker.run, .{&worker});
    defer worker.stop(thread);
    var run: Run = undefined;
    run.sign_in_worker = &worker;
    run.settings.mcp_servers = .{ .servers = &servers, .scratch = scratch };
    const Drive = struct {
        run: *Run,
        fn step(self: *@This()) !bool {
            _ = serviceSignIns(self.run);
            const target = self.run.settings.mcp_servers.servers[0].httpTarget().?;
            return target == .ready and std.mem.eql(u8, target.ready.server.bearer_token, "access.two");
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
    var entries: [store_module.cohort_max + 1]SlotTable.Entry = undefined;
    var run: Run = .{ .shared = undefined, .settings = .{}, .execution = undefined, .custody = &custody, .slots = testSlots(&entries, &.{}) };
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
    for (1..store_module.cohort_max) |lane| run.slots.set(run.slots.at(lane), .{ .bash_preparing = undefined });
    try std.testing.expect(run.settlementBashCapacity(1).offer.bash_open);
    run.slots.set(run.slots.at(store_module.cohort_max), .{ .bash_preparing = undefined });
    try std.testing.expect(run.settlementBashCapacity(1) == .bash_preparation_busy);
    for (1..store_module.cohort_max + 1) |lane| run.slots.set(run.slots.at(lane), .free);
    probes.hooks.failures.insert(.attempt_before_commit);
    try std.testing.expect(run.settlementBashCapacity(1) == .bash_fault);
    probes.hooks.failures.remove(.attempt_before_commit);
    try std.testing.expect(run.settlementBashCapacity(1) == .offer);
    _ = lifecycle.advance(.fenced);
    try std.testing.expect(run.settlementBashCapacity(1) == .bash_launch_closed);
}

test "transport waits at the idle cadence unless Bash runs" {
    var entries: [2]SlotTable.Entry = undefined;
    var slots = testSlots(&entries, &.{});
    try std.testing.expectEqual(@as(u32, 100), transportWaitMs(&slots));
    slots.set(slots.at(0), .{ .provider = .{ .owner = .{} } });
    try std.testing.expectEqual(@as(u32, 100), transportWaitMs(&slots));
    slots.set(slots.at(1), .{ .bash_preparing = undefined });
    try std.testing.expectEqual(@as(u32, 25), transportWaitMs(&slots));
}

test "a completed Transfer finds its own slot and nothing else" {
    var entries: [3]SlotTable.Entry = undefined;
    var slots = testSlots(&entries, &.{ .free, .{ .provider = .{ .owner = .{} } }, .{ .provider = .{ .owner = .{} } } });
    try std.testing.expectEqual(slots.at(1), slotOfTransfer(&slots, &slots.at(1).provider.transfer).?);
    try std.testing.expectEqual(slots.at(2), slotOfTransfer(&slots, &slots.at(2).provider.transfer).?);
    var first_only = testSlots(entries[0..1], &.{});
    try std.testing.expect(slotOfTransfer(&first_only, &slots.at(1).provider.transfer) == null);
    const stale = &slots.at(2).provider.transfer;
    slots.set(slots.at(2), .free);
    try std.testing.expect(slotOfTransfer(&slots, stale) == null);
}

const ControlScan = struct {
    run: *Run,
    workspace: *Workspace,
    since: u64,
    through: ?u64 = null,
    fenced: bool = false,
    models: [width]store_module.SupersededModel = undefined,
    model_slots: [width]*ExecutionSlot = undefined,
    model_count: usize = 0,
    bashes: [width]store_module.SupersededBash = undefined,
    bash_slots: [width]*ExecutionSlot = undefined,
    bash_count: usize = 0,

    const width = store_module.superseded_keys;

    fn addModel(scan: *ControlScan, slot: *ExecutionSlot, binding: store_module.AttemptBinding, watch: ?store_module.Watch) void {
        const entry = &scan.models[scan.model_count];
        entry.* = .{ .binding = binding, .session = if (watch) |known| known.session else null };
        scan.model_slots[scan.model_count] = slot;
        scan.model_count += 1;
        if (scan.model_count == width) scan.flush();
    }

    fn addBash(scan: *ControlScan, slot: *ExecutionSlot, binding: store_module.ActionAttemptBinding, session: ?change_ring.Id) void {
        const entry = &scan.bashes[scan.bash_count];
        entry.* = .{ .binding = binding, .session = session };
        scan.bash_slots[scan.bash_count] = slot;
        scan.bash_count += 1;
        if (scan.bash_count == width) scan.flush();
    }

    fn flush(scan: *ControlScan) void {
        if (scan.fenced) return;
        defer scan.model_count = 0;
        defer scan.bash_count = 0;
        const through = scan.run.shared.store.supersededSince(scan.since, scan.models[0..scan.model_count], scan.bashes[0..scan.bash_count]) catch |err| {
            scan.run.shared.lifecycle.fenceDispatch("control reconciliation", err);
            scan.fenced = true;
            return;
        };
        if (scan.through == null) scan.through = through;
        for (scan.models[0..scan.model_count], scan.model_slots[0..scan.model_count]) |*model, slot| {
            if (model.control) |*control| cancelSupersededTransfer(scan.run, scan.workspace, slot, control);
        }
        for (scan.bashes[0..scan.bash_count], scan.bash_slots[0..scan.bash_count]) |*found, slot| {
            if (found.control) |*control| stopSupersededBash(scan.run, scan.workspace, slot, control);
        }
    }
};

fn reconcileControlsSince(run: *Run, workspace: *Workspace) void {
    var scan: ControlScan = .{ .run = run, .workspace = workspace, .since = run.controls_through };
    inline for (.{ .model_preparing, .model_authenticating, .model_refreshing, .model_failure_preparing, .launching, .provider, .bash_preparing, .bash, .bash_quiet }) |kind| {
        var walk = run.slots.each(kind);
        while (walk.next()) |slot| {
            if (scan.fenced) return;
            switch (slot.*) {
                .model_preparing => |*active| scan.addModel(slot, active.binding, active.watch),
                .model_authenticating => |*active| if (!active.cancelled) scan.addModel(slot, active.owner.binding, active.owner.watch),
                .model_refreshing => |*active| if (!active.cancelled) scan.addModel(slot, active.owner.binding, active.owner.watch),
                .model_failure_preparing => |*active| scan.addModel(slot, active.owner.binding, active.owner.watch),
                .provider => |*active| scan.addModel(slot, active.owner.binding, active.owner.watch),
                .bash_preparing => |*active| scan.addBash(slot, active.attempt.binding, if (active.admitted) |admitted| admitted.session else null),
                .bash => |*active| scan.addBash(slot, active.attempt.binding, active.session),
                .free, .bash_prepared_cleanup, .named_scratch => {},
            }
        }
    }
    scan.flush();
    if (!scan.fenced) run.controls_through = scan.through orelse run.controls_through;
}

fn cancelSupersededTransfer(run: *Run, workspace: *Workspace, slot: *ExecutionSlot, control: *const store_module.SupersedingControl) void {
    run.shared.probes.traceOperationControl("effect_stop_requested", control.command_key.slice(), slotBinding(slot).?.model);
    releaseSlot(run, workspace, slot, .superseded);
}

fn stopSupersededBash(run: *Run, workspace: *Workspace, slot: *ExecutionSlot, control: *const store_module.SupersedingControl) void {
    switch (slot.*) {
        .bash_preparing => {
            run.shared.probes.traceActionControl("effect_stop_requested", control.command_key.slice(), slot.bash_preparing.attempt.binding);
            const cleanup = takeBashPreparing(slot, workspace);
            settleActionFailure(slot, .cancelled, "Bash was stopped before launch.");
            discardBashResources(run, slot, cleanup);
        },
        .bash => |*active| {
            if (active.stop_accepted) return;
            active.stop_accepted = true;
            run.shared.probes.traceActionControl("effect_stop_requested", control.command_key.slice(), active.attempt.binding);
            const action = changeBash(run, slot, bash.Execution.requestStop, .{std.Io.Clock.Timestamp.now(run.shared.io, .awake)});
            run.shared.store.revokeActionSender(active.attempt.binding) catch |err| {
                _ = failBash(run, slot, "Bash sender retirement", err);
            };
            run.shared.probes.traceActionControlOutcome(
                "lifecycle_action_attempted",
                control.command_key.slice(),
                action.attempted,
                action.signal_failed,
                active.attempt.binding,
            );
        },
        else => unreachable,
    }
}

test "an execution slot is sized for a model Attempt, not for Bash" {
    const model = @max(@sizeOf(ProviderSlot), @sizeOf(ModelAuthenticatingSlot), @sizeOf(ModelRefreshingSlot));
    try std.testing.expect(@sizeOf(ExecutionSlot) <= model + @alignOf(ExecutionSlot));
}

test "a waiting model call's records fit half the per-agent memory budget" {
    const records = @sizeOf(execution.CustodyRecord) + @sizeOf(SlotTable.Entry) + @sizeOf(model_adapter.HistoryMemos.Entry) +
        @sizeOf(turn_states_module.TurnStates.Entry);
    try std.testing.expect(records <= memory_budget.per_agent / 2);
}

test "zeroed pages are free slots and empty Turn and history memo entries" {
    const slots = try mapZeroed(SlotTable.Entry, 3);
    defer unmapZeroed(slots);
    const table: SlotTable = .of(slots);
    try std.testing.expectEqual(@as(usize, 0), table.occupied);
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
    inline for (.{ .launching, .provider, .model_preparing, .model_authenticating, .model_refreshing, .model_failure_preparing }) |kind| {
        var walk = active.run.slots.each(kind);
        while (walk.next()) |slot| if (slotBinding(slot).?.model.operation_id == operation_id) return true;
    }
    return false;
}

fn activeActionContains(context: *const anyopaque, action_id: u64) bool {
    const active: *const NativeTurn = @ptrCast(@alignCast(context));
    if (active.run.mcp_tools.contains(action_id)) return true;
    if (active.mcp.contains(action_id)) return true;
    if (active.images) |images| if (images.contains(action_id)) return true;
    if (active.watches) |watches| if (watches.contains(action_id)) return true;
    if (active.timers) |timers| if (timers.contains(action_id)) return true;
    inline for (.{ .bash_preparing, .bash, .bash_quiet }) |kind| {
        var walk = active.run.slots.each(kind);
        while (walk.next()) |slot| if (slotBinding(slot).?.action.action_id == action_id) return true;
    }
    return false;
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
            const slot = run.slots.at(token);
            if (shelfOf(slot) != .bash_quiet or slot.bash.execution.due(now)) continue;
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
    if (now.raw.nanoseconds < run.quiet_deadline_ns) return false;
    run.quiet_deadline_ns = std.math.maxInt(u64);
    var made_progress = false;
    var walk = run.slots.each(.bash_quiet);
    while (walk.next()) |slot| {
        if (slot.bash.execution.due(now)) {
            made_progress = serviceBashGathering(run, slot, workspace, checks) or made_progress;
        } else lowerQuietDeadline(run, slot);
    }
    return made_progress;
}

fn lowerQuietDeadline(run: *Run, slot: *const ExecutionSlot) void {
    run.quiet_deadline_ns = @min(run.quiet_deadline_ns, slot.bash.execution.deadlineNs());
}

fn changeBash(run: *Run, slot: *ExecutionSlot, comptime method: anytype, args: anytype) @typeInfo(@TypeOf(method)).@"fn".return_type.? {
    const Change = struct {
        args: @TypeOf(args),
        result: @typeInfo(@TypeOf(method)).@"fn".return_type.? = undefined,

        fn apply(change: *@This(), changed: *ExecutionSlot) void {
            change.result = @call(.auto, method, .{changed.bash.execution} ++ change.args);
        }
    };
    var change: Change = .{ .args = args };
    run.slots.update(slot, &change, Change.apply);
    if (shelfOf(slot) == .bash_quiet) lowerQuietDeadline(run, slot);
    return change.result;
}

fn startBashGroupScan(run: *Run, wake: *std.Io.Event) ?std.Thread {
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
        made_progress = changeBash(run, slot, bash.Execution.answerGroupCheck, .{ answer.alone, std.Io.Clock.Timestamp.now(run.shared.io, .awake) }) or made_progress;
    }
    return made_progress;
}

fn serviceBashGathering(run: *Run, slot: *ExecutionSlot, workspace: *Workspace, checks: *BashGroupChecks) bool {
    var made_progress = serviceBash(run, slot, workspace);
    if (slot.* != .bash) return made_progress;
    const check = slot.bash.execution.owedGroupCheck() orelse return made_progress;
    if (run.bash_groups) |scanner| if (scanner.ask(@intCast(slotToken(slot).?.index), check)) {
        changeBash(run, slot, bash.Execution.askedGroupCheck, .{});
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
            made_progress = changeBash(run, owner, bash.Execution.answerGroupCheck, .{ is_alone, answered }) or made_progress;
        }
        return made_progress;
    }
};

fn serviceBash(run: *Run, slot: *ExecutionSlot, workspace: *Workspace) bool {
    var made_progress = false;
    switch (slot.*) {
        .bash => |*active| {
            const service = changeBash(run, slot, bash.Execution.service, .{ bashScratch(run), @as([]u8, &workspace.bash_window) });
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
                if (service.leader_observed == .open_pipes) reachAction(run, .action_bash_exit_observed, active.attempt.binding);
            }
            if (service.fault) |err| {
                made_progress = failBash(run, slot, "Bash process service", err) or made_progress;
            }
            if (active.delivery == .open and service.retired) {
                completeBash(run, slot);
                made_progress = true;
            }
            if (active.delivery == .closed and service.retired) {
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

noinline fn runNextCoreAction(run: *Run, capacity: DispatchCapacity, attempts: action_attempt.Parts, mcp: *server_mcp.Calls, images: ?*server_read_image.Calls, watches: ?*server_github_pr_watch.Calls, timers: ?*server_timer.Calls) execution_turn.Admission {
    if (!coverNextCall(run)) return .retry_later;
    const work = (run.shared.store.nextCoreWork(capacity) catch |err| {
        run.shared.lifecycle.fenceDispatch("core tool selection", err);
        return .retry_later;
    }) orelse return .no_work;
    return switch (work) {
        .mcp => |call| mcp.admit(attempts, toolResults(run), run.settings.mcp_servers, call),
        .read_image => |call| if (images) |calls| calls.admit(attempts, toolResults(run), call) else .retry_later,
        .github_pr_watch => |call| if (watches) |calls| calls.admit(attempts, toolResults(run), call) else .retry_later,
        .timer => |call| if (timers) |calls| calls.admit(attempts, run.shared.allocator, run.shared.io, call) else .retry_later,
        .auto_deny => |decision| runMessageDecline(run, decision.action_id, decision.session.slice()),
        .unavailable_arguments => |call| runUnavailableArguments(run, call),
        .action => |*input| switch (input.tool) {
            .find_tools => runFindTools(run, input),
            .message_agent => runMessageAgent(run, input),
            .stop_action => runStopAction(run, input),
            .read_transcript => runCoreRead(run, input, run.shared.store, read_transcript),
            .search_sessions => runCoreRead(run, input, run.shared.store, search_sessions),
            .list_mcp_servers, .configure_mcp_server => run.mcp_tools.admit(attempts, run.shared.allocator, run.shared.io, run.settings.mcp_management, input),
            .list_models => runCoreRead(run, input, run, ListModels),
            .curr_time => runCoreRead(run, input, run, CurrentTime),
            .start_agent => runStartAgent(run, input),
            .skill => runSkill(run, input),
        },
    };
}

noinline fn runUnavailableArguments(run: *Run, call: store_module.ReadyAction) execution_turn.Admission {
    run.shared.store.resolveAction(call, .spawn_failed, store_module.unavailable_arguments_text, run.shared.probes.storeFaults(.action_result)) catch |err| {
        run.shared.lifecycle.fenceDispatch("unavailable call arguments", err);
        return .retry_later;
    };
    return .admitted;
}

noinline fn runMessageDecline(run: *Run, action_id: u64, session: []const u8) execution_turn.Admission {
    var command: protocol.PermissionDecisionCommand = .{ .action_id = action_id, .decision = .deny };
    command.session.set(session) catch unreachable;
    const key = std.fmt.bufPrint(&command.key.bytes, "rui.core/message-decline/{d}", .{action_id}) catch unreachable;
    command.key.len = key.len;
    switch (run.shared.store.declineForMessage(&command, run.shared.probes.storeFaults(.action_result))) {
        .accepted, .rejected, .conflict => return .admitted,
        .infrastructure_failure => {
            run.shared.lifecycle.fenceDispatch("Message approval decline", error.CanonicalStoreFailure);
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
        if (err != error.OutOfMemory) run.shared.lifecycle.fenceDispatch("core tool input", err);
        return .retry_later;
    };
    _ = store.postAgentMessage(input.binding, message.id.slice(), message.text, run.shared.probes.storeFaults(.action_result)) catch |err| switch (err) {
        error.StaleActionAttemptBinding => return .admitted,
        else => {
            run.shared.lifecycle.fenceDispatch("core tool command", err);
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
            run.shared.lifecycle.fenceDispatch("find_tools core command", err);
            return .retry_later;
        },
    };
    const report: ?[]const u8 = if (call.reloads()) findToolsReload(run, arena.allocator()) catch return .retry_later else null;
    find_tools.settle(run.shared.store, input, &call, report, arena.allocator(), run.shared.probes.storeFaults(.action_result)) catch |err| switch (err) {
        error.OutOfMemory => return .retry_later,
        error.StaleActionAttemptBinding => return .admitted,
        else => {
            run.shared.lifecycle.fenceDispatch("find_tools core command", err);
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
            run.shared.lifecycle.fenceDispatch(@tagName(input.tool), err);
            return .retry_later;
        },
    };
    return .admitted;
}

const CurrentTime = struct {
    fn run(state: *Run, arena: std.mem.Allocator, input: *const store_module.CoreActionInput, faults: store_module.Faults) !void {
        const storage = state.shared.store;
        if (input.arguments.reference.length > 256) return invalid(storage, input, faults);
        const args = try arena.alloc(u8, @intCast(input.arguments.reference.length));
        try storage.readCoreArguments(input, args);
        _ = std.json.parseFromSliceLeaky(struct {}, arena, args, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return invalid(storage, input, faults),
        };
        var buf: [64]u8 = undefined;
        const now = std.Io.Clock.real.now(state.shared.io).toSeconds();
        const result = @import("codecs/responses_clock.zig").answer(now, &buf);
        _ = try storage.succeedCoreCall(input.binding, result, faults);
    }

    fn invalid(storage: *store_module.Store, input: *const store_module.CoreActionInput, faults: store_module.Faults) !void {
        _ = try storage.failCoreCall(input.binding, "Expected an empty object.", faults);
    }
};

const ListModels = struct {
    fn run(run_state: *Run, arena: std.mem.Allocator, input: *const store_module.CoreActionInput, faults: store_module.Faults) !void {
        const store = run_state.shared.store;
        const request = (try read(store, arena, input)) orelse {
            _ = try store.failCoreCall(input.binding, "Use an optional connection name or model ID, and an optional boolean refresh.", faults);
            return;
        };
        const query: ModelLists.Query = if (request.model) |id| .{ .model = id } else .{ .connection = request.connection orelse input.calling_connection };
        const lists = run_state.shared.model_lists;
        const receipt = lists.request(if (request.refresh) .{ .manual = switch (query) {
            .connection => |name| name,
            .model => null,
        } } else .use);
        if (receipt.wake) run_state.shared.lifecycle.wakeDispatch();
        var out: std.Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("{");
        const snapshot = try lists.capture(arena, .{ .discovery = query });
        const facts = try store.readModelCatalog(arena, try snapshot.selection(arena));
        _ = try snapshot.write(&out.writer, facts, run_state.shared.usage);
        try out.writer.writeAll(",\"presets\":[");
        for (run_state.settings.presets, 0..) |preset, index| {
            if (index != 0) try out.writer.writeByte(',');
            try std.json.Stringify.encodeJsonString(preset.name, .{}, &out.writer);
        }
        try out.writer.writeAll("]}");
        _ = try store.succeedCoreCall(input.binding, out.written(), faults);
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
            run.shared.lifecycle.fenceDispatch("stop_action core command", err);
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
            run.shared.lifecycle.fenceDispatch("skill core input", err);
            return .retry_later;
        };
        break :checked tools.core_tools.checkSkill(arena, bytes, &request) catch return .retry_later;
    };
    const captured: store_module.CapturedSkill = if (check == .rejected)
        .{ .failed = .{ .code = .skills_unavailable, .bytes = check.rejected } }
    else
        session_skills.capture(arena, run.shared.allocator, run.shared.io, run.shared.store, input.session.slice(), &request, run.settings.bash_facts.home) catch |err| {
            if (err != error.OutOfMemory) run.shared.lifecycle.fenceDispatch("skill capture", err);
            return .retry_later;
        };
    _ = run.shared.store.settleSkillTool(input.binding, arena, &captured, run.shared.probes.storeFaults(.action_result)) catch |err| switch (err) {
        error.StaleActionAttemptBinding => return .admitted,
        error.OutOfMemory => return .retry_later,
        else => {
            run.shared.lifecycle.fenceDispatch("skill core settlement", err);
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
            run.shared.lifecycle.fenceDispatch("core tool input", err);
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
        const saved = run.shared.store.modelConnectionChoice(input.session.slice(), model) catch |err| return startAgentReadFailure(run.shared.lifecycle, err);
        if (run.shared.model_lists.request(.use).wake) run.shared.lifecycle.wakeDispatch();
        const snapshot = run.shared.model_lists.capture(arena, .{ .discovery = .{ .model = model } }) catch return .retry_later;
        const need = snapshot.selection(arena) catch return .retry_later;
        const facts = run.shared.store.readModelCatalog(arena, need) catch |err| return startAgentReadFailure(run.shared.lifecycle, err);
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
    const parent_skills = run.shared.store.readSkills(arena, input.session.slice()) catch |err| return startAgentReadFailure(run.shared.lifecycle, err);
    const prepared = session_skills.prepareCreation(arena, run.shared.allocator, run.shared.io, parent_skills.workspace.slice(), run.settings.bash_facts.home, .{ .bytes = start.task }) catch return .retry_later;
    _ = run.shared.store.startAgentWithChoice(input.binding, input.session.slice(), start.task, start.attached, &start.configuration, committed, prepared.initial, if (prepared.captured) |*value| value else null, choice, run.shared.probes.storeFaults(.action_result)) catch |err| switch (err) {
        error.StaleActionAttemptBinding => return .admitted,
        else => {
            run.shared.lifecycle.fenceDispatch("core tool command", err);
            return .retry_later;
        },
    };
    return .admitted;
}

fn startAgentReadFailure(lifecycle: *server_host.Lifecycle, err: anyerror) execution_turn.Admission {
    switch (err) {
        error.OutOfMemory, error.SessionNotFound => {},
        else => lifecycle.fenceDispatch("start_agent input", err),
    }
    return .retry_later;
}

test "start_agent retries allocation failure and missing parent without fencing dispatch" {
    var parts: TestParts = undefined;
    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = undefined, .store = undefined };
    parts.attach(&host, undefined);
    for ([_]anyerror{ error.OutOfMemory, error.SessionNotFound }) |err| {
        try std.testing.expectEqual(.retry_later, startAgentReadFailure(host.lifecycle, err));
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
        try served.table.set(provider_route.nameOf(.codex), .{ .endpoint = "https://example.test/v1/responses", .credential = .none });
        var host = Fixture{ .io = io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage, .model_lists = .init(io, std.testing.allocator, &served) };
        defer host.model_lists.deinit();
        var parts: TestParts = undefined;
        parts.attach(&host, undefined);
        var writer = try HostDiagnostics.open(io, tmp.dir, HostDiagnostics.default_cap_bytes);
        defer writer.close();
        host.lifecycle.attachDiagnostics(&writer);
        var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .custody = undefined };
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
        else => run.shared.lifecycle.fenceDispatch("core tool command", err),
    };
    return .admitted;
}

fn admitBashAttempt(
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
        tokens[width] = parts.custody.reserve() orelse break;
        outs[width] = &workspace.bash_lanes.at(lane).input;
        width += 1;
    }
    if (width == 0) return if (lanes.len != 0 and run.custody.dispatchCapacity(true).hasCredit()) .retry_later else .no_work;
    var admissions: [store_module.cohort_max]action_attempt.Admission = undefined;
    action_attempt.admitBash(parts, capacity, run.settings.bash_timeout_ms, bash_labels, tokens[0..width], outs[0..width], admissions[0..width]);
    var answer: execution_turn.Admission = .no_work;
    for (admissions[0..width], lanes[0..width]) |admission, lane| switch (admission) {
        .attempt => |attempt| {
            queueBashAttempt(run, workspace, lane, attempt);
            answer = .admitted;
        },
        .declined => |declined| if (answer != .admitted) {
            const own = declined.answer(.bash);
            if (own != .no_work) answer = own;
        },
    };
    startOldestBash(run, workspace);
    return answer;
}

fn queueBashAttempt(run: *Run, workspace: *Workspace, lane: u8, attempt: action_attempt.Attempt) void {
    const slot = run.slots.at(attempt.token.index);
    std.debug.assert(slot.* == .free);
    moveSlot(run, slot, .bash_preparing, .{ .attempt = attempt, .lane = lane, .admitted = workspace.bash_lanes.at(lane).input.runner.bash.watch });
    if (comptime test_pause.enabled) reachAction(run, .action_attempt_committed, attempt.binding);
}

fn startOldestBash(run: *Run, workspace: *Workspace) void {
    const found = BashLaneUses.of(run);
    const next = BashLanes.nextToPrepare(found.uses[0..found.len]) orelse return;
    prepareBashAttempt(run, workspace, found.slots[next]);
}

fn prepareBashAttempt(run: *Run, workspace: *Workspace, slot: *ExecutionSlot) void {
    const active = &slot.bash_preparing;
    active.stage = .preparing;
    const input = &workspace.bash_lanes.at(active.lane).input;
    const head = workspace.bash_lanes.head(active.lane);
    const action_binding = active.attempt.binding;
    run.shared.probes.traceAction("bash_prepare_start", action_binding);
    const arguments = run.shared.store.locate(run.shared.store.bindToRef(input.session.slice()), input.runner.bash.arguments);
    if (workspace.bash_preparation.start(
        bashScratch(run),
        run.shared.allocator,
        arguments,
        if (head) |kept| kept.of(input.runner.bash.arguments) else &.{},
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
    if (run.shared.lifecycle.launchAllowed()) startOldestBash(run, workspace);
    var free: [store_module.cohort_max]u8 = undefined;
    workspace.bash_lanes.release(freeBashLanes(run, &free));
    return progressed;
}

fn advanceBashLane(run: *Run, workspace: *Workspace, slot: *ExecutionSlot) bool {
    const active = &slot.bash_preparing;
    const prepared = &workspace.bash_lanes.at(active.lane).prepared;
    if (!run.shared.lifecycle.launchAllowed()) {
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
            var progress = workspace.bash_preparation.advance(prepared);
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
        settleActionFailure(slot, .prepare, std.fmt.comptimePrint(
            "Bash was not started: the decoded command exceeds {d} bytes. Split long content across several smaller commands.",
            .{tools.bash_max_command_bytes},
        ));
    } else if (failure.cause == error.BashStdinTooLong) {
        settleActionFailure(slot, .prepare, std.fmt.comptimePrint(
            "Bash was not started: decoded stdin exceeds {d} bytes. Split the input across smaller calls or read an existing file.",
            .{tools.bash_max_stdin_bytes},
        ));
    } else if (!canonical_failure) {
        settleActionFailure(slot, .storage_failed, "Bash preparation failed.");
    }
    if (failure.cleanup.reclaim(bashScratch(run))) |failed| {
        retainBashPreparedCleanup(run, slot, failure.cleanup, failed);
        return;
    }
    if (canonical_failure or run.shared.store.isFenced()) {
        run.shared.lifecycle.fenceDispatch("Bash canonical preparation", failure.cause);
    }
    finishCustodyNow(run, slot);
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
    finishCustodyNow(run, slot);
}

fn launchPreparedBash(run: *Run, slot: *ExecutionSlot, prepared: *bash.Prepared) void {
    const action_binding = slot.bash_preparing.attempt.binding;
    run.shared.probes.traceAction("bash_prepared", action_binding);
    if (comptime test_pause.enabled) reachAction(run, .action_before_handoff, action_binding);
    run.shared.probes.holdAt(.{ .action_launch = action_binding });
    if (!run.shared.lifecycle.launchAllowed()) {
        discardBashResources(run, slot, prepared.takeCleanup());
        return;
    }
    prepared.copyEnvironment(run.shared.environments) catch {
        settleActionFailure(slot, .prepare, "Bash was not started: the Host could not copy the Session's environment.");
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
        run.shared.lifecycle.fenceDispatch(phase, err);
        return null;
    };
}

const ParkedStep = enum { launch, wait, discard };

fn bashLaunchStep(run: *Run, slot: *ExecutionSlot, ticket: store_module.Ticket) ParkedStep {
    var ready: ?store_module.TicketTiming = null;
    const probes = run.shared.probes;
    const step = parkedLaunch(run, ticket, "Bash dispatch handoff", if (probes.hooks.observation_plan == .mixed_timing) &ready else null);
    if (ready) |at| {
        if (slot.bash_preparing.awaiting_sync != null) probes.traceTicketReady(slot.bash_preparing.attempt.binding, at);
    }
    return step;
}

fn parkedLaunch(run: *Run, ticket: store_module.Ticket, phase: []const u8, ready: ?*?store_module.TicketTiming) ParkedStep {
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
    const token = slot.bash_preparing.attempt.token;
    const action_binding = slot.bash_preparing.attempt.binding;
    run.shared.probes.traceAction("bash_durable", action_binding);
    var created: ?*bash.Execution = null;
    var refused: bash.ArgumentSizes = .{};
    switch (slot.bash_preparing.attempt.launchDurable(.effect, std.Io.Clock.Timestamp.now(run.shared.io, .awake), ticket, slot.bash_preparing.admitted, .{
        .shared = run.shared,
        .bash_facts = run.settings.bash_facts,
        .prepared = prepared,
        .created = &created,
        .scan = &run.bash_scan.usable()[0],
        .pad = &run.bash_pad,
        .refused = &refused,
    }, startBash)) {
        .started => {},
        .authority => |err| {
            run.shared.lifecycle.fenceDispatch("Bash launch authority", err);
            discardBashResources(run, slot, prepared.takeCleanup());
            return;
        },
        .handoff => |err| {
            if (created) |bash_execution| run.shared.allocator.destroy(bash_execution);
            switch (err) {
                error.BashSpawnFailed => settleActionFailure(slot, .spawn, "Bash process creation failed."),
                error.BashArgumentsTooLarge => settleArgumentsTooLarge(slot, refused),
                else => switch (result_fault.storeFailure(run.shared.store.isFenced(), err)) {
                    .fence, .unproven => run.shared.lifecycle.fenceDispatch("Bash dispatch handoff", err),
                    .unsettled => {},
                    .stopped => settleActionFailure(slot, .cancelled, "Bash was stopped before launch."),
                },
            }
            discardBashResources(run, slot, prepared.takeCleanup());
            return;
        },
    }
    const attempt = slot.bash_preparing.attempt;
    const admitted = slot.bash_preparing.admitted;
    moveSlot(run, slot, .bash, .{
        .attempt = attempt,
        .session = if (admitted) |known| known.session else null,
        .execution = created.?,
    });
    if (run.bash_ready) |set| changeBash(run, slot, watchBash, .{ set, @as(u32, @intCast(token.index)) });
    run.shared.probes.traceAction("bash_handoff_committed", action_binding);
    const deadline_ns = slot.bash.execution.deadlineNs();
    run.shared.probes.traceActionDeadline("bash_deadline_established", deadline_ns, false, action_binding);
}

fn watchBash(command: *bash.Execution, set: bash.ReadySet, token: u32) void {
    set.watch(command, token);
}

fn startBash(context: anytype) !void {
    const bash_execution = context.shared.allocator.create(bash.Execution) catch return error.BashSpawnFailed;
    errdefer context.shared.allocator.destroy(bash_execution);
    bash_execution.* = try context.prepared.launch(context.bash_facts, context.shared.lease.paths.runtimeHint(), context.refused, context.scan, context.pad);
    context.created.* = bash_execution;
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
    var reached_memory: std.heap.ArenaAllocator = .init(run.shared.allocator);
    defer reached_memory.deinit();
    const reached = reachedAgentsMd(run, reached_memory.allocator(), active.execution.session.slice(), &active.execution.named);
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

fn reachedAgentsMd(run: *Run, arena: std.mem.Allocator, session: []const u8, named: *const bash_paths.Named) []const store_module.AgentsMdCandidate {
    var out: [bash_paths.max_paths][]const u8 = undefined;
    const places = named.list(&out);
    if (places.len == 0 or !run.shared.lifecycle.launchAllowed()) return &.{};
    const io = run.shared.io;
    return (agents_md.unshown(arena, io, run.shared.store, session, places, agents_md.bashLimits(io)) catch null) orelse &.{};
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
    closed.delivery = .{ .closed = .{ .closing = closed.attempt.close(), .reclaim_at = .now(run.shared.io, .awake) } };
    moveSlot(run, slot, .bash, closed);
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
    moveSlot(run, slot, .free, {});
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
    moveSlot(run, slot, .bash_prepared_cleanup, .{
        .closing = closing,
        .cleanup = cleanup,
    });
}

noinline fn settleArgumentsTooLarge(slot: *ExecutionSlot, sizes: bash.ArgumentSizes) void {
    var message: [bash.arguments_message_bytes]u8 = undefined;
    settleActionFailure(slot, .prepare, bash.argumentsTooLargeMessage(&message, sizes));
}

const BashBeforeLaunch = enum { prepare, spawn, storage_failed, cancelled };

fn settleActionFailure(slot: *ExecutionSlot, failure: BashBeforeLaunch, result: []const u8) void {
    const code: store_module.ActionResolutionCode = switch (failure) {
        .prepare, .spawn => .spawn_failed,
        .storage_failed => .storage_failed,
        .cancelled => .cancelled,
    };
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

test "model request start requires both preparing and authenticating slots to be idle" {
    const owner: ModelPreparingSlot = .{ .token = undefined, .binding = undefined };
    const preparing: ExecutionSlot = .{ .model_preparing = owner };
    const authenticating: ExecutionSlot = .{ .model_authenticating = .{ .owner = owner } };
    var entries: [2]SlotTable.Entry = undefined;
    var run: Run = undefined;
    run.lane_count = 1;
    for ([_][]const ExecutionSlot{ &.{}, &.{preparing}, &.{authenticating}, &.{ preparing, authenticating } }) |occupied| {
        run.slots = testSlots(&entries, occupied);
        var preparation: model_adapter.Preparation = undefined;
        try std.testing.expectEqual(occupied.len == 0, run.requestStart(&preparation) != null);
    }
}

test "model request start is withheld from multi-lane runs" {
    var entries: [2]SlotTable.Entry = undefined;
    const none: []const ExecutionSlot = &.{};
    var run: Run = undefined;
    run.slots = testSlots(&entries, none);
    for ([_]u8{ 1, 2, 3 }) |lane_count| {
        run.lane_count = lane_count;
        var preparation: model_adapter.Preparation = undefined;
        try std.testing.expectEqual(lane_count == 1, run.requestStart(&preparation) != null);
    }
}

fn admitNewAttempt(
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
    const engaged = startedModel(run, lane_zero) != null;
    startOldestModel(run, lane_zero, preparation);
    const start = if (run.lane_count > 1) null else run.requestStart(preparation) orelse if (!engaged and startedModel(run, lane_zero) != null) openedStart(run, preparation) else null;
    var admissions: [store_module.cohort_max]store_module.AttemptAdmission = undefined;
    var batch: store_module.Store.ModelAdmissions = .{ .out = admissions[0..width] };
    const admitted = run.shared.store.admitModelSet(kind, faults, start, pending, &batch) catch |err| {
        pending.deinit();
        run.shared.lifecycle.fenceDispatch("Attempt admission", err);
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
        var lanes: AdmissionLanes = .{ .open = store_module.cohort_max -| (run.slots.count(.model_preparing) + run.slots.count(.model_authenticating)) };
        while (lanes.width < lanes.open) : (lanes.width += 1) {
            if (!coverNextCall(run)) break;
            lanes.tokens[lanes.width] = run.custody.reserve() orelse break;
        }
        return lanes;
    }

    const Disposition = enum { prepare, retire };

    fn settle(lanes: *const AdmissionLanes, run: *Run, admissions: []store_module.AttemptAdmission, preparation: *model_adapter.Preparation, disposition: Disposition) void {
        for (lanes.tokens[admissions.len..lanes.width]) |token| run.custody.releaseUnused(token) catch unreachable;
        for (admissions, lanes.tokens[0..admissions.len]) |*admission, token| _ = beginAdmittedAttempt(run, token, admission, preparation, disposition);
    }

    fn idle(lanes: *const AdmissionLanes, run: *Run) execution_turn.Admission {
        return if (lanes.open != 0 and run.custody.dispatchCapacity(true).hasCredit()) .retry_later else .no_work;
    }
};

fn openedStart(run: *Run, preparation: *model_adapter.Preparation) store_module.HistoricalStart {
    var start = startOf(run, preparation);
    start.opened = true;
    return start;
}

fn startOf(run: *Run, preparation: *model_adapter.Preparation) store_module.HistoricalStart {
    return .{ .view = &preparation.page, .settings = &preparation.settings, .remembered = model_adapter.remembered(&run.history_memos) };
}

fn admitRetryAttempt(
    run: *Run,
    active: store_module.ActiveOperationFilter,
    preparation: *model_adapter.Preparation,
    scanned: *bool,
    due_ms: *?u64,
) execution_turn.Admission {
    const lanes: AdmissionLanes = .reserve(run);
    if (lanes.width == 0) return lanes.idle(run);
    const width = lanes.width;
    var admissions: [store_module.cohort_max]store_module.AttemptAdmission = undefined;
    var batch: store_module.Store.ModelAdmissions = .{ .out = admissions[0..width] };
    const admitted = run.shared.store.admitRetryBatch(active, run.shared.probes.storeFaults(.attempt_admission), due_ms, &batch) catch |err| {
        run.shared.lifecycle.fenceDispatch("retry Attempt admission", err);
        lanes.settle(run, batch.items(), preparation, .retire);
        return .retry_later;
    };
    scanned.* = admitted == 0;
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
) execution_turn.Admission {
    const slot = run.slots.at(token.index);
    const started = admission.request_started;
    const binding = attachSlot(run, slot, token, &admission.permit) catch |err| {
        if (started) preparation.page.close();
        run.custody.releaseUnused(token) catch unreachable;
        run.shared.lifecycle.fenceDispatch("custody attachment", err);
        return .admitted;
    };
    if (disposition == .retire or !run.shared.lifecycle.launchAllowed()) {
        if (started) preparation.page.close();
        finishCustodyNow(run, slot);
        return .admitted;
    }
    slot.model_preparing.watch = admission.watch;
    if (!started) {
        slot.model_preparing.queued = true;
        slot.model_preparing.session = admission.session;
        startOldestModel(run, lane_zero, preparation);
        return .admitted;
    }
    std.debug.assert(laneOf(run, binding) == lane_zero);
    initModelPreparation(run, slot, binding, preparation);
    return .admitted;
}

const model_refill = store_module.cohort_max / 4;

fn modelRefillOpen(held: usize, queued: usize) bool {
    const free = store_module.cohort_max -| held;
    return free != 0 and (queued == 0 or free >= model_refill);
}

test "model admission refills in groups while calls are queued, and at once when the engine would starve" {
    const max = store_module.cohort_max;
    const cases = .{
        .{ .held = 0, .queued = 0, .open = true },
        .{ .held = 1, .queued = 0, .open = true },
        .{ .held = max - 1, .queued = 0, .open = true },
        .{ .held = max, .queued = 0, .open = false },
        .{ .held = max, .queued = max - 1, .open = false },
        .{ .held = max - 1, .queued = 1, .open = false },
        .{ .held = max - model_refill + 1, .queued = 3, .open = false },
        .{ .held = max - model_refill, .queued = 3, .open = true },
        .{ .held = 1, .queued = 1, .open = true },
    };
    inline for (cases) |case| try std.testing.expectEqual(case.open, modelRefillOpen(case.held, case.queued));
}

fn queuedModels(run: *Run) usize {
    var count: usize = 0;
    var walk = run.slots.each(.model_preparing);
    while (walk.next()) |slot| count += @intFromBool(slot.model_preparing.queued);
    return count;
}

const lane_zero: u8 = 0;

fn laneOf(run: *Run, binding: store_module.AttemptBinding) u8 {
    return store_slice.home(&binding.session, run.lane_count);
}

fn scratchOf(run: *Run, workspace: *Workspace, binding: store_module.AttemptBinding) ?*LaneScratch {
    return laneScratch(workspace, laneOf(run, binding), run.shared.probes.fails(.lane_scratch_map));
}

fn modelEngineIdle(run: *Run, lane: u8) bool {
    return startedModel(run, lane) == null and run.slots.count(.model_authenticating) == 0;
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

fn startOldestModel(run: *Run, lane: u8, preparation: *model_adapter.Preparation) void {
    if (!modelEngineIdle(run, lane)) return;
    const slot = oldestLaneModel(run, lane) orelse return;
    std.debug.assert(slot.model_preparing.queued);
    slot.model_preparing.queued = false;
    const binding = slot.model_preparing.binding;
    preparation.page.open(binding);
    startOf(run, preparation).resumeFor(&slot.model_preparing.session);
    initModelPreparation(run, slot, binding, preparation);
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
};

const LaneBegin = union(enum) { idle, done, advance: LaneRound };

fn advanceModelLanes(run: *Run, reactor: ?*provider.Reactor, workspace: *Workspace, byte_allowance: usize, item_allowance: usize) bool {
    if (run.auth_worker) |worker| {
        if (advanceCredentialWork(run, reactor.?, worker, .{ .lanes = workspace }, &workspace.listings)) return true;
        if (run.slots.count(.model_authenticating) != 0) return false;
    }
    var rounds: [store_module.max_lanes]LaneRound = undefined;
    var round_count: usize = 0;
    var progress = false;
    for (0..run.lane_count) |index| {
        const lane: u8 = @intCast(index);
        if (startedModel(run, lane) == null and oldestLaneModel(run, lane) == null) continue;
        const scratch = laneScratch(workspace, lane, run.shared.probes.fails(.lane_scratch_map)) orelse continue;
        switch (beginLaneAdvance(run, lane, &scratch.model_preparation, byte_allowance, item_allowance)) {
            .idle => {},
            .done => progress = true,
            .advance => |round| {
                rounds[round_count] = round;
                round_count += 1;
                progress = true;
            },
        }
    }
    advanceRounds(run, reactor, .{ .lanes = workspace }, &workspace.listings, rounds[0..round_count], StorePages{ .store = run.shared.store, .probes = run.shared.probes });
    return progress;
}

fn advanceModelPreparation(
    run: *Run,
    reactor: ?*provider.Reactor,
    lane: u8,
    preparation: *model_adapter.Preparation,
    requests: Requests,
    listings: *listing_slot.ListingArray(ListingWork),
    byte_allowance: usize,
    item_allowance: usize,
) bool {
    var rounds: [1]LaneRound = undefined;
    switch (beginLaneAdvance(run, lane, preparation, byte_allowance, item_allowance)) {
        .idle => return false,
        .done => return true,
        .advance => |round| rounds[0] = round,
    }
    advanceRounds(run, reactor, requests, listings, &rounds, StorePages{ .store = run.shared.store, .probes = run.shared.probes });
    return true;
}

fn beginLaneAdvance(run: *Run, lane: u8, preparation: *model_adapter.Preparation, byte_allowance: usize, item_allowance: usize) LaneBegin {
    const slot = startedModel(run, lane) orelse {
        if (oldestLaneModel(run, lane) == null or run.slots.count(.model_authenticating) != 0) return .idle;
        startOldestModel(run, lane, preparation);
        return .done;
    };
    const owner = slot.model_preparing;
    if (execution.modelDecision(.{ .preparing = .{ .launch_allowed = run.shared.lifecycle.launchAllowed() } }) == .abandon) {
        preparation.cancel();
        finishCustodyNow(run, slot);
        return .done;
    }
    run.shared.probes.traceOperation("preparation_advance_started", owner.binding);
    return .{ .advance = .{
        .preparation = preparation,
        .slot = slot,
        .owner = owner,
        .progress = preparation.advance(byte_allowance, item_allowance),
    } };
}

fn advanceRounds(
    run: *Run,
    reactor: ?*provider.Reactor,
    requests: Requests,
    listings: *listing_slot.ListingArray(ListingWork),
    rounds: []LaneRound,
    page_source: anytype,
) void {
    while (pagesNeeded(rounds)) readLanePages(page_source, rounds);
    for (rounds) |round| finishLaneAdvance(run, reactor, requests, listings, round);
}

fn pagesNeeded(rounds: []const LaneRound) bool {
    for (rounds) |round| {
        if (std.meta.activeTag(round.progress) == .read) return true;
    }
    return false;
}

const StorePages = struct {
    store: *store_module.Store,
    probes: *server_host.Probes,

    pub fn proceedSet(self: StorePages, rounds: []LaneRound) void {
        std.debug.assert(rounds.len <= store_module.max_lanes);
        var request_pages: [store_module.max_lanes]*store_module.RequestPage = undefined;
        var results: [store_module.max_lanes]anyerror!void = undefined;
        var which: [store_module.max_lanes]*LaneRound = undefined;
        var count: usize = 0;
        for (rounds) |*round| {
            if (std.meta.activeTag(round.progress) != .read) continue;
            self.probes.traceOperation("model_page_start", round.owner.binding);
            request_pages[count] = &round.preparation.page;
            which[count] = round;
            count += 1;
        }
        if (count == 0) return;
        self.store.readRequestPageSet(request_pages[0..count], results[0..count]);
        for (which[0..count], results[0..count]) |round, result| {
            if (result) |_| {
                self.probes.traceOperation("model_page_end", round.owner.binding);
                round.progress = round.preparation.proceed();
            } else |err| {
                round.progress = .{ .failed = err };
            }
        }
    }
};

fn readLanePages(page_source: anytype, rounds: []LaneRound) void {
    const Source = switch (@typeInfo(@TypeOf(page_source))) {
        .pointer => |pointer| pointer.child,
        else => @TypeOf(page_source),
    };
    if (comptime @hasDecl(Source, "proceedSet")) {
        page_source.proceedSet(rounds);
    } else {
        for (rounds) |*round| {
            if (std.meta.activeTag(round.progress) != .read) continue;
            round.progress = page_source.proceed(round.owner.binding, round.preparation);
        }
    }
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
            if (comptime test_pause.enabled) reachModel(run, .model_preparation_advanced, owner.binding);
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
            const leased = run.settings.providers.get(request.provider).?.credential.leased();
            switch (execution.modelDecision(.{ .prepared = .{ .authentication_required = leased } })) {
                .authenticate => {
                    run.shared.probes.traceOperation("model_auth_start", owner.binding);
                    moveSlot(run, slot, .model_authenticating, .{ .owner = owner });
                    _ = advanceCredentialWork(run, reactor.?, run.auth_worker.?, requests, listings);
                },
                .launch => launchPreparedRequest(run, reactor.?, slot, owner, request, null),
                else => unreachable,
            }
        },
    }
}

const AuthenticationClaim = struct { slot: *ExecutionSlot, active: *ModelAuthenticatingSlot };
const RefreshClaim = struct { slot: *ExecutionSlot, active: *ModelRefreshingSlot };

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
        queue.offerRefresh(.{ .slot = slot, .active = active }, .{ .requested = active.requested, .cancelled = active.cancelled });
    }
    for (&listings.values, listing_slot.ListingSlot.all) |*work, kind| queue.offerListing(kind, work.auth);
    switch (queue.step(worker.idle())) {
        .wait => return false,
        .take_authentication => |claim| return advanceAuthentication(run, reactor, claim, requests.of(run, claim)),
        .take_refresh => |claim| return advanceRefresh(run, reactor, claim),
        .take_listing => |kind| return advanceListingAuthentication(run, reactor, worker, kind, listings.getPtr(kind)),
        .request_sign_in => |claim| {
            claim.active.requested = true;
            worker.request(run.settings.providers.get(requests.of(run, claim).provider).?.credential.signIn().?);
        },
        .request_refresh => |claim| {
            claim.active.requested = true;
            worker.requestRefresh(claim.active.refresh);
        },
        .request_listing_sign_in => |kind| {
            listings.getPtr(kind).auth = .requested;
            worker.request(slotConnection(run, kind).?.served.credential.signIn().?);
        },
        .abandon_authentication => |claim| {
            requests.of(run, claim).deinit(run.shared.io, run.scratch_budget.?);
            finishCustodyNow(run, claim.slot);
        },
        .abandon_refresh => |claim| finishCustodyNow(run, claim.slot),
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
    finishCustodyNow(run, claim.slot);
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

fn beginForcedRefresh(run: *Run, slot: *ExecutionSlot, answered: *const AnsweredAttempt, report: failure_report.Report, refresh: providers.Credential.Refresh, response: *?provider.SealedResponse, evidence: diagnostics.Evidence) bool {
    const owner = answered.owner;
    var claim = evidence;
    if (claim.renewal != null) {
        claim.renewal = null;
        claim.dropped +|= 1;
    }
    const claimed = run.shared.store.claimModelAuthRefreshObserved(owner.binding, claim) catch |err| {
        if (err != error.SupersededByControl) run.shared.lifecycle.fenceDispatch("credential refresh claim", err);
        slot.provider.transfer.deinit();
        retireAnsweredResponse(response);
        finishCustodyNow(run, slot);
        return true;
    };
    if (!claimed) return false;
    const name = if (slot.provider.transfer.routedTurn()) |key| key.provider else null;
    slot.provider.transfer.deinit();
    retireAnsweredResponse(response);
    moveSlot(run, slot, .model_refreshing, .{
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
    const result = takeAuthentication(worker, reactor, request.provider);
    const active = claim.active;
    const slot = claim.slot;
    const decision = execution.modelDecision(.{ .authenticating = .{
        .cancelled = active.cancelled,
        .launch_allowed = run.shared.lifecycle.launchAllowed(),
        .result = if (result) |value| (if (value == .ready) .ready else .failed) else .pending,
    } });
    if (decision == .wait) return false;
    defer if (result.? == .ready) worker.finish();
    const owner = active.owner;
    switch (decision) {
        .launch => launchPreparedRequest(run, reactor, slot, owner, request, result.?.ready),
        .abandon, .settle_authentication_failure => {
            request.deinit(run.shared.io, run.scratch_budget.?);
            if (decision == .settle_authentication_failure)
                settleUnansweredFailure(run, owner.token, owner.binding, providers.leaseFailureCode(result.?.failed.err), result.?.failed.evidence, .ordinary);
            finishCustodyNow(run, slot);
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
            moveSlot(run, slot, .named_scratch, .{ .token = owner.token, .owner = retained_scratch.? });
            run.shared.lifecycle.retainDispatchFence("request scratch unlink", err);
            return;
        },
        .fence => run.shared.lifecycle.fenceDispatch("canonical request read", err),
        .settle_preparation_failure => settleUnansweredFailure(run, owner.token, owner.binding, model_adapter.preparationFailureCode(err), evidence, .ordinary),
        .abandon => {},
        else => unreachable,
    }
    finishCustodyNow(run, slot);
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
    if (!run.shared.lifecycle.launchAllowed()) {
        request.deinit(run.shared.io, run.scratch_budget.?);
        finishCustodyNow(run, slot);
        return;
    }
    var retained_response: ?named_scratch.Owner = null;
    const renewal = if (lease) |held| held.renewal else null;
    if (failedAtProviderPrepare(run, slot, token, binding, request, renewal)) return;
    const served = run.settings.providers.get(request.provider).?;
    var headers: providers.Headers = .{};
    defer headers.deinit();
    served.requestHeaders(served.endpoint, run.settings.providers.ca_file, lease, &run.credentials, &headers) catch |err| {
        request.deinit(run.shared.io, run.scratch_budget.?);
        run.shared.lifecycle.fenceDispatch("provider preparation", err);
        finishCustodyNow(run, slot);
        return;
    };
    moveSlot(run, slot, .provider, .{
        .owner = .{ .token = token, .binding = binding, .watch = owner.watch, .purpose = owner.purpose.?, .decoded = owner.decoded, .model = owner.model, .renewal = renewal },
        .rejection = served.credential.rejection(lease),
        .refusals = if (served.policy) |own| own.refusals else &.{},
    });
    run.shared.probes.traceOperation("model_preparation_released", binding);
    const active = &slot.provider;
    active.transfer.start(reactor, request, binding, .{
        .fields = headers.fields(),
        .observe_allowance = served.credential.signIn() != null,
        .timing = run.custody.modelTiming(token) catch unreachable,
        .credential = headers.takeCredential(),
        .routing = .{ .turn_id = binding.turn_id, .owner = served.credential.routingOwner(lease) },
        .faults = run.shared.probes.transferFaults(),
        .response_workspace_bytes = if (owner.purpose == .compaction) @sizeOf(PendingFailure) else 0,
    }, &retained_response) catch |err| {
        request.deinit(run.shared.io, run.scratch_budget.?);
        if (retained_response) |retained| {
            moveSlot(run, slot, .named_scratch, .{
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
        finishCustodyNow(run, slot);
        return;
    };
    if (lease) |held| if (active.transfer.allowanceEpoch()) |epoch| run.shared.usage.nameAccount(request.provider, epoch, held.accountEmail());
    run.shared.probes.noteTransferStarted();
    if (comptime test_pause.enabled) reachModel(run, .model_before_handoff, binding);
    run.shared.probes.holdAt(.{ .model_launch = binding });
    run.custody.consumeLaunchAuthority(token, .{ .model = binding }, std.Io.Clock.Timestamp.now(run.shared.io, .awake), null) catch |err| {
        active.transfer.deinit();
        stderr.print("rui: provider launch failed for operation {d}: {s}\n", .{ binding.operation_id, @errorName(err) });
        run.shared.lifecycle.fenceDispatch("dispatch handoff", err);
        finishCustodyNow(run, slot);
        return;
    };
    const ticket = launchTicket(run, &binding.session, "dispatch handoff", false) orelse {
        active.transfer.deinit();
        finishCustodyNow(run, slot);
        return;
    };
    switch (parkedLaunch(run, ticket, "dispatch handoff", null)) {
        .wait => {
            setLaunchTicket(run, slot, ticket);
            run.shared.probes.traceOperation("model_parked", binding);
        },
        .launch => handOffRequest(run, reactor, slot, ticket),
        .discard => {
            active.transfer.deinit();
            finishCustodyNow(run, slot);
        },
    }
}

fn setLaunchTicket(run: *Run, slot: *ExecutionSlot, awaited: ?store_module.Ticket) void {
    run.slots.update(slot, awaited, struct {
        fn apply(ticket: ?store_module.Ticket, changed: *ExecutionSlot) void {
            changed.provider.awaiting_sync = ticket;
        }
    }.apply);
}

fn advanceDurableLaunches(run: *Run, reactor: ?*provider.Reactor) bool {
    var moved = false;
    var walk = run.slots.each(.launching);
    while (walk.next()) |slot| {
        const ticket = slot.provider.awaiting_sync.?;
        const next = parkedLaunch(run, ticket, "dispatch handoff", null);
        if (next == .wait) continue;
        setLaunchTicket(run, slot, null);
        moved = true;
        if (next == .launch) {
            handOffRequest(run, reactor.?, slot, ticket);
        } else {
            slot.provider.transfer.deinit();
            finishCustodyNow(run, slot);
        }
    }
    return moved;
}

fn handOffRequest(run: *Run, reactor: *provider.Reactor, slot: *ExecutionSlot, ticket: store_module.Ticket) void {
    const active = &slot.provider;
    const binding = active.owner.binding;
    run.shared.probes.traceOperation("model_durable", binding);
    run.shared.store.withDispatchHandoff(
        binding,
        active.owner.watch,
        ticket,
        .{ .shared = run.shared, .reactor = reactor, .transfer = &active.transfer },
        struct {
            fn handoff(context: anytype) !void {
                try context.shared.lifecycle.withEffectLaunch(context, launch);
            }

            fn launch(context: anytype) !void {
                context.reactor.launch(context.transfer);
            }
        }.handoff,
    ) catch |err| {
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
                run.shared.lifecycle.fenceDispatch("dispatch handoff", err);
            },
            else => unreachable,
        }
        finishCustodyNow(run, slot);
        return;
    };
    run.shared.probes.traceOperation("transport_handoff_committed", binding);
}

fn completeTransfer(
    run: *Run,
    workspace: *Workspace,
    slot: *ExecutionSlot,
    completion: provider.Completion,
    pending: *SettlePending,
) void {
    const active = &slot.provider;
    const owner = active.owner;
    observeCompletion(run, active, completion);
    defer run.shared.probes.traceOperation("provider_completion_serviced", owner.binding);
    var answered_response: ?provider.SealedResponse = null;
    defer retireAnsweredResponse(&answered_response);
    const read = readErrorResponse(run, workspace, active, completion.outcome, &answered_response);
    const decision = execution.transferDecision(completion.outcome, read.error_response);
    var code_buffer: [96]u8 = undefined;
    var diagnostic_buffer: [512]u8 = undefined;
    const diagnostic = execution.quotaDetail(decision, &diagnostic_buffer);
    var evidence: diagnostics.Evidence = .{ .renewal = owner.renewal, .primary = provider_facts.classify(completion.fact, read.error_response), .capture = if (completion.outcome == .response_capture_failed) .failed else .empty };
    if (answered_response) |*response| {
        evidence.capture = retainFailedResponse(run, .{ .file = response.file, .length = response.length, .transfer = .complete }, .{
            .binding = owner.binding,
            .code = transferFailureCode(active.rejection, decision.fail, &code_buffer),
            .diagnostic = diagnostic,
            .http_status = read.http_status,
            .request_id = active.transfer.requestId(),
        });
    }
    const routed = active.transfer.routedTurn();
    switch (decision) {
        .interpret_output => return interpretTransfer(run, workspace, slot, routed, read.http_status.?, pending),
        .fence_request_source => run.shared.lifecycle.fenceDispatch("request scratch read", error.RequestScratchReadFailed),
        .fail => |failure| {
            const failed = settleEarlierFirst(run, workspace, slot, pending);
            switch (failTransfer(run, workspace, failed, completion.outcome, failure, routed, diagnostic, &answered_response, &code_buffer, evidence)) {
                .moved_on => return,
                .retire => {
                    failed.provider.transfer.deinit();
                    retireAnsweredResponse(&answered_response);
                    finishCustodyNow(run, failed);
                    return;
                },
            }
        },
    }
    active.transfer.deinit();
    retireAnsweredResponse(&answered_response);
    finishCustodyNow(run, slot);
}

fn settleEarlierFirst(run: *Run, workspace: *Workspace, slot: *ExecutionSlot, pending: *SettlePending) *ExecutionSlot {
    if (pending.len == 0) return slot;
    const index = run.slots.indexOf(slot);
    flushSettlements(run, workspace, pending);
    return run.slots.at(index);
}

fn observeCompletion(run: *Run, active: *ProviderSlot, completion: provider.Completion) void {
    if (active.transfer.allowance) |observation| {
        run.shared.usage.record(.{ .headers = observation });
        if (run.shared.probes.hooks.observe_allowance) server_host.writeAllowance(run.shared.allowance_diagnostic, observation);
    }
    run.shared.probes.traceCompletionQueue(completion.queued_after, active.owner.binding);
    if (run.settings.providers.anySignIn()) run.shared.probes.traceTransfer(&active.transfer, active.owner.binding);
}

const ErrorRead = struct { error_response: execution.ErrorResponse = .ordinary, http_status: ?u16 = null };

fn readErrorResponse(run: *Run, workspace: *Workspace, active: *ProviderSlot, outcome: transport_policy.TransferOutcome, answered_response: *?provider.SealedResponse) ErrorRead {
    const evidence = switch (outcome) {
        .transport_finished => |evidence| evidence,
        else => return .{},
    };
    if (!evidence.disposition.answered()) return .{ .http_status = evidence.http_status };
    answered_response.* = active.transfer.takeResponse();
    const response = &answered_response.*.?;
    const error_response = model_adapter.interpretErrorResponse(&workspace.decode, active.transfer.codec(), run.shared.io, response.file, response.length, evidence.http_status, active.refusals, &workspace.provider_failure);
    if (error_response == .unreadable) stderr.print("rui: provider error capture unreadable for operation {d}: {s}\n", .{ active.owner.binding.operation_id, @errorName(error_response.unreadable) });
    return .{ .error_response = error_response, .http_status = evidence.http_status };
}

fn interpretTransfer(run: *Run, workspace: *Workspace, slot: *ExecutionSlot, routed: ?provider.TurnStateKey, http_status: u16, pending: *SettlePending) void {
    switch (interpretCompletion(run, workspace, &slot.provider, http_status)) {
        .finished => |completed| finishTransfer(run, workspace, settleEarlierFirst(run, workspace, slot, pending), routed, completed, http_status),
        .settle_on => |lane| pushSettlement(run, workspace, slot, routed, lane, pending),
    }
}

fn finishTransfer(run: *Run, workspace: *Workspace, slot: *ExecutionSlot, routed: ?provider.TurnStateKey, completed: SuccessfulCompletion, http_status: u16) void {
    const owner = slot.provider.owner;
    recordModelOutcome(run.shared, routed, owner.model, completed.model);
    if (routed) |key| run.shared.store.connectionPauses().lift(key.provider.slice());
    var next = completed.next;
    switch (next) {
        .cleanup => finishCustodyNow(run, slot),
        .rejected => |*rejected| completeRejectedTransfer(run, workspace, slot, rejected, http_status),
        .named_scratch => |scratch| moveSlot(run, slot, .named_scratch, .{ .token = owner.token, .owner = scratch }),
    }
}

fn failTransfer(
    run: *Run,
    workspace: *Workspace,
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
    if (plan.pause) |name| pauseRateLimited(run, name, failure);
    const disposition = failureClass(run.settings.limits, failure.kind, failure.retry_after_ms, failure.retry_after_deadline_ms);
    const unanswered = switch (plan.settle) {
        .answered => |answered| return settleAnswered(run, workspace, slot, answered, code, diagnostic, disposition, answered_response, observation),
        .unanswered => |unanswered| unanswered,
    };
    var evidence = observation;
    const partial = active.transfer.partialResponse();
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
    workspace: *Workspace,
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
    const answered: AnsweredAttempt = .init(run, owner, &active.transfer);
    const report = workspace.provider_failure.report;
    if (plan.refresh_first and beginForcedRefresh(run, slot, &answered, report, active.rejection.refresh_once, answered_response, evidence)) return .moved_on;
    const record: store_module.ModelFailure = if (plan.rejected)
        answered.rejection(code, diagnostic.?, report)
    else
        .{ .correlated = .{ .code = code, .request_id = answered.request_id, .report = report } };
    const observed = record.withEvidence(evidence);
    if (beginOverflowFailure(run, owner, observed, disposition, &answered_response.*.?)) |pending| {
        if (!pending) return .retire;
        const response = answered_response.*.?;
        answered_response.* = null;
        active.transfer.deinit();
        moveSlot(run, slot, .model_failure_preparing, .{ .owner = owner, .response = response });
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

fn pauseRateLimited(run: *Run, name: []const u8, failure: execution.TransferFailure) void {
    const now_ms = store_module.readUnixMilliseconds(run.shared.io) catch return;
    run.shared.store.connectionPauses().pause(name, retry_policy.restUntil(.{
        .waits_ms = run.settings.limits.retry_waits_ms,
        .retry_after_ms = failure.retry_after_ms,
        .retry_after_deadline_ms = failure.retry_after_deadline_ms,
    }, now_ms));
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
    const answered: AnsweredAttempt = .{ .run = run, .owner = owner, .request_id = rejected.request_id };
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
            moveSlot(run, slot, .model_failure_preparing, .{ .owner = owner, .response = response.* });
            return;
        }
    } else settleFailure(run, owner.token, owner.binding, record, disposition);
    response.deinit();
    response_owned = false;
    finishCustodyNow(run, slot);
}

const Interpreted = union(enum) {
    finished: SuccessfulCompletion,
    settle_on: u8,
};

noinline fn interpretCompletion(run: *Run, workspace: *Workspace, active: *ProviderSlot, http_status: u16) Interpreted {
    const owner = active.owner;
    const structured_output = active.transfer.hasStructuredOutput();
    const answered: AnsweredAttempt = .init(run, owner, &active.transfer);
    var openai_model: protocol.Bounded(protocol.max_model_bytes) = .{};
    openai_model.set(active.transfer.observedModel()) catch unreachable;
    var x_openai_model: protocol.Bounded(protocol.max_model_bytes) = .{};
    x_openai_model.set(active.transfer.observedAlternateModel()) catch unreachable;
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
        .openai = openai_model.slice(),
        .alternate = x_openai_model.slice(),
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
    if (comptime test_pause.enabled) reachModel(run, .model_result_ready, owner.binding);
    run.shared.probes.holdAt(.{ .model_result = owner.binding });
    if (!run.custody.claimTerminalDelivery(owner.token)) return .{ .finished = .{ .model = .served, .next = .cleanup } };
    scratch.settlement = .{
        .source = validated.source,
        .source_length = validated.source_length,
        .metadata = scratch.metadata.file,
        .item_count = validated.item_count,
        .call_count = validated.call_count,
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
    scratch: *LaneScratch,
    owner: AttemptOwner,
    routed: ?provider.TurnStateKey,
    trace: SettlementTrace,
    bash: ?execution.CustodyToken = null,
    bash_lane: u8 = 0,
};

const SettlePending = struct {
    entries: [store_module.max_lanes]SettleEntry = undefined,
    len: usize = 0,
    lanes: std.bit_set.IntegerBitSet(store_module.max_lanes) = .empty,
};

fn settleConflicts(pending_lanes: std.bit_set.IntegerBitSet(store_module.max_lanes), lane: u8) bool {
    return pending_lanes.isSet(lane) or pending_lanes.isSet(lane_zero);
}

fn pushSettlement(run: *Run, workspace: *Workspace, slot: *ExecutionSlot, routed: ?provider.TurnStateKey, lane: u8, pending: *SettlePending) void {
    const owner = slot.provider.owner;
    std.debug.assert(!pending.lanes.isSet(lane));
    const slot_entry = &pending.entries[pending.len];
    slot_entry.* = .{
        .slot = run.slots.indexOf(slot),
        .scratch = laneScratch(workspace, lane, true).?,
        .owner = owner,
        .routed = routed,
        .trace = SettlementTrace.init(run.shared.probes, owner.binding),
    };
    pending.lanes.set(lane);
    pending.len += 1;
}

fn flushSettlements(run: *Run, workspace: *Workspace, pending: *SettlePending) void {
    const count = pending.len;
    if (count == 0) return;
    var items: [store_module.max_lanes]store_module.Store.SettleItem = undefined;
    var results: [store_module.max_lanes]store_module.BashAdmissions.Answer = undefined;
    var offered = false;
    for (pending.entries[0..count], 0..) |*entry, index| items[index] = settleItemOf(run, workspace, entry, &offered);
    run.shared.store.settleModelSuccessSet(items[0..count], results[0..count]);
    for (pending.entries[0..count], results[0..count]) |*entry, result| finishSettled(run, workspace, entry, result);
    pending.* = .{};
}

fn settleItemOf(run: *Run, workspace: *Workspace, entry: *SettleEntry, offered: *bool) store_module.Store.SettleItem {
    return .{
        .binding = entry.owner.binding,
        .output = &entry.scratch.settlement,
        .faults = run.shared.probes.storeFaults(.{ .model_output = entry.trace.storeTrace() }),
        .bash = bashReservationOf(run, workspace, entry, offered),
    };
}

fn claimBashOffer(offered: *bool) bool {
    if (offered.*) return false;
    offered.* = true;
    return true;
}

fn bashReservationOf(run: *Run, workspace: *Workspace, entry: *SettleEntry, offered: *bool) @FieldType(store_module.Store.SettleItem, "bash") {
    const probes = run.shared.probes;
    const binding = entry.owner.binding;
    const decision = run.settlementBashCapacity(entry.scratch.settlement.call_count);
    const capacity = switch (decision) {
        .offer => |value| value,
        else => {
            probes.traceOperation(@tagName(decision), binding);
            return null;
        },
    };
    if (!claimBashOffer(offered)) {
        probes.traceOperation("bash_offer_taken_in_set", binding);
        return null;
    }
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
    const parts = run.execution.attempts(run.shared.store, probes, run.settings.background_after_ms);
    entry.bash = parts.custody.reserve() orelse {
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
    entry.scratch.closeSettling();
    recordModelOutcome(run.shared, entry.routed, entry.owner.model, outcome);
    if (entry.routed) |key| run.shared.store.connectionPauses().lift(key.provider.slice());
    finishCustodyNow(run, run.slots.at(entry.slot));
}

fn settledOutcome(run: *Run, workspace: *Workspace, entry: *SettleEntry, result: store_module.BashAdmissions.Answer) ModelOutcome {
    const attempt = bashSettled(run, entry, result) catch |err| return settlementFailed(run, entry, err);
    run.shared.probes.traceOperation("model_settlement_committed", entry.owner.binding);
    if (attempt) |queued| {
        queueBashAttempt(run, workspace, entry.bash_lane, queued);
        startOldestBash(run, workspace);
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
    const settling = &entry.scratch.settling.?;
    const answered = &settling.answered;
    const rejected = settling.rejected();
    const failure = execution.SettlementFailure.of(err);
    switch (failure) {
        .superseded => run.shared.probes.traceOperation("model_settlement_superseded", entry.owner.binding),
        .contradictory => rejectContradictoryOutput(run, rejected, answered, err, settling.http_status),
        .ask_again => saveImmediateFailure(run, entry.owner.binding, answered.rejection("summary_called_tool", "the summary called a tool", .empty).withEvidence(answered.outputEvidence(.{ .provider = .unsupported_output }, settling.http_status, .inapplicable)), .{ .retryable = .{ .waits_ms = run.settings.limits.retry_waits_ms } }),
        .fence => run.shared.lifecycle.fenceDispatch("model output import", err),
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
    answered.fail(scratch.exhausted(), .empty, .ordinary, answered.outputEvidence(.{ .storage = .unavailable }, http_status, capture));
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
                retained.cleanup.cleanup(bashScratch(run)) catch continue;
                const closing = retained.closing;
                moveSlot(run, slot, .free, {});
                closing.finish();
                made_progress = true;
            },
            .named_scratch => |*retained| {
                _ = retained.owner.reclaim(run.shared.lease.paths.scratch.slice()) catch continue;
                moveSlot(run, slot, .free, {});
                made_progress = true;
            },
            else => {},
        };
    }
    return made_progress;
}

const Release = enum { shutdown, redo, superseded };

const SlotRelease = enum { keep, cancel_preparation, flag_cancelled, drop_auth_request, finish, drop_failure, drop_transfer, discard_bash, stop_bash };

fn slotRelease(kind: std.meta.Tag(ExecutionSlot), why: Release, awaiting_sync: bool) SlotRelease {
    return switch (kind) {
        .free, .bash_prepared_cleanup, .named_scratch => .keep,
        .model_preparing => .cancel_preparation,
        .model_authenticating => if (why == .shutdown) .drop_auth_request else .flag_cancelled,
        .model_refreshing => if (why == .shutdown) .finish else .flag_cancelled,
        .model_failure_preparing => .drop_failure,
        .provider => if (why != .redo or awaiting_sync) .drop_transfer else .keep,
        .bash_preparing => .discard_bash,
        .bash => if (why == .shutdown) .stop_bash else .keep,
    };
}

test "a redo lets go only of work not yet launched, and a shutdown of everything" {
    try std.testing.expectEqual(SlotRelease.drop_transfer, slotRelease(.provider, .superseded, false));
    try std.testing.expectEqual(SlotRelease.drop_transfer, slotRelease(.provider, .superseded, true));
    try std.testing.expectEqual(SlotRelease.flag_cancelled, slotRelease(.model_authenticating, .superseded, false));
    try std.testing.expectEqual(SlotRelease.flag_cancelled, slotRelease(.model_refreshing, .superseded, false));
    try std.testing.expectEqual(SlotRelease.keep, slotRelease(.bash, .redo, false));
    try std.testing.expectEqual(SlotRelease.stop_bash, slotRelease(.bash, .shutdown, false));
    try std.testing.expectEqual(SlotRelease.keep, slotRelease(.provider, .redo, false));
    try std.testing.expectEqual(SlotRelease.drop_transfer, slotRelease(.provider, .redo, true));
    try std.testing.expectEqual(SlotRelease.drop_transfer, slotRelease(.provider, .shutdown, false));
    try std.testing.expectEqual(SlotRelease.flag_cancelled, slotRelease(.model_authenticating, .redo, false));
    try std.testing.expectEqual(SlotRelease.drop_auth_request, slotRelease(.model_authenticating, .shutdown, false));
    try std.testing.expectEqual(SlotRelease.flag_cancelled, slotRelease(.model_refreshing, .redo, false));
    try std.testing.expectEqual(SlotRelease.finish, slotRelease(.model_refreshing, .shutdown, false));
    try std.testing.expectEqual(SlotRelease.discard_bash, slotRelease(.bash_preparing, .redo, false));
}

fn releaseSlots(run: *Run, workspace: *Workspace, why: enum { shutdown, redo }) void {
    workspace.model_admission.deinit();
    const release: Release = switch (why) {
        .shutdown => .shutdown,
        .redo => .redo,
    };
    var dropped: usize = 0;
    for (run.slots.entries()) |*entry| {
        if (slotReleaseFor(&entry.slot, release) == .drop_transfer) dropped += 1;
        releaseSlot(run, workspace, &entry.slot, release);
    }
    if (dropped != 0) reportDroppedStreams(run, release, dropped);
}

fn slotHome(run: *Run, slot: *const ExecutionSlot) ?u8 {
    const binding = slotBinding(slot) orelse return null;
    return switch (binding) {
        .model => |model| run.shared.store.homeOf(&model.session),
        .action => |action| run.shared.store.homeOf(&action.session),
    };
}

fn releaseLost(run: *Run, workspace: *Workspace, lost: store_module.LostLanes) void {
    workspace.model_admission.deinit();
    var dropped: usize = 0;
    for (run.slots.entries()) |*entry| {
        const home = slotHome(run, &entry.slot) orelse continue;
        if (!lost.isSet(home)) continue;
        if (slotReleaseFor(&entry.slot, .redo) == .drop_transfer) dropped += 1;
        releaseSlot(run, workspace, &entry.slot, .redo);
    }
    if (dropped != 0) reportDroppedStreams(run, .redo, dropped);
}

fn reportDroppedStreams(run: *Run, why: Release, dropped: usize) void {
    if (why == .shutdown) if (run.shared.lifecycle.retainedCause()) |cause| {
        stderr.print("rui: dropped {d} live model streams on shutdown after {s} failure: {s}\n", .{ dropped, cause.phase.slice(), cause.detail.slice() });
        return;
    };
    stderr.print("rui: dropped {d} live model streams on {s}\n", .{ dropped, @tagName(why) });
}

fn slotReleaseFor(slot: *const ExecutionSlot, why: Release) SlotRelease {
    const awaiting_sync = switch (slot.*) {
        .provider => |*active| active.awaiting_sync != null,
        else => false,
    };
    return slotRelease(std.meta.activeTag(slot.*), why, awaiting_sync);
}

fn releaseSlot(run: *Run, workspace: *Workspace, slot: *ExecutionSlot, why: Release) void {
    defer releaseIdleLanes(run, workspace);
    switch (slotReleaseFor(slot, why)) {
        .keep => {},
        .cancel_preparation => {
            if (!slot.model_preparing.queued) scratchOf(run, workspace, slot.model_preparing.binding).?.model_preparation.cancel();
            finishCustodyNow(run, slot);
        },
        .flag_cancelled => switch (slot.*) {
            .model_authenticating => |*active| active.cancelled = true,
            .model_refreshing => |*active| active.cancelled = true,
            else => unreachable,
        },
        .drop_auth_request => {
            scratchOf(run, workspace, slot.model_authenticating.owner.binding).?.model_preparation.request.deinit(run.shared.io, run.scratch_budget.?);
            finishCustodyNow(run, slot);
        },
        .finish => finishCustodyNow(run, slot),
        .drop_failure => {
            slot.model_failure_preparing.deinit();
            finishCustodyNow(run, slot);
        },
        .drop_transfer => {
            slot.provider.transfer.deinit();
            finishCustodyNow(run, slot);
        },
        .discard_bash => discardBashResources(run, slot, takeBashPreparing(slot, workspace)),
        .stop_bash => changeBash(run, slot, bash.Execution.requestInfrastructureShutdown, .{std.Io.Clock.Timestamp.now(run.shared.io, .awake)}),
    }
}

fn shutdownExecution(run: *Run, workspace: *Workspace) void {
    releaseSlots(run, workspace, .shutdown);
    if (comptime test_pause.enabled) run.shared.probes.reach(.host_shutdown_signalled, .{});
    var retained_cleanup_at = std.Io.Clock.Timestamp.now(run.shared.io, .awake);
    while (run.slots.occupied != 0) {
        run.shared.lifecycle.resetDispatchWake();
        var made_progress = advanceBash(run, workspace, .now(run.shared.io, .awake));
        const now = std.Io.Clock.Timestamp.now(run.shared.io, .awake);
        made_progress = advanceRetainedCleanup(run, now, &retained_cleanup_at) or made_progress;
        if (!made_progress) awaitDispatchWake(run, 100);
    }
}

fn runsBash(slots: *const SlotTable) bool {
    return slots.count(.bash_preparing) + slots.count(.bash) + slots.count(.bash_quiet) != 0;
}

const AnsweredAttempt = struct {
    run: *Run,
    owner: AttemptOwner,
    request_id: protocol.Bounded(256),

    fn init(run: *Run, owner: AttemptOwner, transfer: *const provider.Transfer) AnsweredAttempt {
        var request_id: protocol.Bounded(256) = .{};
        request_id.set(transfer.requestId()) catch unreachable;
        return .{ .run = run, .owner = owner, .request_id = request_id };
    }

    fn fail(self: *const AnsweredAttempt, code: []const u8, report: failure_report.Report, disposition: store_module.ModelFailureClass, evidence: diagnostics.Evidence) void {
        settleFailure(self.run, self.owner.token, self.owner.binding, .{ .correlated = .{
            .code = code,
            .request_id = self.request_id,
            .report = report,
            .evidence = evidence,
        } }, disposition);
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
    finishCustodyNow(run, slot);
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
    if (!run.custody.claimTerminalDelivery(token)) return;
    saveImmediateFailure(run, binding, failure, disposition);
}

fn saveImmediateFailure(run: *Run, binding: store_module.AttemptBinding, failure: store_module.ModelFailure, disposition: store_module.ModelFailureClass) void {
    const settled = run.shared.store.settleModelAttemptFailurePrepared(binding, failure, disposition, run.shared.probes.storeFaults(.model_failure), null) catch |err| {
        if (err != error.SupersededByControl) run.shared.lifecycle.fenceDispatch("model failure save", err);
        return;
    };
    if (!settled) run.shared.lifecycle.fenceDispatch("model failure preparation", error.MissingOverflowPreparation);
}

fn beginOverflowFailure(
    run: *Run,
    owner: AttemptOwner,
    failure: store_module.ModelFailure,
    disposition: store_module.ModelFailureClass,
    response: *provider.SealedResponse,
) ?bool {
    if (owner.purpose != .compaction or disposition != .context_overflow) return null;
    if (!run.custody.claimTerminalDelivery(owner.token)) return false;
    const settled = run.shared.store.settleModelAttemptFailurePrepared(owner.binding, failure, disposition, run.shared.probes.storeFaults(.model_failure), null) catch |err| {
        if (err != error.SupersededByControl) run.shared.lifecycle.fenceDispatch("model failure save", err);
        return false;
    };
    if (settled) return false;
    response.state(PendingFailure).init(owner.binding.operation_id, failure);
    return true;
}

fn advancePendingFailure(run: *Run) bool {
    const slot = run.slots.first(.model_failure_preparing) orelse return false;
    run.slots.requeue(slot);
    const active = &slot.model_failure_preparing;
    const owner = active.owner;
    const pending = active.response.state(PendingFailure);
    if (!run.shared.lifecycle.launchAllowed()) {
        active.deinit();
        finishCustodyNow(run, slot);
        return true;
    }
    if (!pending.floor.ready) {
        _ = run.shared.store.advanceHistoryFloorFor(&owner.binding.session, &pending.floor) catch |err| {
            if (err != error.SupersededByControl) run.shared.lifecycle.fenceDispatch("overflow floor preparation", err);
            active.deinit();
            finishCustodyNow(run, slot);
        };
        return true;
    }
    const settled = run.shared.store.settleModelAttemptFailurePrepared(
        owner.binding,
        pending.value(),
        .context_overflow,
        run.shared.probes.storeFaults(.model_failure),
        &pending.floor.prepared.?,
    ) catch |err| {
        if (err != error.SupersededByControl) run.shared.lifecycle.fenceDispatch("model failure save", err);
        active.deinit();
        finishCustodyNow(run, slot);
        return true;
    };
    if (settled) {
        active.deinit();
        finishCustodyNow(run, slot);
    } else {
        pending.floor.deinit();
        pending.floor.init(owner.binding.operation_id);
    }
    return true;
}

fn finishCustodyNow(run: *Run, slot: *ExecutionSlot) void {
    const traced = if (run.shared.probes.hooks.phase_trace) run.custody.binding(slotToken(slot).?) catch unreachable else null;
    switch (slot.*) {
        .bash_preparing => |*active| {
            const closing = active.attempt.close();
            moveSlot(run, slot, .free, {});
            closing.finish();
        },
        else => moveSlot(run, slot, .free, {}),
    }
    if (traced) |binding| switch (binding) {
        .model => |model| run.shared.probes.traceOperation("cleanup_completed", model),
        .action => |action| run.shared.probes.traceAction("cleanup_completed", action),
    };
}

test "model retry and inactivity defaults match the owning resource contract" {
    try std.testing.expectEqual([3]u64{ 2_000, 4_000, 8_000 }, retry_policy.default_waits_ms);
    try std.testing.expectEqual(@as(u64, 4), retry_policy.maximum_attempts);
    try std.testing.expectEqual(@as(i64, 5 * 60), (Limits{}).provider_inactivity_seconds);
}

test "authentication handoff borrows the sole credential lease and releases it once" {
    const credentials = @import("codex_credentials.zig");
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(io, "private", .{
        .permissions = .fromMode(0o700),
    });
    private.close(io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/private/auth", .{root[0..root_len]});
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
    try record.account_id.set("test-account");
    try record.id_token.set("aaa.bbb.ccc");
    try record.access_token.set("aaa.bbb.ccc");
    try record.refresh_token.set("test-refresh");
    var worker = AuthWorker{ .io = io };
    const scratch = try std.testing.allocator.create(credentials.Scratch);
    defer std.testing.allocator.destroy(scratch);
    try credentials.install(path, &record, null, scratch);
    try credentials.leaseInto(path, &worker.credential, scratch);
    worker.state = .ready;
    defer if (worker.state == .ready or worker.state == .in_use) worker.credential.release();
    const borrowed = worker.take().?.ready;
    try std.testing.expect(borrowed == &worker.credential);
    try std.testing.expect(worker.take() == null);
    try std.testing.expectEqualStrings("test-refresh", borrowed.record.refresh_token.slice());
    worker.finish();
    try std.testing.expect(worker.state == .idle);
    worker.request(.{ .path = path, .wire = .codex_device });
    try std.testing.expect(worker.state == .requested);
    var next: credentials.Lease = undefined;
    try credentials.leaseInto(path, &next, scratch);
    next.release();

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
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody, .auth_worker = &worker };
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
        var slot_entries: [1]SlotTable.Entry = undefined;
        run.slots = testSlots(&slot_entries, &.{.{ .model_authenticating = .{
            .owner = .{ .token = token, .binding = binding },
            .cancelled = true,
        } }});
        const slot = run.slots.at(0);
        defer if (slot.* == .model_authenticating) request.deinit(io, run.scratch_budget.?);
        var reactor: provider.Reactor = undefined;
        worker.state = .{ .requested = .{ .acquire = .{ .path = path, .wire = .codex_device } } };
        try std.testing.expect(!advanceAuthentication(&run, &reactor, .{ .slot = slot, .active = &slot.model_authenticating }, &request));
        try std.testing.expect(slot.* == .model_authenticating);
        try std.testing.expectEqual(@as(u64, 4), host.scratch_used.load(.acquire));
        try std.testing.expect(execution_state.custody.reserve() == null);
        if (ready) {
            try credentials.leaseInto(path, &worker.credential, scratch);
            worker.state = .ready;
        } else worker.state = .{ .failed = .{ .err = error.AuthenticationFailed } };
        try std.testing.expect(advanceAuthentication(&run, &reactor, .{ .slot = slot, .active = &slot.model_authenticating }, &request));
        try std.testing.expect(slot.* == .free);
        try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
        try std.testing.expect(worker.state == .idle);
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
            .endpoint = "http://127.0.0.1:1/backend-api/codex/responses",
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
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .custody = undefined };
        run.credentials = .{ .allocator = std.testing.allocator, .io = io };
        defer run.credentials.deinit();
        var states: turn_states_module.PerConnection = undefined;
        try states.init(&names, &host.usage, 1);
        defer states.deinit();
        try states.grow(1);
        var endpoints: connection_names.NameArray([]const u8) = .{};
        try endpoints.set(names[0], served.get(names[0]).?.endpoint);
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
            worker.state = .{ .failed = .{ .err = err } };
            try std.testing.expect(advanceListingAuthentication(&run, &reactor, &worker, kind, &work));
            try std.testing.expectEqualDeep(old_fact, host.usage.fact(names[0]));
        }
        work.auth = .requested;
        worker.state = .{ .failed = .{ .err = error.SignedOut } };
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
                var worker: AuthWorker = .{ .io = io, .state = .{ .failed = .{ .err = err, .evidence = observation } } };
                var run: Run = .{
                    .shared = testing_parts.sharedOf(&host),
                    .settings = testing_parts.settingsOf(&host),
                    .execution = &execution_state,
                    .custody = &execution_state.custody,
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
                var entries: [1]SlotTable.Entry = undefined;
                run.slots = testSlots(&entries, &.{if (refreshing) .{ .model_refreshing = .{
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
    defer if (worker.state == .ready or worker.state == .in_use) worker.credential.release();

    const models_url = "http://127.0.0.1:1/v1/models";
    var served: providers.Providers = .{};
    served.table.set(provider_route.nameOf(.codex), .{ .endpoint = "http://127.0.0.1:1/responses", .credential = .{ .chatgpt_device = .{ .path = path, .refresh = .synthetic } } }) catch unreachable;
    served.table.set(provider_route.nameOf(.chatgpt), .{ .endpoint = "http://127.0.0.1:1/v1/responses", .credential = .{ .chatgpt_plan = .{ .path = path, .refresh = .{ .fixture_endpoint = "http://127.0.0.1:1/token" } } }, .list = .chatgpt_plan }) catch unreachable;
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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody, .auth_worker = &worker };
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
    var slot_entries: [1]SlotTable.Entry = undefined;
    run.slots = testSlots(&slot_entries, &.{waiting});

    _ = host.model_lists.request(.{ .live = chatgpt });
    _ = host.model_lists.takeWork();
    startListings(&run, &reactor, &listings, false);
    const initial_generation = work.generation.?;
    try std.testing.expectEqual(@as(?u64, initial_generation), host.model_lists.request(.{ .live = chatgpt }).generation);
    _ = host.model_lists.takeWork();
    startListings(&run, &reactor, &listings, false);
    try std.testing.expectEqual(@as(?u64, initial_generation), work.generation);
    try std.testing.expect(work.auth == .waiting and !reactor.listingPending());
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(run.slots.at(0).model_authenticating.requested and work.auth == .waiting);
    try std.testing.expectEqual(device_source, worker.state.requested.acquire);
    try std.testing.expect(!advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(work.auth == .waiting);
    worker.state = .idle;
    run.slots.set(run.slots.at(0), .free);
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(work.auth == .requested);
    try std.testing.expectEqual(plan_source, worker.state.requested.acquire);
    run.slots.set(run.slots.at(0), waiting);
    try std.testing.expect(!advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(!run.slots.at(0).model_authenticating.requested);
    worker.state = .{ .failed = .{ .err = error.SignedOut } };
    try std.testing.expect(host.model_lists.live.get(chatgpt).? == .pending);
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(work.auth == .none and worker.state == .idle and !reactor.listingPending());
    try std.testing.expect(host.model_lists.live.get(chatgpt).? == .catalog_fallback);
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(run.slots.at(0).model_authenticating.requested);
    worker.state = .idle;
    run.slots.set(run.slots.at(0), .free);

    _ = host.model_lists.request(.{ .live = chatgpt });
    _ = host.model_lists.takeWork();
    startListings(&run, &reactor, &listings, false);
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try credentials.leaseInto(path, &worker.credential, scratch);
    worker.state = .ready;
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(worker.state == .idle and work.auth == .none);
    try std.testing.expect(reactor.listings.get(kind) != null and work.credential != null);
    try std.testing.expect(host.model_lists.live.get(chatgpt).? == .catalog_fallback);
    startListings(&run, &reactor, &listings, false);
    try std.testing.expect(work.auth == .none);
    listingFailed(&run, kind, work.generation, error.ListingCancelled);
    endListing(&run, &reactor, kind, work);

    work.url = "https://api.openai.com/v1/models";
    _ = host.model_lists.request(.{ .live = chatgpt });
    _ = host.model_lists.takeWork();
    startListings(&run, &reactor, &listings, false);
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try credentials.leaseInto(path, &worker.credential, scratch);
    worker.state = .ready;
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(worker.state == .idle and work.auth == .none and !reactor.listingPending());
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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody, .auth_worker = &worker };
    var listings: listing_slot.ListingArray(ListingWork) = .initFill(.{ .fetch = undefined, .credential = null, .response = null });
    var reactor: provider.Reactor = undefined;
    var slot_entries: [1]SlotTable.Entry = undefined;
    run.slots = testSlots(&slot_entries, &.{});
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
    run.slots.set(slot, .{ .model_authenticating = .{ .owner = .{ .token = token, .binding = binding }, .cancelled = true } });
    worker.state = .in_use;
    try std.testing.expect(!advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(slot.* == .model_authenticating);
    try std.testing.expectEqual(@as(u64, 4), host.scratch_used.load(.acquire));
    worker.state = .idle;
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(slot.* == .free and worker.state == .idle);
    try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());

    const refreshing = execution_state.custody.reserve().?;
    const refreshing_binding = try execution_state.custody.attach(refreshing, &permits[1]);
    run.slots.set(slot, .{ .model_refreshing = .{ .owner = .{ .token = refreshing, .binding = refreshing_binding }, .refresh = refresh, .request_id = .{} } });
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(slot.model_refreshing.requested);
    try std.testing.expectEqualDeep(refresh, worker.state.requested.refresh);
    slot.model_refreshing.cancelled = true;
    worker.state = .{ .refreshed = .{ .changed = true } };
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(slot.* == .free and worker.state == .idle);
    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());

    const abandoned = execution_state.custody.reserve().?;
    const abandoned_binding = try execution_state.custody.attach(abandoned, &permits[2]);
    run.slots.set(slot, .{ .model_refreshing = .{ .owner = .{ .token = abandoned, .binding = abandoned_binding }, .refresh = refresh, .request_id = .{}, .cancelled = true } });
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .fixed = &request }, &listings));
    try std.testing.expect(slot.* == .free and worker.state == .idle);
    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody, .auth_worker = &worker, .lane_count = 2 };

    const sessions = sessionsOnBothLanes();
    var permits: [2]store_module.DispatchPermit = .{
        .{ .binding = .{ .session = sessions[0], .turn_id = 7, .operation_id = 19, .attempt_ordinal = 3 } },
        .{ .binding = .{ .session = sessions[1], .turn_id = 7, .operation_id = 19, .attempt_ordinal = 3 } },
    };
    const first_token = execution_state.custody.reserve().?;
    const first = try execution_state.custody.attach(first_token, &permits[0]);
    const second_token = execution_state.custody.reserve().?;
    const second = try execution_state.custody.attach(second_token, &permits[1]);
    var slot_entries: [2]SlotTable.Entry = undefined;
    run.slots = testSlots(&slot_entries, &.{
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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody, .auth_worker = &worker, .lane_count = 2 };
    run.scratch_budget = .{ .used = &host.scratch_used, .limit = 16 };
    var listings: listing_slot.ListingArray(ListingWork) = .initFill(.{ .fetch = undefined, .credential = null, .response = null });
    var reactor: provider.Reactor = undefined;
    var slot_entries: [2]SlotTable.Entry = undefined;
    run.slots = testSlots(&slot_entries, &.{});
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
    run.slots.set(run.slots.at(0), .{ .model_authenticating = .{ .owner = .{ .token = taken_token, .binding = taken }, .requested = true, .cancelled = true } });
    worker.state = .{ .failed = .{ .err = error.AccessDenied } };
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .lanes = workspace }, &listings));
    try std.testing.expect(run.slots.at(0).* == .free and worker.state == .idle);
    try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());

    const lane_zero_request = &workspace.lane0.model_preparation.request;
    lane_zero_request.* = try requestWithCharge(io, &tmp, 4);
    lane_one.model_preparation.request = try requestWithCharge(io, &tmp, 3);
    host.scratch_used.store(7, .release);
    const holder_token = execution_state.custody.reserve().?;
    const holder = try execution_state.custody.attach(holder_token, &permits[0]);
    run.slots.set(run.slots.at(0), .{ .model_preparing = .{ .token = holder_token, .binding = holder } });
    const abandoned_token = execution_state.custody.reserve().?;
    const abandoned = try execution_state.custody.attach(abandoned_token, &permits[2]);
    run.slots.set(run.slots.at(1), .{ .model_authenticating = .{ .owner = .{ .token = abandoned_token, .binding = abandoned }, .cancelled = true } });
    try std.testing.expect(advanceCredentialWork(&run, &reactor, &worker, .{ .lanes = workspace }, &listings));
    try std.testing.expect(run.slots.at(1).* == .free and worker.state == .idle);
    try std.testing.expectEqual(@as(u64, 4), host.scratch_used.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), execution_state.custody.occupied());

    lane_zero_request.deinit(io, run.scratch_budget.?);
    try execution_state.custody.detach(holder_token);
    try execution_state.custody.cleanupComplete(holder_token);
    run.slots.set(run.slots.at(0), .free);
    try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
}

test "authentication worker answers each job with that job's result" {
    const credentials = @import("codex_credentials.zig");
    const codex_auth = @import("codex_auth.zig");
    const io = std.testing.io;
    const fixture_expiry = 4_102_444_800;
    const Clock = struct {
        var near_expiry: std.atomic.Value(bool) = .init(false);

        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (clock != .real) return std.testing.io.vtable.now(userdata, clock);
            const remaining: i64 = if (near_expiry.load(.acquire)) 1 else 3600;
            return .fromNanoseconds((fixture_expiry - remaining) * std.time.ns_per_s);
        }
    };
    var vtable = io.vtable.*;
    vtable.now = Clock.now;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var private = try tmp.dir.createDirPathOpen(io, "private", .{ .permissions = .fromMode(0o700) });
    private.close(io);
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}/private/codex.json", .{root[0..root_len]});
    var record: credentials.Record = .{
        .generation = 0,
        .account_id = .{},
        .id_token = .{},
        .access_token = .{},
        .refresh_token = .{},
        .expires_at = fixture_expiry,
        .refreshed_at = 100,
    };
    try record.account_id.set(codex_auth.fixture_account_id);
    try record.id_token.set(codex_auth.fixture_id_token);
    try record.access_token.set(codex_auth.fixture_access_token);
    try record.refresh_token.set("synthetic-refresh");
    var worker = AuthWorker{ .io = .{ .userdata = io.userdata, .vtable = &vtable } };
    const scratch = try std.testing.allocator.create(credentials.Scratch);
    defer std.testing.allocator.destroy(scratch);
    try credentials.install(path, &record, null, scratch);
    var other_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const other_path = try std.fmt.bufPrint(&other_buffer, "{s}/other.json", .{std.fs.path.dirname(path).?});
    try credentials.install(other_path, &record, null, scratch);
    try credentials.install(other_path, &record, null, scratch);
    const source: providers.Authentication = .{ .path = path, .wire = .codex_device, .refresh = .synthetic };
    const other: providers.Authentication = .{ .path = other_path, .wire = .codex_device, .refresh = .synthetic };
    const thread = try std.Thread.spawn(.{}, AuthWorker.run, .{&worker});
    defer worker.stop(thread);
    const answered = struct {
        fn check(target: *AuthWorker) bool {
            target.mutex.lockUncancelable(target.io);
            defer target.mutex.unlock(target.io);
            return target.state != .requested;
        }
    }.check;

    worker.request(source);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    const unchanged = worker.take().?.ready;
    try std.testing.expect(unchanged == &worker.credential);
    try std.testing.expectEqual(null, unchanged.renewal);
    try std.testing.expectEqualStrings("synthetic-refresh", worker.credential.record.refresh_token.slice());
    try std.testing.expectEqual(@as(u64, 1), worker.credential.record.generation);
    worker.finish();
    worker.request(other);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    try std.testing.expectEqual(@as(u64, 2), worker.take().?.ready.record.generation);
    worker.finish();
    worker.requestRefresh(.{ .source = source, .generation = 2 });
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    try std.testing.expect(!worker.take().?.refreshed.changed);
    worker.requestRefresh(.{ .source = other, .generation = 2 });
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    try std.testing.expect(worker.take().?.refreshed.changed);
    worker.requestRefresh(.{ .source = source, .generation = 1 });
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    try std.testing.expect(worker.take().?.refreshed.changed);
    try std.testing.expect(worker.take() == null);
    worker.requestRefresh(.{ .source = source, .generation = 1 });
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    try std.testing.expect(!worker.take().?.refreshed.changed);
    Clock.near_expiry.store(true, .release);
    worker.request(source);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    const renewed = worker.take().?.ready;
    try std.testing.expectEqual(@as(u64, 3), renewed.record.generation);
    try std.testing.expectEqualDeep(diagnostics.Fact{ .cause = .unknown, .effect = .committed }, renewed.renewal.?);
    worker.finish();
    Clock.near_expiry.store(false, .release);
    worker.request(other);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    try std.testing.expectEqual(null, worker.take().?.ready.renewal);
    worker.finish();
    try tmp.dir.deleteFile(io, "private/codex.json");
    worker.requestRefresh(.{ .source = source, .generation = 2 });
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    const failure = worker.take().?.failed;
    try std.testing.expectEqual(error.FileNotFound, failure.err);
    try std.testing.expectEqualDeep(diagnostics.Fact{ .cause = .{ .credential = .read }, .effect = .excluded }, failure.evidence.renewal.?);
    worker.request(source);
    try test_poll.waitUntil(io, test_poll.after(io, .fromSeconds(5)), &worker, answered);
    const missing = worker.take().?.failed;
    try std.testing.expectEqual(error.FileNotFound, missing.err);
    try std.testing.expectEqualDeep(diagnostics.Evidence{ .primary = .{ .cause = .{ .credential = .read }, .effect = .excluded }, .capture = .inapplicable }, missing.evidence);
    try std.testing.expect(worker.take() == null);
    try std.testing.expect(worker.idle());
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
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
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
        var slot_entries: [1]SlotTable.Entry = undefined;
        run.slots = testSlots(&slot_entries, &.{.{ .provider = .{ .owner = .{ .token = token, .binding = binding } } }});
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
            const unreadable = model_adapter.interpretErrorResponse(&workspace.value.decode, slot.provider.transfer.codec(), io, response.file, response.length, 400, &.{}, &workspace.value.provider_failure);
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
    const Case = enum { superseded, unreadable_store, declined, changed, unchanged, accepted, issuer_unavailable };
    const Scene = struct {
        tmp: std.testing.TmpDir,
        storage: store_module.Store,
        root: [platform.max_scratch_path_bytes]u8,
        records: [1]execution.CustodyRecord,
        host: Fixture,
        host_parts: TestParts,
        execution: execution_owner.Execution,
        run: Run,
        slot_entries: [1]SlotTable.Entry,
        reactor: provider.Reactor,
        workspace: Workspace,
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
    for (std.enums.values(Case)) |kind| {
        const claimed = kind == .changed or kind == .unchanged or kind == .accepted or kind == .issuer_unavailable;
        const mapped = try pages.Mapped(Scene).map();
        defer mapped.unmap();
        const fixture = mapped.value;
        fixture.tmp = std.testing.tmpDir(.{});
        defer fixture.tmp.cleanup();
        try store_module.testingStoreWith(&.{ .engine = .sqlite }, &fixture.storage, &fixture.tmp, std.testing.io, .{});
        defer fixture.storage.close() catch unreachable;
        const root = fixture.root[0..try fixture.tmp.dir.realPath(std.testing.io, &fixture.root)];
        const session = try store_module.testing.configureTestSession(&fixture.storage, "refresh-custody-config");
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
        fixture.run = .{ .shared = testing_parts.sharedOf(&fixture.host), .settings = testing_parts.settingsOf(&fixture.host), .execution = &fixture.execution, .custody = &fixture.execution.custody };
        fixture.host_parts.probes.hooks = .{ .phase_trace = true };
        fixture.host.scratch_used.store(17, .release);
        const budget = ScratchBudget{ .used = &fixture.host.scratch_used, .limit = 4 * 1024 * 1024 };
        const token = fixture.execution.custody.reserve().?;
        const binding = try fixture.execution.custody.attach(token, &admitted.permit);
        fixture.run.slots = testSlots(&fixture.slot_entries, &.{.{ .provider = .{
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
            finishCustodyNow(&fixture.run, slot);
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
        completeTransferNow(&fixture.run, &fixture.workspace, slot, .{
            .transfer = &slot.provider.transfer,
            .outcome = .{ .transport_finished = .{ .disposition = .permanent_http, .http_status = 401 } },
            .fact = provider_facts.answered(401),
            .queued_after = 0,
        });
        Boundary.observing = false;
        try std.testing.expectEqual(@as(usize, 1), Boundary.closes);
        try std.testing.expect(std.c.fcntl(Boundary.response_fd, std.c.F.GETFD) < 0);
        try std.testing.expectEqual(@as(u64, 17), fixture.host.scratch_used.load(.acquire));
        try std.testing.expectEqual(!claimed, Boundary.retirement_observed);
        try std.testing.expectEqual(kind != .unreadable_store, fixture.host.lifecycle.launchAllowed());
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
            const failure: AuthWorker.Failure = .{
                .err = if (kind == .issuer_unavailable) error.RefreshRejected else error.SignedOut,
                .evidence = .{ .renewal = renewal },
            };
            var worker: AuthWorker = .{ .io = io, .state = .{ .failed = failure } };
            if (kind == .changed or kind == .unchanged) worker.state = .{ .refreshed = .{ .changed = kind == .changed } };
            fixture.workspace.provider_failure.report = .ofMessage("later failure");
            fixture.run.auth_worker = &worker;
            try std.testing.expect(advanceRefresh(&fixture.run, &fixture.reactor, .{ .slot = slot, .active = &slot.model_refreshing }));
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
            if (kind == .superseded) try expectSavedEvidence(&fixture.storage, session.slice(), binding, null);
            if (kind == .declined) try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&fixture.storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND auth_refresh_claimed=1 AND last_failure_code IS NULL AND resolution_code='provider_http_401'", .{binding.operation_id}));
            if (kind == .superseded) try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&fixture.storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND auth_refresh_claimed=0 AND last_failure_code IS NULL AND interrupted_by_command_key='refresh-custody-stop'", .{binding.operation_id}));
        }
        try fixture.execution.custody.checkFree(token);
        try std.testing.expectEqual(@as(usize, 0), fixture.execution.custody.occupied());
        const reused = fixture.execution.custody.reserve().?;
        try fixture.execution.custody.releaseUnused(reused);
    }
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
            checkSlotCustodyAgreement(entryOf(self.slot), self.custody, null) catch unreachable;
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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
    host_parts.probes.hooks = .{ .phase_trace = true };
    var slot_entries: [1]SlotTable.Entry = undefined;
    run.slots = testSlots(&slot_entries, &.{.free});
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
            _ = try attachSlot(&run, slot, token, &permit);
            try std.testing.expect(slot.* == .model_preparing);
            finishCustodyNow(&run, slot);
        } else {
            var permit = store_module.ActionDispatchPermit{ .binding = .{
                .session = "abcdef".*,
                .turn_id = 3,
                .parent_operation_id = 7,
                .action_id = 11,
            } };
            run.slots.set(slot, .{ .bash_preparing = .{ .attempt = try testBashAttempt(testing_parts.sharedOf(&host), &execution_state.custody, token, &permit) } });
            try std.testing.expect(slot.* == .bash_preparing);
            try std.testing.expect(execution_state.custody.claimTerminalDelivery(token));
            finishCustodyNow(&run, slot);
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
    const prepared = &work.value.prepared;
    while (true) {
        var progress = preparation.advance(prepared);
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
    run.slots.set(slot, .{ .bash = .{ .attempt = testAttempt(testing_parts.sharedOf(&host), &execution_state.custody, token, binding), .execution = bash_execution, .delivery = .{ .closed = .{ .closing = .{ .custody = &execution_state.custody, .token = token }, .reclaim_at = deadline } } } });
    var window: [bash.copy_window_bytes]u8 = undefined;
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
    try checkSlotCustodyAgreement(entryOf(slot), &execution_state.custody, null);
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
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
        var entries: [2]output_retention.Entry = @splat(.{});
        var retention = output_retention.Queue.initialize(std.testing.io, root, .{ .used = &host.scratch_used, .limit = 1024 * 1024 }, &entries);
        defer retention.cleanupAll();
        run.shared.retention = &retention;
        run.bash_scan = .fixed((&test_places)[0..1]);
        const token = execution_state.custody.reserve().?;
        var slot_entries: [2]SlotTable.Entry = undefined;
        run.slots = testSlots(&slot_entries, &.{.{ .bash_preparing = .{ .attempt = try testBashAttempt(testing_parts.sharedOf(&host), &execution_state.custody, token, &admission.permit) } }});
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
        const prepared = &work.value.prepared;
        while (true) {
            var progress = preparation.advance(prepared);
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
        moveSlot(&run, slot, .bash, .{ .attempt = slot.bash_preparing.attempt, .execution = bash_execution });
        var window: [bash.copy_window_bytes]u8 = undefined;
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
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
    const token = execution_state.custody.reserve().?;
    var permit = store_module.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .operation_id = 1,
        .attempt_ordinal = 1,
    } };
    const binding = try execution_state.custody.attach(token, &permit);
    const owner = ModelPreparingSlot{ .token = token, .binding = binding };
    var slots_entries: [1]SlotTable.Entry = undefined;
    run.slots = testSlots(&slots_entries, &.{.{ .model_preparing = owner }});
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

test "execution slots agree with custody across the complete population" {
    var records: [2]execution.CustodyRecord = @splat(.{});
    var custody = execution.CustodyPool.initialize(&records);

    var model_permit = store_module.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .operation_id = 1,
        .attempt_ordinal = 1,
    } };
    const model_token = custody.reserve().?;
    const model_binding = try custody.attach(model_token, &model_permit);
    var action_permit = store_module.ActionDispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .parent_operation_id = 1,
        .action_id = 2,
    } };
    const action_token = custody.reserve().?;
    const action_binding = try custody.attach(action_token, &action_permit);

    var slots = testEntries(2, .{
        .{ .provider = .{ .owner = .{ .token = model_token, .binding = model_binding } } },
        .{ .bash = .{
            .attempt = .{ .parts = undefined, .token = action_token, .labels = undefined, .background_after_ms = null, .binding = action_binding },
            .execution = undefined,
        } },
    });
    try checkSlotCustodyAgreement(&slots, &custody, null);

    slots[0].slot = .{ .provider = .{ .owner = .{
        .token = model_token,
        .binding = .{ .session = "abcdef".*, .turn_id = 9, .operation_id = 9, .attempt_ordinal = 9 },
    } } };
    try std.testing.expectError(error.ForeignLaunchAuthority, checkSlotCustodyAgreement(&slots, &custody, null));
    slots[0].slot = .{ .provider = .{ .owner = .{ .token = model_token, .binding = model_binding } } };
    try checkSlotCustodyAgreement(&slots, &custody, null);

    var orphan = testEntries(2, .{
        .{ .provider = .{ .owner = .{ .token = model_token, .binding = model_binding } } },
        .free,
    });
    try std.testing.expectError(error.OrphanedExecutionCustody, checkSlotCustodyAgreement(&orphan, &custody, null));
    try custody.detach(action_token);
    try std.testing.expectError(error.OrphanedExecutionCustody, checkSlotCustodyAgreement(&orphan, &custody, null));
    var empty = testEntries(2, .{ .free, .free });
    try std.testing.expectError(error.OrphanedExecutionCustody, checkSlotCustodyAgreement(&empty, &custody, null));
    try custody.cleanupComplete(action_token);
    try std.testing.expectError(error.OrphanedExecutionCustody, checkSlotCustodyAgreement(&empty, &custody, null));
    try custody.detach(model_token);
    try std.testing.expectError(error.OrphanedExecutionCustody, checkSlotCustodyAgreement(&empty, &custody, null));
    try custody.cleanupComplete(model_token);
    try checkSlotCustodyAgreement(&empty, &custody, null);

    const retoken = custody.reserve().?;
    var repermit = store_module.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 3,
        .operation_id = 3,
        .attempt_ordinal = 1,
    } };
    const rebinding = try custody.attach(retoken, &repermit);
    var shared = testEntries(2, .{
        .{ .provider = .{ .owner = .{ .token = retoken, .binding = rebinding } } },
        .{ .provider = .{ .owner = .{ .token = retoken, .binding = rebinding } } },
    });
    try std.testing.expectError(error.DuplicateExecutionToken, checkSlotCustodyAgreement(&shared, &custody, null));

    try custody.detach(retoken);
    try custody.cleanupComplete(retoken);
    const reused = custody.reserve().?;
    var reused_permit = store_module.DispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 2,
        .operation_id = 2,
        .attempt_ordinal = 1,
    } };
    const reused_binding = try custody.attach(reused, &reused_permit);
    var stale = testEntries(1, .{
        .{ .provider = .{ .owner = .{ .token = retoken, .binding = rebinding } } },
    });
    try std.testing.expectError(error.StaleCustody, checkSlotCustodyAgreement(&stale, &custody, null));
    var current = testEntries(1, .{
        .{ .provider = .{ .owner = .{ .token = reused, .binding = reused_binding } } },
    });
    try checkSlotCustodyAgreement(&current, &custody, null);
    try custody.detach(reused);
    try custody.cleanupComplete(reused);
}

test "compound admission preflight releases transient custody and cancels its readers" {
    const Exit = enum { admit, control, pause, fence, shutdown };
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
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
        run.scratch_budget = .{ .used = &host.scratch_used, .limit = 1024 * 1024 };
        const mapped = try pages.Mapped(Workspace).map();
        defer mapped.unmap();
        const workspace = mapped.value;
        workspace.model_admission.init();
        defer workspace.model_admission.deinit();
        var slots_entries: [1]SlotTable.Entry = undefined;
        run.slots = testSlots(&slots_entries, &.{.free});
        run.bash_scan = .fixed((&test_places)[0..1]);
        var memo_entries: [1]model_adapter.HistoryMemos.Entry = undefined;
        run.history_memos = .of(&memo_entries, "");
        defer run.history_memos.deinit(std.testing.io);
        defer if (run.slots.at(0).* == .model_preparing) {
            workspace.lane0.model_preparation.cancel();
            finishCustodyNow(&run, run.slots.at(0));
        };
        var measurement: lifecycle_measurement.Measurement = .{};
        var mcp: server_mcp.Calls = .{};
        var native = NativeTurn{
            .run = &run,
            .reactor = null,
            .workspace = workspace,
            .measurement = &measurement,
            .mcp = &mcp,
            .attempts = .{ .store = &storage, .lifecycle = host.lifecycle, .probes = host.probes, .custody = &execution_state.custody, .background_after_ms = 30_000 },
        };
        const generation = storage.commitGeneration();
        try std.testing.expectEqual(execution_turn.Admission.progress, native.admitNewModel(false));
        try std.testing.expectEqual(execution_turn.PendingModelAdmission.message, native.pendingModelAdmission().?);
        try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
        try std.testing.expect(run.slots.at(0).* == .free);
        try std.testing.expectEqual(generation, storage.commitGeneration());
        try std.testing.expectEqual(execution_turn.Admission.no_work, native.admitRetry());
        try std.testing.expectEqual(execution_turn.Admission.no_work, native.admitToolContinuation());

        const held = execution_state.custody.reserve().?;
        var held_owned = true;
        defer if (held_owned) execution_state.custody.releaseUnused(held) catch unreachable;
        try std.testing.expectEqual(@as(usize, 0), native.freeSlots());
        var reads: usize = 0;
        while (workspace.model_admission.read.cursor == null) : (reads += 1) {
            try std.testing.expect(reads < 256);
            try std.testing.expect(native.advanceModelAdmission());
            try std.testing.expect(workspace.model_admission.pending());
            try std.testing.expectEqual(@as(usize, 1), execution_state.custody.occupied());
            try std.testing.expectEqual(generation, storage.commitGeneration());
            try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
        }
        try execution_state.custody.releaseUnused(held);
        held_owned = false;

        switch (exit) {
            .admit => {
                var steps: usize = 0;
                while (!workspace.model_admission.pendingReady()) : (steps += 1) {
                    try std.testing.expect(steps < 256);
                    try std.testing.expect(native.advanceModelAdmission());
                    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
                    try std.testing.expect(run.slots.at(0).* == .free);
                    try std.testing.expectEqual(generation, storage.commitGeneration());
                }
                try std.testing.expect(!native.advanceModelAdmission());
                try std.testing.expectEqual(execution_turn.Admission.admitted, native.admitNewModel(false));
                try std.testing.expect(native.pendingModelAdmission() == null);
                try std.testing.expect(run.slots.at(0).* == .model_preparing);
                try std.testing.expect(workspace.lane0.model_preparation.state.active);
                try std.testing.expectEqual(@as(usize, 1), execution_state.custody.occupied());
                try checkSlotCustodyAgreement(run.slots.entries(), &execution_state.custody, null);
            },
            .control => native.reconcileControls(),
            .pause => {
                host.lifecycle.setTurnsPaused(true);
                try std.testing.expect(native.advanceModelAdmission());
            },
            .fence => {
                _ = host.lifecycle.advance(.fenced);
                try std.testing.expect(native.advanceModelAdmission());
            },
            .shutdown => shutdownExecution(&run, workspace),
        }
        if (exit != .admit) {
            try std.testing.expect(native.pendingModelAdmission() == null);
            try std.testing.expect(workspace.model_admission.read.cursor == null);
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
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &state, .custody = &state.custody };
        var entries: [3]SlotTable.Entry = undefined;
        run.slots = testSlots(&entries, &.{ .free, .free, .free });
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
        try std.testing.expectEqual(0, run.slots.occupied);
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
            var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
            var slots_entries: [3]SlotTable.Entry = undefined;
            run.slots = testSlots(&slots_entries, &.{ .free, .free, .free });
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
                run.slots.set(run.slots.at(token.index), .{ .model_preparing = .{ .token = token, .binding = binding } });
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
            var retry_scanned = false;
            var retry_due_ms: ?u64 = null;
            const progress = switch (kind) {
                .bash => admitBashAttempt(&run, run.custody.dispatchCapacity(false), .{ .store = host.store, .lifecycle = host.lifecycle, .probes = host.probes, .custody = &execution_state.custody, .background_after_ms = 30_000 }, workspace.value),
                .retry => admitRetryAttempt(&run, store_module.ActiveOperationFilter.empty(), &model_preparation, &retry_scanned, &retry_due_ms),
                .message => admitNewAttempt(&run, .message, &model_preparation, &admission_preparation),
                .tool_continuation => admitNewAttempt(&run, .tool_continuation, &model_preparation, &admission_preparation),
            };
            try std.testing.expectEqual(execution_turn.Admission.no_work, progress);
            try std.testing.expectEqual(baseline, run.slots.occupied);
            try std.testing.expect(host.lifecycle.launchAllowed());
            try std.testing.expectEqual(baseline, execution_state.custody.occupied());
            try checkSlotCustodyAgreement(run.slots.entries(), &execution_state.custody, null);
            try std.testing.expect(!(try storage.inspectSessionForTesting("direct/no-work")).found);

            var reused: [records.len]execution.CustodyToken = undefined;
            const free = records.len - baseline;
            for (reused[0..free]) |*token| token.* = execution_state.custody.reserve() orelse return error.TestExpectedCapacity;
            try std.testing.expect(execution_state.custody.reserve() == null);
            for (reused[0..free]) |token| try execution_state.custody.releaseUnused(token);
            try std.testing.expectEqual(baseline, execution_state.custody.occupied());
            try checkSlotCustodyAgreement(run.slots.entries(), &execution_state.custody, null);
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
    var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .custody = undefined };
    var native: NativeTurn = .{ .run = &dispatch, .reactor = null, .workspace = undefined, .measurement = undefined, .mcp = undefined, .attempts = undefined };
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
    var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .custody = undefined };
    var native: NativeTurn = .{ .run = &dispatch, .reactor = null, .workspace = undefined, .measurement = undefined, .mcp = undefined, .attempts = undefined };
    _ = try storage.sendAgentMessage(first, target.slice(), .{});
    try storage.settle();
    host.lifecycle.connectDispatchWake(&storage);
    defer storage.commitWake().store(null, .release);

    var stall: testing.SyncStall = .{};
    defer stall.open.set(io);
    storage.holdSyncForTesting(&stall);
    const deferral = storage.queue().deferOnThisThread();
    defer deferral.end();
    const ownership = storage.mailOwnership();
    defer ownership.end();
    const delivered = "SELECT count(*) FROM session_mail WHERE kind='message' AND delivered=1";

    try std.testing.expect(!try native.pollMail());
    try std.testing.expectEqual(0, try testing.queryU64(&storage, delivered, .{}));
    host.lifecycle.resetDispatchWake();
    try std.testing.expect(!try native.pollMail());
    try std.testing.expect(!host.lifecycle.dispatchWakeIsSet());

    stall.open.set(io);
    host.lifecycle.awaitDispatchWake(5000);
    try std.testing.expect(host.lifecycle.dispatchWakeIsSet());
    for (0..16) |_| {
        if (storage.mailState().parked == null) break;
        host.lifecycle.resetDispatchWake();
        if (try native.pollMail()) continue;
        if (storage.mailState().parked == null) break;
        host.lifecycle.awaitDispatchWake(5000);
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
    var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .custody = undefined };
    var native: NativeTurn = .{ .run = &dispatch, .reactor = null, .workspace = undefined, .measurement = undefined, .mcp = undefined, .attempts = undefined };
    _ = try storage.sendAgentMessage(first, target.slice(), .{});
    try storage.settle();
    host.lifecycle.connectDispatchWake(&storage);
    defer storage.commitWake().store(null, .release);

    var stall: testing.SyncStall = .{};
    defer stall.open.set(io);
    storage.holdSyncForTesting(&stall);
    const deferral = storage.queue().deferOnThisThread();
    defer deferral.end();
    const ownership = storage.mailOwnership();
    defer ownership.end();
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

test "a search indexing failure fences dispatch with its own error as the cause" {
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
    var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .custody = undefined };
    try testing.exec(&storage, "UPDATE store SET corpus_initial=1", .{});
    var pace: corpus_pace.Pace = .{};
    try std.testing.expectEqual(corpus_pace.Step.current, catchUpCorpus(&dispatch, &pace));
    try std.testing.expect(host.lifecycle.stopping());
    var buffer: [4096]u8 = undefined;
    const line = try tmp.dir.readFile(io, "diagnostics/host-1.jsonl", &buffer);
    try std.testing.expect(std.mem.indexOf(u8, line, "\"phase\":\"session search indexing\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "\"detail\":\"CorruptStore\"") != null);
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
    var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .custody = undefined };
    var native: NativeTurn = .{ .run = &dispatch, .reactor = null, .workspace = undefined, .measurement = undefined, .mcp = undefined, .attempts = undefined };
    host.lifecycle.connectDispatchWake(&storage);
    defer storage.commitWake().store(null, .release);

    var stall: testing.SyncStall = .{};
    defer stall.open.set(io);
    storage.holdSyncForTesting(&stall);
    const deferral = storage.queue().deferOnThisThread();
    defer deferral.end();
    const ownership = storage.mailOwnership();
    defer ownership.end();
    const parent_admissions = "SELECT count(*) FROM admission WHERE session_ref=?1";

    try std.testing.expect(!try native.pollMail());
    try std.testing.expectEqual(0, try testing.queryU64(&storage, parent_admissions, .{parent.slice()}));

    try testing.submitTestMessage(&storage, &tmp, "unrelated-task", "unrelated-task", unrelated.slice(), "work");
    const other = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try storage.settleModelAttemptFailure(other, .{ .correlated = .{ .code = "provider_http_400", .request_id = .{}, .report = .ofMessage("Failed at /demo") } }, .ordinary, .{});
    try std.testing.expectEqual(0, try testing.queryU64(&storage, parent_admissions, .{parent.slice()}));

    stall.open.set(io);
    host.lifecycle.awaitDispatchWake(5000);
    try std.testing.expect(host.lifecycle.dispatchWakeIsSet());
    for (0..16) |_| {
        host.lifecycle.resetDispatchWake();
        if (try native.pollMail()) continue;
        if (storage.mailState().parked == null) break;
        host.lifecycle.awaitDispatchWake(5000);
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
    var entries: [1]SlotTable.Entry = undefined;
    var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &owner, .custody = &owner.custody, .slots = testSlots(&entries, &.{}) };
    const slot = dispatch.slots.at(0);
    _ = try attachSlot(&dispatch, slot, dispatch.custody.reserve().?, &admitted.permit);
    slot.model_preparing.queued = true;
    slot.model_preparing.watch = admitted.watch;
    const work = try pages.Mapped(Workspace).map();
    defer work.unmap();
    work.value.model_admission.init();
    defer work.value.model_admission.deinit();
    var measurement: lifecycle_measurement.Measurement = .{};
    var mcp: server_mcp.Calls = .{};
    var native: NativeTurn = .{ .run = &dispatch, .reactor = null, .workspace = work.value, .measurement = &measurement, .mcp = &mcp, .attempts = owner.attempts(&storage, host.probes, null) };
    var state: execution_turn.State = .{};
    const stop = try store_module.testingCompleteSessionStop("stop", parent.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    _ = try storage.sendAgentMessage(action, target.slice(), .{});
    _ = execution_turn.serviceLifecycle(&state, &native);
    try std.testing.expect(slot.* == .model_preparing);

    const before = storage.controlGeneration();
    try std.testing.expectError(error.OutOfMemory, storage.pollMail(failBind, .{}));
    const generation = storage.controlGeneration();
    try std.testing.expect(generation != before);
    try std.testing.expect(try native.pollMail());
    _ = execution_turn.serviceLifecycle(&state, &native);
    try std.testing.expect(slot.* == .free);
    try std.testing.expectEqual(generation, storage.controlGeneration());
    while (try native.pollMail()) {}
    try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='succeeded'", .{}));
}

test "stop delivery fences dispatch on a damaged frame and still fences after restart" {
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
    try expectDeliveryFence(&storage);
    try storage.close();
    try store_module.testing.testingStore(&case, &storage, &tmp, std.testing.io);
    try expectDeliveryFence(&storage);
}

fn expectDeliveryFence(storage: *store_module.Store) !void {
    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = undefined, .store = storage };
    var parts: TestParts = undefined;
    parts.attach(&host, undefined);
    var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = undefined, .custody = undefined };
    var native: NativeTurn = .{ .run = &dispatch, .reactor = null, .workspace = undefined, .measurement = undefined, .mcp = undefined, .attempts = undefined };
    try std.testing.expectError(error.Fence, native.pollMail());
    try std.testing.expect(!host.lifecycle.launchAllowed());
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
            var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
            host_parts.probes.hooks = .{ .failures = if (kind == .message) .initOne(.attempt_before_commit) else .empty };
            var slots_entries: [3]SlotTable.Entry = undefined;
            run.slots = testSlots(&slots_entries, &.{ .free, .free, .free });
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
                run.slots.set(run.slots.at(token.index), .{ .model_preparing = .{ .token = token, .binding = binding } });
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
            var retry_scanned = false;
            var retry_due_ms: ?u64 = null;
            const progress = switch (kind) {
                .bash => admitBashAttempt(&run, run.custody.dispatchCapacity(false), .{ .store = host.store, .lifecycle = host.lifecycle, .probes = host.probes, .custody = &execution_state.custody, .background_after_ms = 30_000 }, engine_workspace.value),
                .retry => admitRetryAttempt(&run, store_module.ActiveOperationFilter.empty(), &model_preparation, &retry_scanned, &retry_due_ms),
                .message => admitNewAttempt(&run, .message, &model_preparation, &admission_preparation),
                .tool_continuation => admitNewAttempt(&run, .tool_continuation, &model_preparation, &admission_preparation),
            };
            try std.testing.expectEqual(execution_turn.Admission.retry_later, progress);
            try std.testing.expect(storage.isFenced());
            try std.testing.expect(!host.lifecycle.launchAllowed());
            try std.testing.expectEqual(baseline, run.slots.occupied);
            try std.testing.expectEqual(baseline, execution_state.custody.occupied());
            try checkSlotCustodyAgreement(run.slots.entries(), &execution_state.custody, null);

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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
    run.scratch_budget = .{ .used = &host.scratch_used, .limit = 1024 * 1024 };
    var slots_entries: [4]SlotTable.Entry = undefined;
    run.slots = testSlots(&slots_entries, &.{ .free, .free, .free, .free });
    run.bash_scan = .fixed((&test_places)[0..1]);
    var memo_entries: [4]model_adapter.HistoryMemos.Entry = undefined;
    run.history_memos = .of(&memo_entries, "");
    defer run.history_memos.deinit(std.testing.io);
    const preparing = execution_state.custody.reserve().?;
    var permit = store_module.DispatchPermit{ .binding = .{ .session = "abcdef".*, .turn_id = 17, .operation_id = 23, .attempt_ordinal = 2 } };
    const preparing_binding = try execution_state.custody.attach(preparing, &permit);
    run.slots.set(run.slots.at(preparing.index), .{ .model_preparing = .{ .token = preparing, .binding = preparing_binding } });
    try std.testing.expect(!modelEngineIdle(&run, 0));
    _ = try storage.dispatchWork(false, run.dispatchCapacity());

    var model_preparation: model_adapter.Preparation = undefined;
    var admission_preparation: store_module.ModelAdmissionPreparation = undefined;
    admission_preparation.init();
    defer admission_preparation.deinit();
    try std.testing.expectEqual(execution_turn.Admission.admitted, admitNewAttempt(&run, .message, &model_preparation, &admission_preparation));
    try std.testing.expectEqual(@as(usize, 3), run.slots.count(.model_preparing));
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

    finishCustodyNow(&run, run.slots.at(preparing.index));
    try std.testing.expect(modelEngineIdle(&run, 0));
    try std.testing.expectEqual(execution_turn.Admission.no_work, admitNewAttempt(&run, .message, &model_preparation, &admission_preparation));
    const started = startedModel(&run, 0) orelse return error.TestExpectedStart;
    try std.testing.expectEqual(queued[0], started.model_preparing.binding);
    try std.testing.expect(model_preparation.state.active);
    try checkSharedPreparation(run.slots.entries(), &.{&model_preparation}, null);
    startOldestModel(&run, 0, &model_preparation);
    try std.testing.expectEqual(started, startedModel(&run, 0).?);

    var workspace_state: Workspace = undefined;
    workspace_state.extra = .{};
    workspace_state.lane0.model_preparation = model_preparation;
    for ([_][]const u8{ "queued-stop-1", "queued-stop-0" }, [_]usize{ 1, 0 }) |key, index| {
        var stop: protocol.SessionStopCommand = .{};
        try stop.key.set(key);
        try stop.session.set(sessions[index].slice());
        try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
        reconcileControlsSince(&run, &workspace_state);
        if (index == 1) {
            try std.testing.expectEqual(@as(usize, 1), run.slots.count(.model_preparing));
            try std.testing.expectEqual(started, startedModel(&run, 0).?);
            try std.testing.expect(workspace_state.lane0.model_preparation.state.active);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), run.slots.count(.model_preparing));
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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
    const token = execution_state.custody.reserve().?;
    var permit = store_module.ActionDispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .parent_operation_id = 1,
        .action_id = 2,
    } };
    const binding = try execution_state.custody.attach(token, &permit);
    var slots_entries: [1]SlotTable.Entry = undefined;
    var command = testExecution(1, .now(std.testing.io, .awake), 100, null);
    run.slots = testSlots(&slots_entries, &.{
        .{ .bash = .{
            .attempt = testAttempt(testing_parts.sharedOf(&host), &execution_state.custody, token, binding),
            .execution = &command,
        } },
    });
    try checkSlotCustodyAgreement(run.slots.entries(), &execution_state.custody, null);

    try std.testing.expect(execution_state.custody.claimTerminalDelivery(token));
    closeBashDelivery(&run, run.slots.at(0));
    try std.testing.expect(run.slots.at(0).bash.delivery == .closed);
    try execution_state.custody.checkDetached(token, .{ .action = binding });
    try checkSlotCustodyAgreement(run.slots.entries(), &execution_state.custody, null);
    run.slots.at(0).bash.delivery.closed.reclaim_failed = true;
    try checkSlotCustodyAgreement(run.slots.entries(), &execution_state.custody, null);

    const second = execution_state.custody.reserve().?;
    var second_permit = store_module.ActionDispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 4,
        .parent_operation_id = 4,
        .action_id = 5,
    } };
    const second_binding = try execution_state.custody.attach(second, &second_permit);
    const bad = testEntries(2, .{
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
    var both = testEntries(2, .{ run.slots.at(0).*, bad[0].slot });
    try std.testing.expectError(error.InvalidCustodyTransition, checkSlotCustodyAgreement(&both, &execution_state.custody, null));
    try execution_state.custody.detach(second);
    try execution_state.custody.cleanupComplete(second);
    try execution_state.custody.cleanupComplete(token);
    run.slots.set(run.slots.at(0), .free);
    try checkSlotCustodyAgreement(run.slots.entries(), &execution_state.custody, null);
}

test "closed Bash payloads keep their typed binding identity" {
    var records: [2]execution.CustodyRecord = @splat(.{});
    var custody = execution.CustodyPool.initialize(&records);
    const now = std.Io.Clock.Timestamp.now(std.testing.io, .awake);

    var first_permit = store_module.ActionDispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 1,
        .parent_operation_id = 1,
        .action_id = 1,
    } };
    const first_token = custody.reserve().?;
    const first_binding = try custody.attach(first_token, &first_permit);
    var second_permit = store_module.ActionDispatchPermit{ .binding = .{
        .session = "abcdef".*,
        .turn_id = 2,
        .parent_operation_id = 2,
        .action_id = 2,
    } };
    const second_token = custody.reserve().?;
    const second_binding = try custody.attach(second_token, &second_permit);
    try custody.detach(first_token);
    try custody.detach(second_token);

    var slots = testEntries(2, .{
        .{ .bash = .{
            .attempt = .{ .parts = undefined, .token = first_token, .labels = undefined, .background_after_ms = null, .binding = first_binding },
            .execution = undefined,
            .delivery = .{ .closed = .{ .closing = .{ .custody = &custody, .token = first_token }, .reclaim_at = now } },
        } },
        .{ .bash = .{
            .attempt = .{ .parts = undefined, .token = second_token, .labels = undefined, .background_after_ms = null, .binding = second_binding },
            .execution = undefined,
            .delivery = .{ .closed = .{ .closing = .{ .custody = &custody, .token = second_token }, .reclaim_at = now } },
        } },
    });
    try checkSlotCustodyAgreement(&slots, &custody, null);

    slots[0].slot.bash.attempt.token = second_token;
    slots[1].slot.bash.attempt.token = first_token;
    try std.testing.expectError(error.ForeignLaunchAuthority, checkSlotCustodyAgreement(&slots, &custody, null));
    slots[0].slot.bash.attempt.token = first_token;
    slots[1].slot.bash.attempt.token = second_token;
    try checkSlotCustodyAgreement(&slots, &custody, null);
    try custody.cleanupComplete(first_token);
    try custody.cleanupComplete(second_token);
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

test "preparing slots belong to their live preparations" {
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
    try command.key.set("prep-belong-config");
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
    const file = try tmp.dir.createFile(std.testing.io, "prep-belong-message", .{ .read = true });
    try file.writeStreamingAll(std.testing.io, "hello");
    try file.sync(std.testing.io);
    var message: wire_request.MessageCommand = .{};
    try message.key.set("prep-belong-key");
    message.session = configured.accepted.session;
    message.text = .{
        .state = .value,
        .file = file,
        .length = 5,
        .digest = protocol.contentDigest("hello"),
    };
    defer message.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}) == .accepted);
    var admitted = (try storage.admitNextModelAttempt(.{})).?;
    const binding_a = try admitted.permit.consume();

    var used: std.atomic.Value(u64) = .init(0);
    var retained: ?named_scratch.Owner = null;
    var preparation: model_adapter.Preparation = undefined;
    preparation.page.open(binding_a);
    try preparation.init(std.testing.io, root, .{ .used = &used, .limit = 8 * 1024 * 1024 }, protocol.servedBuiltIns(.endpoint), null, .{}, &retained);
    var preparation_active = true;
    defer if (preparation_active) preparation.cancel();

    var records: [1]execution.CustodyRecord = @splat(.{});
    var custody = execution.CustodyPool.initialize(&records);
    const token = custody.reserve().?;
    var permit_b = store_module.DispatchPermit{ .binding = .{
        .session = binding_a.session,
        .turn_id = binding_a.turn_id + 100,
        .operation_id = binding_a.operation_id + 100,
        .attempt_ordinal = binding_a.attempt_ordinal,
    } };
    const binding_b = try custody.attach(token, &permit_b);
    var mismatched = testEntries(1, .{
        .{ .model_preparing = .{ .token = token, .binding = binding_b } },
    });
    try checkSlotCustodyAgreement(&mismatched, &custody, null);
    try std.testing.expectError(error.PreparationBindingMismatch, checkSharedPreparation(&mismatched, &.{&preparation}, null));

    var matched = testEntries(1, .{
        .{ .model_preparing = .{ .token = token, .binding = binding_a } },
    });
    try custody.detach(token);
    try custody.cleanupComplete(token);
    const retoken = custody.reserve().?;
    var permit_a = store_module.DispatchPermit{ .binding = binding_a };
    const attached_a = try custody.attach(retoken, &permit_a);
    matched[0].slot = .{ .model_preparing = .{ .token = retoken, .binding = attached_a } };
    try checkSlotCustodyAgreement(&matched, &custody, null);
    try checkSharedPreparation(&matched, &.{&preparation}, null);

    var empty = testEntries(1, .{.free});
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&empty, &.{&preparation}, null));
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&matched, &.{}, null));
    try checkSharedPreparation(&empty, &.{}, null);
    var model_lanes = testEntries(3, .{
        .{ .model_preparing = .{ .token = retoken, .binding = attached_a, .queued = true } },
        .{ .model_preparing = .{ .token = retoken, .binding = attached_a } },
        .{ .model_preparing = .{ .token = retoken, .binding = attached_a, .queued = true } },
    });
    try checkSharedPreparation(&model_lanes, &.{&preparation}, null);
    model_lanes[0].slot.model_preparing.queued = false;
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&model_lanes, &.{&preparation}, null));
    for (&model_lanes) |*lane| lane.slot.model_preparing.queued = true;
    try checkSharedPreparation(&model_lanes, &.{}, null);
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&model_lanes, &.{&preparation}, null));

    var bash_preparation = bash.Preparation{
        .scratch = .{ .io = std.testing.io, .path = root, .budget = undefined },
        .allocator = std.testing.allocator,
        .session = .{},
        .store_selector = root,
        .workspace = .{},
        .bash_path = default_bash_path,
        .timeout_ms = 1,
        .action_id = 7,
        .faults = .{},
        .source = undefined,
    };
    var bash_matched = testEntries(1, .{
        .{ .bash_preparing = .{ .attempt = .{ .parts = undefined, .token = retoken, .labels = undefined, .background_after_ms = null, .binding = .{
            .session = "abcdef".*,
            .turn_id = 1,
            .parent_operation_id = 1,
            .action_id = 7,
        } }, .stage = .preparing } },
    });
    try checkSharedPreparation(&bash_matched, &.{}, &bash_preparation);
    bash_matched[0].slot.bash_preparing.attempt.binding.action_id = 8;
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&bash_matched, &.{}, &bash_preparation));
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&bash_matched, &.{}, null));
    var lanes = testEntries(3, .{
        .{ .bash_preparing = bash_matched[0].slot.bash_preparing },
        .{ .bash_preparing = bash_matched[0].slot.bash_preparing },
        .{ .bash_preparing = bash_matched[0].slot.bash_preparing },
    });
    for (&lanes) |*lane| lane.slot.bash_preparing.attempt.binding.action_id = 7;
    lanes[1].slot.bash_preparing.stage = .queued;
    lanes[2].slot.bash_preparing.stage = .parked;
    try checkSharedPreparation(&lanes, &.{}, &bash_preparation);
    lanes[1].slot.bash_preparing.stage = .preparing;
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&lanes, &.{}, &bash_preparation));
    lanes[1].slot.bash_preparing.stage = .queued;
    lanes[0].slot.bash_preparing.stage = .parked;
    try checkSharedPreparation(&lanes, &.{}, null);

    try custody.detach(retoken);
    try custody.cleanupComplete(retoken);
    preparation.cancel();
    preparation_active = false;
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
        .answered = .{ .run = undefined, .owner = undefined, .request_id = .{} },
        .http_status = 200,
        .response = .{ .io = io, .file = response_file, .length = 0, .charged = response_bytes, .budget = budget },
    });
    try std.testing.expect(used.load(.acquire) > starting);

    var entries: [store_module.cohort_max + 1]SlotTable.Entry = undefined;
    var run: Run = .{ .shared = undefined, .settings = .{}, .execution = undefined, .custody = undefined, .slots = testSlots(&entries, &.{}) };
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

test "model preparation ownership is checked per Store lane" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const binding_zero: store_module.AttemptBinding = .{ .session = "000001".*, .turn_id = 1, .operation_id = 2, .attempt_ordinal = 1 };
    const binding_one: store_module.AttemptBinding = .{ .session = "aaaaaa".*, .turn_id = 1, .operation_id = 2, .attempt_ordinal = 1 };

    var used: std.atomic.Value(u64) = .init(0);
    var retained_zero: ?named_scratch.Owner = null;
    var retained_one: ?named_scratch.Owner = null;
    var preparation_zero: model_adapter.Preparation = undefined;
    preparation_zero.page.open(binding_zero);
    try preparation_zero.init(std.testing.io, root, .{ .used = &used, .limit = 8 * 1024 * 1024 }, protocol.servedBuiltIns(.endpoint), null, .{}, &retained_zero);
    var zero_active = true;
    defer if (zero_active) preparation_zero.cancel();
    var preparation_one: model_adapter.Preparation = undefined;
    preparation_one.page.open(binding_one);
    try preparation_one.init(std.testing.io, root, .{ .used = &used, .limit = 8 * 1024 * 1024 }, protocol.servedBuiltIns(.endpoint), null, .{}, &retained_one);
    var one_active = true;
    defer if (one_active) preparation_one.cancel();

    var records: [2]execution.CustodyRecord = @splat(.{});
    var custody = execution.CustodyPool.initialize(&records);
    const token_zero = custody.reserve().?;
    const token_one = custody.reserve().?;
    var permit_zero = store_module.DispatchPermit{ .binding = binding_zero };
    var permit_one = store_module.DispatchPermit{ .binding = binding_one };
    const attached_zero = try custody.attach(token_zero, &permit_zero);
    const attached_one = try custody.attach(token_one, &permit_one);
    var custody_slots = testEntries(2, .{
        .{ .model_preparing = .{ .token = token_zero, .binding = attached_zero } },
        .{ .model_preparing = .{ .token = token_one, .binding = attached_one } },
    });
    try checkSharedPreparation(&custody_slots, &.{ &preparation_zero, &preparation_one }, null);
    try std.testing.expectError(error.PreparationBindingMismatch, checkSharedPreparation(&custody_slots, &.{ &preparation_one, &preparation_zero }, null));
    custody_slots[1].slot = .{ .model_preparing = .{ .token = token_one, .binding = attached_zero } };
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&custody_slots, &.{ &preparation_zero, &preparation_one }, null));
    custody_slots[1].slot = .{ .model_preparing = .{ .token = token_one, .binding = attached_one } };
    try std.testing.expectError(error.PreparationOwnershipMismatch, checkSharedPreparation(&custody_slots, &.{&preparation_zero}, null));

    try custody.detach(token_zero);
    try custody.detach(token_one);
    try custody.cleanupComplete(token_zero);
    try custody.cleanupComplete(token_one);
    preparation_zero.cancel();
    zero_active = false;
    preparation_one.cancel();
    one_active = false;
}

test "model preparation rounds drive each lane's pages through the page source" {
    const testing = store_module.testing;
    const io = std.testing.io;
    const ScriptedPages = struct {
        const Call = struct { lane: u8, step: u8 };

        lanes: []const *model_adapter.Preparation,
        bindings: []const store_module.AttemptBinding,
        scripts: [2][]const model_adapter.PreparationProgress,
        taken: [8]Call = undefined,
        count: usize = 0,
        steps: [2]u8 = @splat(0),
        misrouted: bool = false,

        fn proceed(self: *@This(), binding: store_module.AttemptBinding, preparation: *model_adapter.Preparation) model_adapter.PreparationProgress {
            const lane: usize = for (self.lanes, 0..) |candidate, index| {
                if (candidate == preparation) break index;
            } else unreachable;
            if (!std.meta.eql(binding, self.bindings[lane])) self.misrouted = true;
            const step = self.steps[lane];
            self.steps[lane] += 1;
            self.taken[self.count] = .{ .lane = @intCast(lane), .step = step };
            self.count += 1;
            const script = self.scripts[lane];
            if (step >= script.len) return .{ .failed = error.UnscriptedPageRead };
            return script[step];
        }
    };
    const Case = struct {
        lanes: usize,
        scripts: [2][]const model_adapter.PreparationProgress,
        order: []const ScriptedPages.Call,
        failed: ?usize,
    };
    const cases = [_]Case{
        .{
            .lanes = 2,
            .scripts = .{ &.{.pending}, &.{ .read, .read, .pending } },
            .order = &.{ .{ .lane = 0, .step = 0 }, .{ .lane = 1, .step = 0 }, .{ .lane = 1, .step = 1 }, .{ .lane = 1, .step = 2 } },
            .failed = null,
        },
        .{
            .lanes = 2,
            .scripts = .{ &.{.pending}, &.{.{ .failed = error.ScriptedPageRead }} },
            .order = &.{ .{ .lane = 0, .step = 0 }, .{ .lane = 1, .step = 0 } },
            .failed = 1,
        },
        .{
            .lanes = 1,
            .scripts = .{ &.{ .read, .pending }, &.{} },
            .order = &.{ .{ .lane = 0, .step = 0 }, .{ .lane = 0, .step = 1 } },
            .failed = null,
        },
    };

    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
        var storage: store_module.Store = undefined;
        try testing.testingSqliteStore(&storage, &tmp, io);
        defer storage.close() catch unreachable;
        const first_session = try testing.configureTestSession(&storage, "lane-zero");
        try testing.submitTestMessage(&storage, &tmp, "lane-zero-task", "lane-zero-task", first_session.slice(), "work");
        const second_session = try testing.configureTestSession(&storage, "lane-one");
        try testing.submitTestMessage(&storage, &tmp, "lane-one-task", "lane-one-task", second_session.slice(), "work");
        var permits: [2]store_module.DispatchPermit = undefined;
        permits[0] = (try storage.admitNextModelAttempt(.{})).?.permit;
        permits[1] = (try storage.admitNextModelAttempt(.{})).?.permit;

        var host = Fixture{
            .io = io,
            .allocator = std.testing.allocator,
            .lease = undefined,
            .store = &storage,
        };
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, undefined);
        var records: [2]execution.CustodyRecord = @splat(.{});
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };

        var tokens: [2]execution.CustodyToken = undefined;
        var attached: [2]store_module.AttemptBinding = undefined;
        var preparations: [2]model_adapter.Preparation = undefined;
        var retained: [2]?named_scratch.Owner = @splat(null);
        var slot_entries: [2]SlotTable.Entry = undefined;
        var initial: [2]ExecutionSlot = undefined;
        for (0..case.lanes) |lane| {
            tokens[lane] = execution_state.custody.reserve().?;
            attached[lane] = try execution_state.custody.attach(tokens[lane], &permits[lane]);
            preparations[lane].page.open(attached[lane]);
            try preparations[lane].init(io, root, .{ .used = &host.scratch_used, .limit = 8 * 1024 * 1024 }, protocol.servedBuiltIns(.endpoint), null, .{}, &retained[lane]);
            initial[lane] = .{ .model_preparing = .{ .token = tokens[lane], .binding = attached[lane] } };
        }
        defer for (preparations[0..case.lanes]) |*preparation| {
            if (preparation.state.active) preparation.cancel();
        };
        run.slots = testSlots(slot_entries[0..case.lanes], initial[0..case.lanes]);

        var pointers: [2]*model_adapter.Preparation = .{ &preparations[0], &preparations[1] };
        var scripted = ScriptedPages{
            .lanes = pointers[0..case.lanes],
            .bindings = attached[0..case.lanes],
            .scripts = case.scripts,
        };
        var rounds: [2]LaneRound = undefined;
        for (0..case.lanes) |lane| {
            rounds[lane] = .{
                .preparation = &preparations[lane],
                .slot = run.slots.at(lane),
                .owner = run.slots.at(lane).*.model_preparing,
                .progress = .read,
            };
        }
        var listings: listing_slot.ListingArray(ListingWork) = .initFill(.{ .fetch = undefined, .credential = null, .response = null });
        const requests: Requests = .{ .fixed = &preparations[0].request };
        advanceRounds(&run, null, requests, &listings, rounds[0..case.lanes], &scripted);

        try std.testing.expect(!scripted.misrouted);
        try std.testing.expectEqualSlices(ScriptedPages.Call, case.order, scripted.taken[0..scripted.count]);
        for (0..case.lanes) |lane| {
            if (case.failed == lane) {
                try std.testing.expect(std.meta.activeTag(run.slots.at(lane).*) == .free);
                try std.testing.expect(!preparations[lane].state.active);
            } else {
                try std.testing.expect(std.meta.activeTag(run.slots.at(lane).*) == .model_preparing);
                try std.testing.expect(preparations[lane].state.active);
            }
        }
        for (0..case.lanes) |lane| {
            if (std.meta.activeTag(run.slots.at(lane).*) == .model_preparing) {
                try execution_state.custody.detach(tokens[lane]);
                try execution_state.custody.cleanupComplete(tokens[lane]);
            }
        }
        try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
    }
}

test "store pages proceedSet drives real preparations like a one-page reference" {
    const testing = store_module.testing;
    const io = std.testing.io;
    const Case = struct { stale: ?usize };
    const cases = [_]Case{ .{ .stale = null }, .{ .stale = 1 } };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
        var storage: store_module.Store = undefined;
        try testing.testingSqliteStore(&storage, &tmp, io);
        defer storage.close() catch unreachable;
        const first_session = try testing.configureTestSession(&storage, "lane-zero");
        try testing.submitTestMessage(&storage, &tmp, "lane-zero-task", "lane-zero-task", first_session.slice(), "work");
        const second_session = try testing.configureTestSession(&storage, "lane-one");
        try testing.submitTestMessage(&storage, &tmp, "lane-one-task", "lane-one-task", second_session.slice(), "work");
        const third_session = try testing.configureTestSession(&storage, "lane-two");
        try testing.submitTestMessage(&storage, &tmp, "lane-two-task", "lane-two-task", third_session.slice(), "work");
        var permits: [3]store_module.DispatchPermit = undefined;
        for (&permits) |*permit| permit.* = (try storage.admitNextModelAttempt(.{})).?.permit;

        var host = Fixture{
            .io = io,
            .allocator = std.testing.allocator,
            .lease = undefined,
            .store = &storage,
        };
        var host_parts: TestParts = undefined;
        host_parts.attach(&host, undefined);
        var records: [3]execution.CustodyRecord = @splat(.{});
        var execution_state: execution_owner.Execution = undefined;
        execution_state.init(&records, null, &host_parts.lifecycle, &host.scratch_used, null);
        const shared = testing_parts.sharedOf(&host);
        const store_pages: StorePages = .{ .store = shared.store, .probes = shared.probes };

        var tokens: [3]execution.CustodyToken = undefined;
        var attached: [3]store_module.AttemptBinding = undefined;
        var preparations: [3]model_adapter.Preparation = undefined;
        var references: [3]model_adapter.Preparation = undefined;
        var retained: [3]?named_scratch.Owner = @splat(null);
        var reference_retained: [3]?named_scratch.Owner = @splat(null);
        for (0..3) |lane| {
            tokens[lane] = execution_state.custody.reserve().?;
            attached[lane] = try execution_state.custody.attach(tokens[lane], &permits[lane]);
            preparations[lane].page.open(attached[lane]);
            try preparations[lane].init(io, root, .{ .used = &host.scratch_used, .limit = 8 * 1024 * 1024 }, protocol.servedBuiltIns(.endpoint), null, .{}, &retained[lane]);
            references[lane].page.open(attached[lane]);
            try references[lane].init(io, root, .{ .used = &host.scratch_used, .limit = 8 * 1024 * 1024 }, protocol.servedBuiltIns(.endpoint), null, .{}, &reference_retained[lane]);
        }
        defer for (&preparations) |*preparation| {
            if (preparation.state.active) preparation.cancel();
        };
        defer for (&references) |*reference| {
            if (reference.state.active) reference.cancel();
        };

        var rounds: [3]LaneRound = undefined;
        for (0..3) |lane| {
            const progress: model_adapter.PreparationProgress = if (lane == 2)
                .pending
            else
                preparations[lane].advance(model_adapter.preparation_byte_allowance, model_adapter.preparation_item_allowance);
            rounds[lane] = .{
                .preparation = &preparations[lane],
                .slot = undefined,
                .owner = .{ .token = tokens[lane], .binding = attached[lane] },
                .progress = progress,
            };
        }
        for (0..2) |lane| try std.testing.expect(std.meta.activeTag(rounds[lane].progress) == .read);
        try std.testing.expect(std.meta.activeTag(rounds[2].progress) == .pending);
        if (case.stale) |lane| preparations[lane].page.binding.turn_id += 1;
        const stages = [_]@TypeOf(preparations[0].state.stage){ preparations[0].state.stage, preparations[1].state.stage, preparations[2].state.stage };

        var passes: usize = 0;
        while (pagesNeeded(rounds[0..])) : (passes += 1) {
            try std.testing.expect(passes < 1024);
            store_pages.proceedSet(rounds[0..]);
        }

        try std.testing.expect(std.meta.activeTag(rounds[2].progress) == .pending);
        try std.testing.expectEqual(stages[2], preparations[2].state.stage);
        try std.testing.expect(preparations[2].state.active);
        if (case.stale) |stale| {
            try std.testing.expect(std.meta.activeTag(rounds[stale].progress) == .failed);
            try std.testing.expect(rounds[stale].progress.failed == error.StaleAttemptBinding);
            try std.testing.expectEqual(stages[stale], preparations[stale].state.stage);
            try std.testing.expect(preparations[stale].state.active);
            try std.testing.expect(preparations[stale].page.read != null);
        }
        for (0..2) |lane| {
            if (case.stale == lane) continue;
            var reference_progress = references[lane].advance(model_adapter.preparation_byte_allowance, model_adapter.preparation_item_allowance);
            while (std.meta.activeTag(reference_progress) == .read) {
                try storage.readRequestPage(&references[lane].page);
                reference_progress = references[lane].proceed();
            }
            try std.testing.expectEqual(std.meta.activeTag(reference_progress), std.meta.activeTag(rounds[lane].progress));
            try std.testing.expectEqual(references[lane].state.stage, preparations[lane].state.stage);
            try std.testing.expectEqual(references[lane].state.active, preparations[lane].state.active);
        }

        for (0..3) |lane| {
            try execution_state.custody.detach(tokens[lane]);
            try execution_state.custody.cleanupComplete(tokens[lane]);
        }
        try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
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
    var slots_entries: [1]SlotTable.Entry = undefined;
    run.slots = testSlots(&slots_entries, &.{.{ .named_scratch = .{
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
    try checkSlotCustodyAgreement(run.slots.entries(), &execution_state.custody, null);
    try checkSharedPreparation(run.slots.entries(), &.{}, null);
    try std.testing.expectEqual(@as(usize, 1), execution_state.custody.occupied());
    try std.testing.expectEqual(@as(usize, 0), run.slots.entries().len - run.slots.occupied);
    try std.testing.expectEqual(@as(u64, 9), scratch_used.load(.acquire));
    _ = try scratch.statFile(std.testing.io, "named-direct.tmp", .{});

    try std.testing.expect(!advanceRetainedCleanup(&run, start, &retry_at));

    removal_gate.store(false, .release);
    try std.testing.expect(advanceRetainedCleanup(&run, retry_at, &retry_at));
    reclaimed = true;
    try execution_state.custody.checkFree(token);
    try checkSlotCustodyAgreement(run.slots.entries(), &execution_state.custody, null);
    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
    try std.testing.expectEqual(@as(usize, 1), run.slots.entries().len - run.slots.occupied);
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
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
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
        var slots_entries: [1]SlotTable.Entry = undefined;
        run.slots = testSlots(&slots_entries, &.{.{ .model_preparing = .{
            .token = token,
            .binding = binding,
        } }});
        _ = host.lifecycle.advance(phase);
        var listings: listing_slot.ListingArray(ListingWork) = .initFill(.{ .fetch = undefined, .credential = null, .response = null });
        try std.testing.expect(advanceModelPreparation(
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
    for ([_]enum { codec_declined, ordered_limit, damaged }{ .codec_declined, .ordered_limit, .damaged }) |case| {
        const ordered_limit = case == .ordered_limit;
        const damaged = case == .damaged;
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
        if (damaged) try store_module.testing.exec(
            &storage,
            "UPDATE content SET private=1 WHERE content_id=(SELECT instructions_content_id FROM session_revision WHERE session_ref=?1)",
            .{configured.accepted.session.slice()},
        );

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
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
        run.scratch_budget = .{ .used = &host.scratch_used, .limit = if (ordered_limit) 2 * 1024 * 1024 else 1024 * 1024 };
        var counted: CountedEndpoint = undefined;
        if (ordered_limit) {
            try counted.init(root, run.scratch_budget.?);
            served.table.set(provider_route.nameOf(.codex), .{ .endpoint = counted.peer.url(), .credential = .none }) catch unreachable;
        }
        defer if (ordered_limit) counted.deinit();
        if (ordered_limit) {
            try counted.positiveControl(&tmp);
            try std.testing.expectEqual(@as(usize, 1), counted.requests);
            try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
        }
        const token = execution_state.custody.reserve().?;
        const binding = try execution_state.custody.attach(token, &admitted.permit);
        var slots_entries: [1]SlotTable.Entry = undefined;
        run.slots = testSlots(&slots_entries, &.{.{ .model_preparing = .{ .token = token, .binding = binding } }});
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
            finishCustodyNow(&run, run.slots.at(0));
        };
        var advances: usize = 0;
        var scratch_written = false;
        while (run.slots.at(0).* != .free) : (advances += 1) {
            try std.testing.expect(advances < if (ordered_limit) @as(usize, 65536) else 4096);
            try std.testing.expect(advanceModelPreparation(&run, if (ordered_limit) &counted.reactor else null, 0, &preparation, .{ .fixed = &preparation.request }, &listings, 64, 4));
            scratch_written = scratch_written or host.scratch_used.load(.acquire) != 0;
        }
        if (!damaged) try std.testing.expect(advances > 1 and scratch_written);
        try std.testing.expect(retained == null);
        try std.testing.expect(!preparation.state.active and !preparation.page.active);
        try std.testing.expectEqual(@as(u64, 0), host.scratch_used.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
        try std.testing.expect(!storage.isFenced() and host.lifecycle.launchAllowed());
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
        var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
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
        var slot_entries: [1]SlotTable.Entry = undefined;
        run.slots = testSlots(&slot_entries, &.{.{ .model_preparing = owner }});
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
            var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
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
            var slots_entries: [1]SlotTable.Entry = undefined;
            run.slots = testSlots(&slots_entries, &.{.{ .bash_preparing = .{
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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
    var slot_entries: [custody.len]SlotTable.Entry = undefined;
    run.slots = testSlots(&slot_entries, &.{});
    run.bash_scan = .fixed((&test_places)[0..1]);
    var memo_entries: [custody.len]model_adapter.HistoryMemos.Entry = undefined;
    run.history_memos = .of(&memo_entries, "");
    defer run.history_memos.deinit(std.testing.io);
    var mcp_calls: server_mcp.Calls = .{};
    defer mcp_calls.shutdown(.{ .allocator = host.allocator, .io = host.io, .retention = host.retention });
    var native: NativeTurn = .{
        .mcp = &mcp_calls,
        .run = &run,
        .reactor = null,
        .workspace = undefined,
        .measurement = undefined,
        .attempts = .{ .store = &storage, .lifecycle = host.lifecycle, .probes = host.probes, .custody = &execution_state.custody, .background_after_ms = 30_000 },
    };
    try std.testing.expect(native.runCoreAction() == .admitted);
    try std.testing.expect(native.runCoreAction() == .no_work);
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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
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

fn listOf(comptime names: []const []const u8) []const u8 {
    const Script = @import("mcp/test_server.zig");
    const body = comptime blk: {
        var text: []const u8 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[";
        for (names, 0..) |name, index| {
            if (index != 0) text = text ++ ",";
            text = text ++ "{\"name\":\"" ++ name ++ "\",\"inputSchema\":{\"type\":\"object\"}}";
        }
        break :blk text ++ "]}}";
    };
    return Script.jsonReply(body);
}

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

test "a model reload settles in the pass that asks, and a find_tools search finds the tool once its list lands" {
    const testing = store_module.testing;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: ReloadScript = undefined;
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    try fixture.start(&mcp_client, listOf(&.{ "alpha", "gamma" }), &.{listOf(&.{ "alpha", "beta" })});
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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };

    try std.testing.expectEqual(@as(u64, 1), owner.rows[0].ask_generation.load(.acquire));
    try std.testing.expectEqual(execution_turn.Admission.admitted, runFindTools(&run, &input));
    try std.testing.expectEqual(@as(u64, 2), owner.rows[0].ask_generation.load(.acquire));
    var text: [256]u8 = undefined;
    try std.testing.expectEqualStrings(reload_asked_one, try reloadText(&storage, session, input.binding.action_id, &text));
    try std.testing.expect(!storage.isFenced());

    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(io, &storage, 0));
    try std.testing.expect((try store_module.testing.hasHostTool(&storage, "beta")));
    try std.testing.expect(!(try store_module.testing.hasHostTool(&storage, "gamma")));
    const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try testing.settleItemsForTesting(&storage, &tmp, continuation, &.{"{\"type\":\"message\",\"id\":\"done\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}"}, "done");
    var search_cwd: [protocol.max_workspace_bytes]u8 = undefined;
    var search_configure = try testing.completeConfiguration("reload-search-config", "", try testing.canonicalCwd(io, &search_cwd), "model-a");
    search_configure.configuration.tools = try .of(&.{ "beta", "find_tools" });
    search_configure.configuration.loaded_tools = try .of(&.{"find_tools"});
    const search = (try storage.configure(&search_configure, .{})).accepted.session;
    try testing.submitTestMessage(&storage, &tmp, "reload-search-config-message", "reload-search-config-message", search.slice(), "search");
    const search_model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store_module.settleCallsForTesting(&storage, &tmp, search_model, "reload-search-calls", &.{.{
        .item_id = "item-1",
        .name = "find_tools",
        .encoded_call_id = "call-1",
        .decoded_call_id = "call-1",
        .encoded_arguments = "{\\\"words\\\":\\\"beta\\\"}",
        .decoded_arguments = "{\"words\":\"beta\"}",
    }});
    const search_input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    try std.testing.expectEqual(execution_turn.Admission.admitted, runFindTools(&run, &search_input));
    var found: [512]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, try reloadText(&storage, search, search_input.binding.action_id, &found), "- beta: ") != null);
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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };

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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };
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
    var entries: [1]SlotTable.Entry = undefined;
    var run: Run = .{ .shared = undefined, .settings = undefined, .execution = undefined, .custody = &custody };
    run.slots = testSlots(&entries, &.{.{ .provider = .{ .owner = .{ .token = custody.reserve().?, .binding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 2, .attempt_ordinal = 1 } } } }});
    var active: server_mcp.Active = .{ .attempt = .{ .parts = undefined, .token = custody.reserve().?, .labels = undefined, .background_after_ms = null, .binding = .{ .session = "abcdef".*, .turn_id = 3, .parent_operation_id = 4, .action_id = 5 } } };
    var mcp: server_mcp.Calls = .{};
    defer mcp.entries.deinit(std.testing.allocator);
    var turn: NativeTurn = .{ .run = &run, .reactor = null, .workspace = undefined, .measurement = undefined, .mcp = &mcp, .attempts = undefined };
    const actions = turn.activeActions();
    const models = turn.activeOperations();
    try std.testing.expectEqual(records.len, actions.maximum_exclusions);
    try std.testing.expectEqual(entries.len, models.maximum_exclusions);
    try mcp.entries.append(std.testing.allocator, &active);
    try std.testing.expect(actions.contains(5) and !models.contains(5));
    try std.testing.expect(models.contains(2) and !actions.contains(2));
    _ = mcp.entries.pop();
    try std.testing.expect(!actions.contains(5));
}

test "aggregate custody reconciles MCP and slots and rejects tokens shared across populations" {
    var records: [3]execution.CustodyRecord = @splat(.{});
    var custody = execution.CustodyPool.initialize(&records);
    const model_token = custody.reserve().?;
    var model_permit: store_module.DispatchPermit = .{ .binding = .{ .session = "abcdef".*, .turn_id = 1, .operation_id = 2, .attempt_ordinal = 1 } };
    const model_binding = try custody.attach(model_token, &model_permit);
    const slots = testEntries(1, .{.{ .provider = .{ .owner = .{ .token = model_token, .binding = model_binding } } }});
    const action_token = custody.reserve().?;
    var action_permit: store_module.ActionDispatchPermit = .{ .binding = .{ .session = "abcdef".*, .turn_id = 3, .parent_operation_id = 4, .action_id = 5 } };
    const action_binding = try custody.attach(action_token, &action_permit);
    var active: server_mcp.Active = .{ .attempt = .{ .parts = undefined, .token = action_token, .labels = undefined, .background_after_ms = null, .binding = action_binding } };
    var mcp: server_mcp.Calls = .{};
    defer mcp.entries.deinit(std.testing.allocator);
    try mcp.entries.append(std.testing.allocator, &active);
    try checkSlotCustodyAgreement(&slots, &custody, &mcp);
    try custody.consumeLaunchAuthority(action_token, .{ .action = action_binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null);
    try std.testing.expectError(error.DispatchPermitConsumed, custody.consumeLaunchAuthority(action_token, .{ .action = action_binding }, std.Io.Clock.Timestamp.now(std.testing.io, .awake), null));
    try std.testing.expect(custody.claimTerminalDelivery(action_token));
    try std.testing.expect(!custody.claimTerminalDelivery(action_token));
    active.attempt.token = model_token;
    try std.testing.expectError(error.DuplicateExecutionToken, checkSlotCustodyAgreement(&slots, &custody, &mcp));
    active.attempt.token = action_token;
    try mcp.entries.append(std.testing.allocator, &active);
    try std.testing.expectError(error.DuplicateExecutionToken, checkSlotCustodyAgreement(&slots, &custody, &mcp));
    _ = mcp.entries.pop();
    active.attempt.binding.action_id += 1;
    try std.testing.expectError(error.ForeignLaunchAuthority, checkSlotCustodyAgreement(&slots, &custody, &mcp));
    active.attempt.binding = action_binding;
    _ = mcp.entries.pop();
    try std.testing.expectError(error.OrphanedExecutionCustody, checkSlotCustodyAgreement(&slots, &custody, &mcp));
    try mcp.entries.append(std.testing.allocator, &active);
    try checkSlotCustodyAgreement(&slots, &custody, &mcp);
    _ = mcp.entries.pop();
    try custody.detach(action_token);
    try custody.cleanupComplete(action_token);
    try checkSlotCustodyAgreement(&slots, &custody, &mcp);
    try custody.detach(model_token);
    try custody.cleanupComplete(model_token);
    try checkSlotCustodyAgreement(&.{}, &custody, &mcp);
}

const PendingOverflowFixture = struct {
    tmp: std.testing.TmpDir,
    storage: store_module.Store,
    root: [protocol.max_store_bytes]u8,
    root_length: usize,
    lease: platform.StoreLease,
    records: [3]execution.CustodyRecord = @splat(.{}),
    slot_entries: [3]SlotTable.Entry = undefined,
    sessions: [3]protocol.Bounded(protocol.max_session_bytes) = @splat(.{}),
    host: Fixture,
    run: Run,
    parts: TestParts = undefined,
    execution: execution_owner.Execution = undefined,
    work: pages.Mapped(Workspace),
    entries: [4]output_retention.Entry = @splat(.{}),
    retention: output_retention.Queue,

    fn init(self: *PendingOverflowFixture) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try store_module.testingStoreWith(&.{ .engine = .sqlite }, &self.storage, &self.tmp, std.testing.io, .{});
        errdefer self.storage.close() catch unreachable;
        self.root_length = try self.tmp.dir.realPath(std.testing.io, &self.root);
        self.lease.paths = .{};
        try self.lease.paths.scratch.set(self.path());
        self.host = .{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = &self.lease, .store = &self.storage };
        self.parts.attach(&self.host, &self.lease);
        self.execution.init(&self.records, null, &self.parts.lifecycle, &self.host.scratch_used, null);
        self.run = .{ .shared = testing_parts.sharedOf(&self.host), .settings = testing_parts.settingsOf(&self.host), .execution = &self.execution, .custody = self.execution.attempts(&self.storage, self.host.probes, null).custody };
        self.retention = output_retention.Queue.initialize(std.testing.io, self.path(), self.budget(), &self.entries);
        self.run.shared.retention = &self.retention;
        self.run.slots = testSlots(&self.slot_entries, &.{});
        self.work = try pages.Mapped(Workspace).map();
        self.work.value.model_admission.init();
    }

    fn path(self: *PendingOverflowFixture) []const u8 {
        return self.root[0..self.root_length];
    }

    fn budget(self: *PendingOverflowFixture) ScratchBudget {
        return .{ .used = &self.host.scratch_used, .limit = 4 * 1024 * 1024 };
    }

    fn deinit(self: *PendingOverflowFixture) void {
        for (self.run.slots.entries()) |*entry| if (entry.slot == .model_preparing) finishCustodyNow(&self.run, &entry.slot);
        shutdownExecution(&self.run, self.work.value);
        self.work.unmap();
        self.retention.cleanupAll();
        self.storage.close() catch unreachable;
        self.tmp.cleanup();
    }

    fn admit(self: *PendingOverflowFixture, index: usize, key: []const u8, compound: bool) !AttemptOwner {
        const session = try store_module.testing.configureTestSession(&self.storage, key);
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
        const token = self.run.custody.reserve().?;
        const binding = try attachSlot(&self.run, self.run.slots.at(index), token, &admission.permit);
        return .{ .token = token, .binding = binding, .purpose = if (compound) .compaction else .assistant_response };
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
        moveSlot(&self.run, self.run.slots.at(index), .model_failure_preparing, .{ .owner = owner, .response = response });
        try std.testing.expectEqualStrings("ddddddddddddddddddddddddddddddddddddd", self.run.slots.at(index).model_failure_preparing.response.state(PendingFailure).diagnostic.slice());
    }

    fn expectReleased(self: *PendingOverflowFixture) !void {
        try std.testing.expectEqual(@as(u64, 0), self.host.scratch_used.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), self.run.custody.occupied());
        try std.testing.expectEqual(@as(usize, 0), self.run.slots.occupied);
        try std.testing.expect(!self.storage.isFenced());
    }
};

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
    for (owners, 0..) |owner, index| {
        var name: [32]u8 = undefined;
        const file = try fixture.tmp.dir.createFile(std.testing.io, try std.fmt.bufPrint(&name, "walk-request-{d}", .{index}), .{ .read = true });
        const request: provider.PreparedRequest = .{ .file = file, .length = 0, .charged = 0, .structured_output = false, .provider = provider_route.nameOf(.codex), .codec = .@"openai-responses/2", .headers = .{ .count = 0 } };
        var retained: ?named_scratch.Owner = null;
        var transfer: provider.Transfer = undefined;
        try transfer.start(&reactor, &request, owner.binding, .{}, &retained);
        moveSlot(&fixture.run, fixture.run.slots.at(index), .provider, .{ .owner = owner, .transfer = transfer });
    }
    const parked = fixture.run.slots.at(1);
    const ticket = launchTicket(&fixture.run, &owners[1].binding.session, "test", false).?;
    try std.testing.expectEqual(store_module.TicketState.durable, fixture.storage.ticketStateWithTiming(ticket, null));
    setLaunchTicket(&fixture.run, parked, ticket);
    try std.testing.expectEqual(@as(usize, 1), fixture.run.slots.count(.launching));
    try std.testing.expectEqual(@as(usize, 1), fixture.run.slots.count(.provider));
    try std.testing.expect(advanceDurableLaunches(&fixture.run, &reactor));
    try std.testing.expectEqual(@as(usize, 0), fixture.run.slots.count(.launching));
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
    var commands = [_]bash.Execution{ testExecution(later, started, 20, (try bash.ReadySet.open()).handle), testExecution(sooner, started, 10, (try bash.ReadySet.open()).handle) };
    defer for (commands) |command| if (command.exit_watch) |idle| {
        _ = std.c.close(idle);
    };
    defer for (0..commands.len) |index| run.slots.set(run.slots.at(index), .free);
    for (&commands, 0..) |*command, index| {
        const slot = run.slots.at(index);
        run.slots.set(slot, .{ .bash = .{ .attempt = .{ .parts = undefined, .token = undefined, .labels = undefined, .background_after_ms = null, .binding = .{ .session = "abcdef".*, .turn_id = 1, .parent_operation_id = 1, .action_id = index } }, .execution = command } });
        changeBash(run, slot, watchBash, .{ run.bash_ready.?, @as(u32, @intCast(index)) });
    }
    const later_deadline = commands[0].lifecycle.view().deadline.?;
    const sooner_deadline = commands[1].lifecycle.view().deadline.?;
    const tick: std.Io.Clock.Duration = .{ .raw = .fromNanoseconds(1), .clock = .awake };

    try std.testing.expect(!advanceBash(run, fixture.work.value, sooner_deadline.subDuration(tick)));
    try std.testing.expectEqual(@as(usize, 2), run.slots.count(.bash_quiet));
    try std.testing.expectEqual(commands[1].deadlineNs(), run.quiet_deadline_ns);

    try std.testing.expect(advanceBash(run, fixture.work.value, sooner_deadline));
    try std.testing.expect(commands[1].lifecycle.view().phase != .running);
    try std.testing.expectEqual(.running, commands[0].lifecycle.view().phase);
    try std.testing.expectEqual(run.slots.at(1), run.slots.first(.bash).?);
    try std.testing.expectEqual(run.slots.at(0), run.slots.first(.bash_quiet).?);
    try std.testing.expectEqual(commands[0].deadlineNs(), run.quiet_deadline_ns);
    run.slots.set(run.slots.at(1), .free);

    try std.testing.expect(!advanceBash(run, fixture.work.value, later_deadline.subDuration(tick)));
    try std.testing.expectEqual(.running, commands[0].lifecycle.view().phase);
    try std.testing.expectEqual(@as(usize, 1), run.slots.count(.bash_quiet));

    try std.testing.expect(advanceBash(run, fixture.work.value, later_deadline));
    try std.testing.expect(commands[0].lifecycle.view().phase != .running);
    try std.testing.expectEqual(@as(usize, 0), run.slots.count(.bash_quiet));
    try std.testing.expectEqual(std.math.maxInt(u64), run.quiet_deadline_ns);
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
    try std.testing.expect(fixture.run.slots.at(0).model_failure_preparing.response.state(PendingFailure).floor.stage == .walk);
    try std.testing.expect(fixture.run.slots.at(1).model_failure_preparing.response.state(PendingFailure).floor.stage == .start);
    try std.testing.expect(advancePendingFailure(&fixture.run));
    try std.testing.expect(fixture.run.slots.at(1).model_failure_preparing.response.state(PendingFailure).floor.stage == .walk);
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
    moveSlot(&fixture.run, fixture.run.slots.at(2), .provider, .{ .owner = normal, .transfer = transfer });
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
    for ([_]enum { stop_cursor, stop_ready, fence, redo, lost_all, shutdown }{ .stop_cursor, .stop_ready, .fence, .redo, .lost_all, .shutdown }) |mode| {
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
        while (if (mode == .stop_ready) !pending.floor.ready else pending.floor.cursor == null) : (steps += 1) {
            try std.testing.expect(steps < 256);
            try std.testing.expect(advancePendingFailure(&fixture.run));
        }
        try std.testing.expect(fixture.host.scratch_used.load(.acquire) >= @sizeOf(PendingFailure));
        switch (mode) {
            .stop_cursor, .stop_ready => {
                var stop: protocol.SessionStopCommand = .{};
                try stop.key.set("pending-stop");
                try stop.session.set(fixture.sessions[0].slice());
                try std.testing.expect(fixture.storage.stopSession(&stop, .{}) == .accepted);
                reconcileControlsSince(&fixture.run, fixture.work.value);
            },
            .fence => {
                _ = fixture.host.lifecycle.advance(.fenced);
                try std.testing.expect(advancePendingFailure(&fixture.run));
            },
            .redo => releaseSlots(&fixture.run, fixture.work.value, .redo),
            .lost_all => releaseLost(&fixture.run, fixture.work.value, store_module.LostLanes.full),
            .shutdown => shutdownExecution(&fixture.run, fixture.work.value),
        }
        try fixture.expectReleased();
        const changes = fixture.run.slot_changes;
        releaseSlots(&fixture.run, fixture.work.value, .shutdown);
        try std.testing.expectEqual(changes, fixture.run.slot_changes);
        try fixture.expectReleased();
        try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&fixture.storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND last_failure_code IS NULL", .{owner.binding.operation_id}));
    }
}

test "a loss on no lane keeps every slot and its state" {
    const mapped = try pages.Mapped(PendingOverflowFixture).map();
    defer mapped.unmap();
    const fixture = mapped.value;
    fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
    try fixture.init();
    defer fixture.deinit();
    const owner = try fixture.admit(0, "pending-lost-none", true);
    try fixture.stage(0, owner);
    const changes = fixture.run.slot_changes;
    releaseLost(&fixture.run, fixture.work.value, store_module.LostLanes.empty);
    try std.testing.expectEqual(changes, fixture.run.slot_changes);
    try std.testing.expectEqual(@as(usize, 1), fixture.run.slots.count(.model_failure_preparing));
    try std.testing.expect(!fixture.work.value.model_admission.pending());
    try std.testing.expect(!fixture.storage.isFenced());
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
        moveSlot(&fixture.run, slot, .provider, .{ .owner = owner, .transfer = transfer });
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
        try checkSlotCustodyAgreement(fixture.run.slots.entries(), &fixture.execution.custody, null);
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
    var run: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &execution_state, .custody = &execution_state.custody };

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

test "dispatch recovers deferred MySQL loss and delivers each Message once" {
    const testing = store_module.testing;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store_module.Store = undefined;
    try testing.openLiveMysql(&storage, &tmp);
    defer storage.close() catch unreachable;
    const target = try testing.configureTestSession(&storage, "message-target");
    const caller = try store_module.testingConfigurePeerSender(&storage, "pump-sender");
    const first = try store_module.testingProposeMessageAgentCalls(&storage, &tmp, caller.slice(), &.{
        .{ .id = target.slice(), .text = "first" },
        .{ .id = target.slice(), .text = "second" },
    });
    _ = try storage.sendAgentMessage(first, target.slice(), .{});
    _ = try storage.sendAgentMessage((try storage.nextCoreWork(.fromFree(1, true))).?.action.binding, target.slice(), .{});
    var host = Fixture{ .io = std.testing.io, .allocator = std.testing.allocator, .lease = undefined, .store = &storage };
    var parts: TestParts = undefined;
    parts.attach(&host, undefined);
    var records: [1]execution.CustodyRecord = @splat(.{});
    var owner: execution_owner.Execution = undefined;
    owner.init(&records, null, host.lifecycle, &host.scratch_used, null);
    var entries: [1]SlotTable.Entry = undefined;
    var dispatch: Run = .{ .shared = testing_parts.sharedOf(&host), .settings = testing_parts.settingsOf(&host), .execution = &owner, .custody = &owner.custody, .slots = testSlots(&entries, &.{}) };
    const work = try pages.Mapped(Workspace).map();
    defer work.unmap();
    work.value.model_admission.init();
    defer work.value.model_admission.deinit();
    var measurement: lifecycle_measurement.Measurement = .{};
    var mcp: server_mcp.Calls = .{};
    var native: NativeTurn = .{ .run = &dispatch, .reactor = null, .workspace = work.value, .measurement = &measurement, .mcp = &mcp, .attempts = owner.attempts(&storage, host.probes, null) };
    host.lifecycle.store_redo = storage.redoFlag();
    host.lifecycle.turns_paused.store(true, .release);
    work.value.turn_state = .{};
    _ = execution_turn.serviceLifecycle(&work.value.turn_state, &native);
    const deferral = storage.queue().deferOnThisThread();
    defer deferral.end();
    const before = testing.mysqlReconnects(&storage);
    try testing.interruptMysqlGroup(&storage);
    defer if (storage.redoPending()) storage.finishRedo() catch unreachable;
    const outcome = execution_turn.run(&work.value.turn_state, &native);
    try std.testing.expect(storage.redoPending());
    try std.testing.expect(outcome == .continue_immediately);
    for (0..6) |_| {
        try std.testing.expect(execution_turn.run(&work.value.turn_state, &native) != .terminate);
        try std.testing.expect(!storage.redoPending());
    }
    try storage.closeGroup();
    try std.testing.expectEqual(before + 1, testing.mysqlReconnects(&storage));
    try std.testing.expect(host.lifecycle.launchAllowed());
    try std.testing.expectEqual(2, try testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE sender_session_ref=?1", .{caller.slice()}));
    try std.testing.expectEqual(2, try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='succeeded'", .{}));
}

test "settle conflicts name the same lane and lane zero" {
    try std.testing.expect(!settleConflicts(.empty, 3));
    try std.testing.expect(settleConflicts(.{ .mask = 1 << 3 }, 3));
    try std.testing.expect(!settleConflicts(.{ .mask = 1 << 2 }, 3));
    try std.testing.expect(settleConflicts(.{ .mask = 1 << lane_zero }, 3));
    try std.testing.expect(settleConflicts(.{ .mask = 1 << lane_zero }, lane_zero));
}

test "settle batch flushes a lane conflict and settles each completion on its own binding" {
    var phase: []const u8 = "admit two attempts on lane zero";
    errdefer std.debug.print("settle batch phase {s}\n", .{phase});
    const Bodies = struct {
        first: []const u8,
        second: []const u8,
    };
    const settleBody = struct {
        fn body(comptime text: []const u8, comptime id: []const u8) []const u8 {
            const item = "{\"type\":\"message\",\"id\":\"" ++ id ++ "\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"" ++ text ++ "\"}]}";
            return "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ item ++ "}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"" ++ id ++ "-response\",\"status\":\"completed\",\"output\":[" ++ item ++ "]}}\n\n";
        }
    }.body;
    var bodies: Bodies = .{ .first = settleBody("first completed", "first-answer"), .second = settleBody("second completed", "second-answer") };
    const mapped = try pages.Mapped(PendingOverflowFixture).map();
    defer mapped.unmap();
    const fixture = mapped.value;
    fixture.* = .{ .tmp = undefined, .storage = undefined, .root = undefined, .root_length = undefined, .lease = undefined, .host = undefined, .run = undefined, .work = undefined, .retention = undefined };
    try fixture.init();
    defer fixture.deinit();
    const first = try fixture.admit(0, "settle-first", false);
    const second = try fixture.admit(1, "settle-second", false);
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
    const launch = struct {
        fn start(fix: *PendingOverflowFixture, transport: *provider.Reactor, index: usize, owner: AttemptOwner, content: []const u8, response_bytes: usize) !void {
            var name: [32]u8 = undefined;
            const file = try fix.tmp.dir.createFile(std.testing.io, try std.fmt.bufPrint(&name, "settle-request-{d}", .{index}), .{ .read = true });
            try file.writeStreamingAll(std.testing.io, content);
            try file.sync(std.testing.io);
            try std.testing.expect(fix.budget().allocate(content.len));
            const request: provider.PreparedRequest = .{ .file = file, .length = content.len, .charged = content.len, .structured_output = false, .provider = provider_route.nameOf(.codex), .codec = .@"openai-responses/2", .headers = .{ .count = 0 } };
            var retained: ?named_scratch.Owner = null;
            var transfer: provider.Transfer = undefined;
            try transfer.start(transport, &request, owner.binding, .{ .response_workspace_bytes = response_bytes }, &retained);
            moveSlot(&fix.run, fix.run.slots.at(index), .provider, .{ .owner = owner, .transfer = transfer });
            transport.launch(&fix.run.slots.at(index).provider.transfer);
        }
    }.start;
    const response_bytes = @max(bodies.first.len, bodies.second.len);
    phase = "launch both transfers";
    try launch(fixture, &reactor, 0, first, "{\"marker\":\"first\"}", response_bytes);
    try launch(fixture, &reactor, 1, second, "{\"marker\":\"second\"}", response_bytes);
    phase = "both transfers finished before one completion call";
    try test_poll.waitUntil(std.testing.io, test_poll.after(std.testing.io, .fromSeconds(5)), .{
        .peer = peer,
        .reactor = &reactor,
    }, struct {
        fn finished(context: anytype) !bool {
            try context.reactor.client.drive(context.reactor);
            try context.peer.pump();
            try context.reactor.client.drive(context.reactor);
            return context.reactor.finishedCount() == 2;
        }
    }.finished);
    phase = "one completion call takes both completions";
    try std.testing.expect(serviceOneCompletion(&fixture.run, &reactor, fixture.work.value));
    phase = "both slots and custody released";
    try std.testing.expect(fixture.run.slots.at(0).* == .free);
    try std.testing.expect(fixture.run.slots.at(1).* == .free);
    try std.testing.expectEqual(@as(usize, 0), fixture.run.slots.occupied);
    try checkSlotCustodyAgreement(fixture.run.slots.entries(), fixture.run.custody, null);
    try std.testing.expectEqual(@as(usize, 0), fixture.run.custody.occupied());
    try std.testing.expect(!fixture.storage.isFenced());
    phase = "each answer settled on its own binding";
    for ([_]struct { owner: AttemptOwner, text: []const u8 }{ .{ .owner = first, .text = "first completed" }, .{ .owner = second, .text = "second completed" } }) |case| {
        const digest = protocol.contentDigest(case.text);
        try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&fixture.storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND resolution_code='answer' AND output_item_count=1", .{case.owner.binding.operation_id}));
        try std.testing.expectEqual(@as(u64, 1), try store_module.testing.queryU64(&fixture.storage, "SELECT count(*) FROM model_output_item i JOIN content c ON c.content_id=i.message_content_id WHERE i.operation_id=?1 AND c.digest=?2 AND c.byte_length=?3", .{ case.owner.binding.operation_id, store_module.testing.Blob{ .bytes = &digest }, case.text.len }));
    }
}

test "settle batch offers bash only to its first offer" {
    var offered = false;
    try std.testing.expect(claimBashOffer(&offered));
    try std.testing.expect(!claimBashOffer(&offered));
    try std.testing.expect(!claimBashOffer(&offered));
}
