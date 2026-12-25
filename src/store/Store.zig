const DispatchWake = @import("../DispatchWake.zig");
const store_slice = @import("../store_slice.zig");
const K = @import("build_options").store_lanes;
comptime {
    std.debug.assert(K >= 1 and K <= store_slice.max_count);
}
pub const compiled_lanes: u8 = K;

pub fn hostLanes(mysql: bool) u8 {
    return if (mysql) K else 1;
}
const lane_turns = @import("lane_turns.zig");
const std = @import("std");
const EntryPoint = @import("entry_point.zig").EntryPoint;
const mail_ready = @import("mail_ready.zig");
const stderr = @import("../stderr.zig");
const command_reply = @import("../command_reply.zig");
const store_schema = @import("schema.zig");
const attempt = @import("../attempt.zig");
const activity_facts = @import("../activity_facts.zig");
const conversation_read = @import("../conversation_read.zig");
const session_list = @import("../session_list.zig");
const activity_read = @import("../activity_read.zig");
const tool_proposal = @import("../tool_proposal.zig");
const workspace_path = @import("../workspace_path.zig");
const store_path = @import("../store_path.zig");
const provider_route = @import("../provider_route.zig");
const connection_pause = @import("../connection_pause.zig");
const content_string = @import("../content_string.zig");
const Bounded = @import("../bounded.zig").Bounded;
const model_capability = @import("../model_capability.zig");
const session_id = @import("../session_id.zig");
const cli_value = @import("../cli_value.zig");
const content_custody = @import("../content_custody.zig");
const command_input = @import("../command_input.zig");
const retry_policy = @import("../retry_policy.zig");
const change_ring = @import("../change_ring.zig");
const Guarded = @import("../guarded.zig").Guarded;
const action_domain = @import("domain/action.zig");
const action_value = @import("domain/action_value.zig");
const action_task_domain = @import("domain/action_task.zig");
const history_import_domain = @import("domain/history_import.zig");
const import_open = @import("domain/import_open.zig");
const import_result = @import("domain/import_result.zig");
const app_call_domain = @import("domain/app_call.zig");
const app_call_steps = @import("domain/app_call_steps.zig");
const action_control_domain = @import("domain/action_control.zig");
const command_domain = @import("domain/command.zig");
const configuration_domain = @import("domain/configuration.zig");
const skills_domain = @import("domain/skills.zig");
const content_domain = @import("domain/content.zig");
const content_parts = @import("domain/content_parts.zig");
const tool_set_domain = @import("domain/tool_set.zig");
const tool_offer_domain = @import("domain/tool_offer.zig");
const model_facts_domain = @import("domain/model_facts.zig");
const model_catalog = @import("../model_catalog.zig");
const tool_record = @import("../tool_record.zig");
const historical_domain = @import("domain/historical.zig");
const model_admission_domain = @import("domain/model_admission.zig");
const readiness_domain = @import("domain/readiness.zig");
const model_settlement_domain = @import("domain/model_settlement.zig");
const action_read_domain = @import("domain/action_read.zig");
const DiagnosticReading = @import("domain/diagnostic_read.zig").Reading;
const reads_domain = @import("domain/reads.zig");
const report_domain = @import("domain/report.zig");
const session_list_read = @import("domain/session_list_read.zig");
const session_report_read = @import("domain/session_report_read.zig");
const rsql = @import("rsql.zig");
const store_access = @import("access.zig");
const agents_md_domain = @import("domain/agents_md.zig");
const write_batch = @import("write_batch.zig");
const CommitCause = write_batch.CommitCause;
const pass_plan = @import("pass_plan.zig");
const transition = @import("transition.zig");
const ready_set = @import("../ready_set.zig");
const Access = store_access.Access;
const EdgeAccess = store_access.EdgeAccess;
const ReadAccess = reads_domain.ReadAccess;
const EdgeReadAccess = reads_domain.EdgeReadAccess;
const Engine = @import("engine.zig").Engine;
const EngineFailure = @import("engine.zig").Failure;
const Sqlite = @import("engine/Sqlite.zig");
const Kind = @import("../store_target.zig").Kind;
const Mysql = @import("engine/Mysql.zig");
const mysql_connection = @import("wire/mysql_connection.zig");
const ActionAttemptAdmission = action_domain.ActionAttemptAdmission;
const ActionAttemptBinding = action_domain.ActionAttemptBinding;
const AgentStart = command_domain.AgentStart;
const CoreActionInput = action_domain.CoreActionInput;
const CoreWork = action_domain.CoreWork;
const ActionResolutionCode = action_domain.ActionResolutionCode;
const ActionSettlement = action_domain.ActionSettlement;
const ActiveOperationFilter = action_domain.ActiveOperationFilter;
const AttemptAdmission = model_admission_domain.AttemptAdmission;
const ActionExecutionInput = action_domain.ActionExecutionInput;
const ReadyAction = action_domain.ReadyAction;
const CommandObservation = command_domain.CommandObservation;
const ConfigureReply = configuration_domain.ConfigureReply;
const Found = @import("access.zig").Found;
const ContentLocation = content_domain.ContentLocation;
const ContentReference = content_domain.ContentReference;
const CurrentConfiguration = configuration_domain.CurrentConfiguration;
const RequestPage = historical_domain.RequestPage;
const MessageReply = command_domain.MessageReply;
const ModelAdmissionKind = model_admission_domain.ModelAdmissionKind;
const DispatchWork = model_admission_domain.DispatchWork;
const ModelFailure = model_settlement_domain.ModelFailure;
const Evidence = @import("../diagnostic.zig").Evidence;
const diagnostic_read = @import("../diagnostic_read.zig");
const ModelFailureClass = model_settlement_domain.ModelFailureClass;
const ModelInterruptionReply = command_domain.ModelInterruptionReply;
const ModelOperationKind = historical_domain.ModelOperationKind;
const PermissionDecisionReply = command_domain.PermissionDecisionReply;
const PrefixSeal = historical_domain.PrefixSeal;
const SessionObservation = reads_domain.SessionObservation;
const SessionStopReply = command_domain.SessionStopReply;
const SessionArchiveReply = command_domain.SessionArchiveReply;
const SessionPinReply = command_domain.SessionPinReply;
const SessionRetryReply = @import("../command_reply.zig").SessionRetryReply;
const SupersedingControl = action_domain.SupersedingControl;
const ValidatedOutput = model_settlement_domain.ValidatedOutput;
const Queue = @import("queue.zig").Queue;
const Syncer = @import("syncer.zig").Syncer;
const Serial = @import("syncer.zig").Serial;
pub const Ticket = struct { lane: u8, serial: Serial };
pub const TicketSet = struct {
    items: [store_slice.max_count]Ticket = undefined,
    len: u8 = 0,

    pub fn slice(set: *const TicketSet) []const Ticket {
        return set.items[0..set.len];
    }
};
pub const LostLanes = std.bit_set.IntegerBitSet(store_slice.max_count);
pub const TicketTiming = @import("ticket_timing.zig").Publication;
pub const TicketState = enum {
    durable,
    pending,
    lost,
    redone,
};

pub const Observed = command_reply.Observed;
const mysql_metrics = @import("engine/mysql_metrics.zig");
pub const metrics_enabled = mysql_metrics.enabled;

pub const MailPumpOwner = struct {
    mutex: std.Io.Mutex = .init,
    released: std.Io.Condition = .init,
    state: State = .idle,
    waiting: if (@import("builtin").is_test) std.atomic.Value(usize) else void = if (@import("builtin").is_test) .init(0) else {},

    const State = union(enum) {
        idle,
        claimed: std.Thread.Id,

        fn apply(state: *State, event: union(enum) { claim: std.Thread.Id, release: std.Thread.Id }) void {
            state.* = switch (event) {
                .claim => |me| claimed: {
                    std.debug.assert(state.* == .idle);
                    break :claimed .{ .claimed = me };
                },
                .release => |me| released: {
                    std.debug.assert(state.claimed == me);
                    break :released .idle;
                },
            };
        }
    };

    pub fn contendedForTesting(self: *const MailPumpOwner) bool {
        return self.waiting.load(.acquire) != 0;
    }

    pub fn claim(self: *MailPumpOwner, io: std.Io) void {
        const me = std.Thread.getCurrentId();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.state == .claimed) {
            std.debug.assert(self.state.claimed != me);
            if (@import("builtin").is_test) _ = self.waiting.fetchAdd(1, .release);
            self.released.waitUncancelable(io, &self.mutex);
            if (@import("builtin").is_test) _ = self.waiting.fetchSub(1, .release);
        }
        self.state.apply(.{ .claim = me });
    }

    pub fn release(self: *MailPumpOwner, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.state.apply(.{ .release = std.Thread.getCurrentId() });
        self.released.signal(io);
    }
};

pub const MailState = struct {
    owner: MailPumpOwner = .{},
    testing: if (@import("builtin").is_test) struct { park: bool = false, waits: usize = 0 } else void = if (@import("builtin").is_test) .{} else {},
    pairs: mail_ready.Ready,
    cursor: ?@import("domain/mail.zig").Cursor = null,
    held: ?@import("../bounded.zig").Bounded(change_ring.id_bytes) = null,
    generation: ?u64 = null,
    notice_pending: std.atomic.Value(bool) = .init(true),
    results_waiting: bool = false,
    left: @import("mail_left_out.zig") = .{},
    parked: ?*anyopaque = null,
};

pub const RecoveryGate = struct {
    launch: std.Io.Mutex = .init,
    ownership: std.atomic.Value(u32) = .init(0),

    const terminal = @as(u32, 1) << store_slice.max_count;
    pub const State = enum { ready, recovering, fenced };

    pub fn state(gate: *const RecoveryGate) State {
        return gate.stateFor(terminal - 1);
    }

    fn stateFor(gate: *const RecoveryGate, mask: u32) State {
        const bits = gate.ownership.load(.acquire);
        if (bits & terminal != 0) return .fenced;
        return if (bits & mask == 0) .ready else .recovering;
    }

    fn bit(index: u8) u32 {
        std.debug.assert(index < store_slice.max_count);
        return @as(u32, 1) << @intCast(index);
    }

    fn fail(gate: *RecoveryGate) void {
        gate.ownership.store(terminal, .release);
    }

    pub fn tryLock(gate: *RecoveryGate) bool {
        return gate.launch.tryLock();
    }

    pub fn lock(gate: *RecoveryGate, io: std.Io) void {
        gate.launch.lockUncancelable(io);
    }

    pub fn unlock(gate: *RecoveryGate, io: std.Io) void {
        gate.launch.unlock(io);
    }

    pub fn block(gate: *RecoveryGate, io: std.Io, index: u8) void {
        gate.lock(io);
        defer gate.unlock(io);
        _ = gate.ownership.fetchOr(bit(index), .release);
    }

    fn resolve(gate: *RecoveryGate, index: u8) bool {
        return gate.ownership.fetchAnd(~bit(index), .acq_rel) == bit(index);
    }
};

pub const catalog_key = "model-catalog";

pub const Store = struct {
    pub const MailBinding = union(enum) { workspace_only, stored: ContentReference };
    pub const Binder = *const fn (std.mem.Allocator, *Store, []const u8, MailBinding) anyerror!?skills_domain.MessageCapture;
    mail: struct {
        configure: *const fn (*Store, command_domain.Configure.Input, Faults, MessageDispatch) anyerror!void,
        submit_message: *const fn (*Store, MessageDispatch, command_domain.SubmitMessage.Input, Faults) anyerror!void,
        send: *const fn (*Lane, command_domain.SendAgentMessage.Input, Faults) anyerror!?command_domain.SendResult,
        start_agent: *const fn (*Store, command_domain.StartAgent.Input, Faults) anyerror!?AgentStart,
        poll: *const fn (*Store, ?Binder, ?*const skills_domain.MessageCapture, Faults) anyerror!bool,
        finish_parked: *const fn (*Store) anyerror!void,
    },

    io: std.Io,
    selector: Bounded(store_path.max_bytes),
    commit_generation: std.atomic.Value(u64) = .init(0),
    changes: *Guarded(change_ring.Ring),
    instance: [16]u8 = undefined,
    testing_content_work: if (@import("builtin").is_test) TestingContentWork else void = if (@import("builtin").is_test) .{} else {},
    testing_report_uses: if (@import("builtin").is_test) u8 else void = if (@import("builtin").is_test) 0 else {},
    testing_standing_checks: if (@import("builtin").is_test) u64 else void = if (@import("builtin").is_test) 0 else {},
    testing_oracles: if (@import("builtin").is_test) bool else void = if (@import("builtin").is_test) true else {},

    pub fn servedSet(self: *Store) *provider_route.Served {
        return &@as(*OutOfLine, @fieldParentPtr("ring", self.changes)).served;
    }

    pub fn connectionPauses(self: *Store) *const connection_pause.Pauses {
        return &@as(*OutOfLine, @fieldParentPtr("ring", self.changes)).pauses;
    }

    pub fn changePauses(self: *Store, change: union(enum) { pause: struct { name: []const u8, until_ms: i64 }, lift: []const u8, release: i64 }) void {
        const owned: *OutOfLine = @fieldParentPtr("ring", self.changes);
        var next = owned.pauses;
        switch (change) {
            .pause => |p| next.pause(p.name, p.until_ms),
            .lift => |name| next.lift(name),
            .release => |now| next.release(now),
        }
        if (next.pacing == owned.pauses.pacing) return;
        const serial = self.lanes().len == 1;
        if (serial) self.queue().hold();
        defer if (serial) self.queue().release();
        owned.pauses = next;
        if (serial) self.bind().survey.kept = .none;
    }

    pub fn modelTimingSource(self: *Store) *@import("../model_timing.zig").Source {
        return &@as(*OutOfLine, @fieldParentPtr("ring", self.changes)).model_timings;
    }

    pub fn lanes(self: *const Store) []Lane {
        const owned: *OutOfLine = @fieldParentPtr("ring", self.changes);
        return owned.lanes[0..owned.active];
    }

    pub fn bind(self: *const Store) *Lane {
        return &self.lanes()[0];
    }

    pub fn bindTo(self: *const Store, session: *const change_ring.Id) *Lane {
        const owned_lanes = self.lanes();
        return &owned_lanes[store_slice.home(session, @intCast(owned_lanes.len))];
    }

    pub fn homeOf(self: *const Store, session: *const change_ring.Id) u8 {
        return store_slice.home(session, @intCast(self.lanes().len));
    }

    pub fn bindToRef(self: *const Store, session: []const u8) *Lane {
        if (session.len != change_ring.id_bytes) return self.bind();
        return self.bindTo(session[0..change_ring.id_bytes]);
    }

    pub fn bindRoot(self: *const Store, key: []const u8) *Lane {
        const owned_lanes = self.lanes();
        return &owned_lanes[commandHome(key, "", @intCast(owned_lanes.len))];
    }

    pub fn testingLane(self: *Store) *Lane {
        comptime std.debug.assert(@import("builtin").is_test);
        return self.bind();
    }

    pub fn initKindForTesting(self: *Store, io: std.Io, tag: Kind) !void {
        comptime std.debug.assert(@import("builtin").is_test);
        self.* = .{ .mail = undefined, .io = io, .selector = .{}, .changes = try createRing(1) };
        const lane = self.testingLane();
        lane.* = .{ .host = self, .index = 0, .engine = switch (tag) {
            .mysql => .{ .mysql = undefined },
            .sqlite => .{ .sqlite = undefined },
        }, .syncer = laneSyncer(lane, io) };
    }

    pub fn deinitKindForTesting(self: *Store) void {
        comptime std.debug.assert(@import("builtin").is_test);
        destroyRing(self.changes);
        self.* = undefined;
    }

    pub fn pollCapturedForTesting(self: *Store, captured: ?*const skills_domain.MessageCapture, faults: Faults) !bool {
        return self.mail.poll(self, null, captured, faults);
    }

    pub fn mailState(self: *Store) *MailState {
        return &@as(*OutOfLine, @fieldParentPtr("ring", self.changes)).pump;
    }

    pub fn pollMail(self: *Store, binder: ?Binder, faults: Faults) !bool {
        return self.mail.poll(self, binder, null, faults);
    }

    pub fn finishParkedMail(self: *Store) !void {
        return self.mail.finish_parked(self);
    }

    pub fn testingAccessPasses(self: *const Store) *u64 {
        return &@as(*OutOfLine, @fieldParentPtr("ring", self.changes)).testing_access_passes;
    }

    pub inline fn identities(self: *const Store) *HostValues {
        return &@as(*OutOfLine, @fieldParentPtr("ring", self.changes)).ids;
    }

    pub fn notModified(self: *const Store, since: change_ring.Token) bool {
        return std.mem.eql(u8, &since.instance, &self.instance) and
            since.generation == self.settledGeneration() and
            since.generation == self.commitGeneration() and !self.isFenced();
    }

    pub fn inspectSessionForTesting(self: *Store, session_ref: []const u8) !SessionObservation {
        var observation: SessionObservation = undefined;
        try self.inspectSession(session_ref, &observation);
        return observation;
    }

    pub fn prefixSealForTesting(self: *Store, binding: AttemptBinding) !?PrefixSeal {
        return self.queue().run(prefixSealForTestingHeld, self.bindTo(&binding.session), .{binding});
    }

    fn prefixSealForTestingHeld(lane: *Lane, binding: AttemptBinding) !?PrefixSeal {
        if (!@import("builtin").is_test) @compileError("test-only Store fixture");
        const entry = try enterFixture(lane, .none);
        defer entry.release();
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finish(Ordinary.none, historical_domain.prefixSealOf(&access, binding));
    }

    pub fn setPrefixSealForTesting(self: *Store, binding: AttemptBinding, seal: *const PrefixSeal) !void {
        if (!@import("builtin").is_test) @compileError("test-only Store fixture");
        return self.recordPrefixSeal(binding, try self.attemptHeadForTesting(binding), seal);
    }

    pub fn attemptHeadForTesting(self: *Store, binding: AttemptBinding) !rsql.SessionHead {
        return self.queue().run(attemptHeadForTestingHeld, self.bindTo(&binding.session), .{binding});
    }

    fn attemptHeadForTestingHeld(lane: *Lane, binding: AttemptBinding) !rsql.SessionHead {
        if (!@import("builtin").is_test) @compileError("test-only Store fixture");
        const entry = try enterFixture(lane, .none);
        defer entry.release();
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finish(error{StaleAttemptBinding}, readAttemptHead(&access, binding));
    }

    fn readAttemptHead(access: *ReadAccess, binding: AttemptBinding) !rsql.SessionHead {
        var standing: model_settlement_domain.AttemptSession = .{};
        standing.queue(access, &binding);
        try access.run();
        return standing.session(binding);
    }

    pub fn setHistoricalModelForTesting(self: *Store, binding: AttemptBinding, model: []const u8) !void {
        if (!@import("builtin").is_test) @compileError("test-only Store fixture");
        var bounded: Bounded(model_capability.max_model_bytes) = .{};
        try bounded.set(model);
        if (bounded.len == 0) return error.InvalidModel;
        try self.testingLane().engineOf().sqlite.setHistoricalModelForTesting(binding.operation_id, model);
    }

    pub fn damageOutputBagForTesting(self: *Store, binding: AttemptBinding) !void {
        if (!@import("builtin").is_test) @compileError("test-only Store fixture");
        try self.testingLane().engineOf().sqlite.damageOutputBagForTesting(binding.operation_id);
    }

    pub noinline fn openEngine(
        self: *Store,
        io: std.Io,
        target: Target,
        selector: []const u8,
        options: OpenOptions,
        mail: @FieldType(Store, "mail"),
    ) !void {
        errdefer self.* = undefined;
        const count = options.lanes;
        defer if (count > 1) switch (target) {
            .sqlite => {},
            .mysql => |connection| if (connection.password_to_wipe) |bytes| std.crypto.secureZero(u8, bytes),
        };
        if (count == 0 or count > K) return error.UnsupportedStoreLanes;
        if (count > 1 and std.meta.activeTag(target) == .sqlite) return error.UnsupportedStoreLanes;
        const opened_engine = transfer: {
            var opened: Engine = switch (target) {
                .sqlite => |path| .{ .sqlite = try Sqlite.open(io, path, selector, options) },
                .mysql => |connection| .{ .mysql = try Mysql.openLane(io, if (count > 1) initialLogin(connection) else connection, selector, options, .{ .index = 0, .count = count }) },
            };
            errdefer opened.close() catch {};
            try options.acquired(.engine);
            var stored_selector: Bounded(store_path.max_bytes) = .{};
            try stored_selector.set(opened.publicSelector(selector));
            self.* = .{ .mail = mail, .io = io, .selector = stored_selector, .changes = try createRing(count) };
            break :transfer opened;
        };
        errdefer destroyRing(self.changes);
        const owned: *OutOfLine = @fieldParentPtr("ring", self.changes);
        owned.ids = .{ .next = .initFill(0) };
        owned.served = options.served;
        if (@import("builtin").is_test) self.testing_oracles = options.testing_oracles;
        self.queue().* = .init(io, Lane.batch);
        owned.pauses = .{};
        owned.gate = .of(&owned.served, &owned.pauses);
        if (options.instance) |instance| self.instance = instance else io.random(&self.instance);
        var completed: u8 = 0;
        errdefer stopAndClose(owned.lanes[0..completed]) catch {};
        try self.initLane(0, count, opened_engine, options);
        completed = 1;
        while (completed < count) : (completed += 1) {
            const primary = owned.lanes[0].engine.mysql.state;
            try self.initLane(completed, count, .{ .mysql = try Mysql.openLane(io, initialLogin(target.mysql), selector, options, .{ .index = completed, .count = count, .primary = primary }) }, options);
        }
    }

    fn initialLogin(options: mysql_connection.Options) mysql_connection.Options {
        var copy = options;
        copy.password_to_wipe = null;
        return copy;
    }

    fn initLane(self: *Store, index: u8, count: u8, engine: Engine, options: OpenOptions) !void {
        const lane = &self.lanes()[index];
        lane.* = .{ .host = self, .index = index, .count = count, .engine = engine, .syncer = laneSyncer(lane, self.io) };
        errdefer lane.close() catch {};
        try options.acquired(.lane);
        lane.resetDeclarations();
        const owned: *OutOfLine = @fieldParentPtr("ring", self.changes);
        errdefer lane.syncer.stop();
        try options.acquired(.syncer);
        try lane.engine.serve(self.servedSet(), &owned.gate);
        try options.acquired(.served);
        try lane.engine.prepareRollback();
        try options.acquired(.rollback);
        if (index == 0) try BatchExecutor.loadIdentities(lane) else lane.engine.trackIssued(&self.identities().next.values);
        try options.acquired(.identities);
    }

    pub fn adoptHostTools(self: *Store, tools: HostTools) void {
        const owned: *OutOfLine = @fieldParentPtr("ring", self.changes);
        owned.tools = tools;
    }

    fn catalogHome(self: *Store) *Lane {
        return self.bindRoot(catalog_key);
    }

    pub fn saveModelFacts(self: *Store, entries: []const model_catalog.Entry, etag: ?[]const u8, origin: ?[]const u8) !void {
        if (etag) |value| if (value.len > 512) return error.InvalidCatalogEtag;
        if (origin) |value| if (value.len != 64) return error.InvalidCatalogOrigin;
        {
            var job: Mutation(model_facts_domain.Save) = .{ .input = .{ .entries = entries, .etag = etag, .origin = origin }, .faults = .{} };
            if (try self.catalogHome().post(&job.loan, "", .direct)) return;
        }
        return self.queue().write(saveModelFactsHeld, self.bind(), .{ entries, etag, origin });
    }

    fn saveModelFactsHeld(lane: *Lane, entries: []const model_catalog.Entry, etag: ?[]const u8, origin: ?[]const u8) !void {
        defer lane.releaseBulkMemory(.saved);
        return transition.apply(lane, .saveModelFacts, model_facts_domain.Save, .{ .entries = entries, .etag = etag, .origin = origin }, .{});
    }

    pub fn readModelCatalog(self: *Store, arena: std.mem.Allocator, need: model_catalog.Selection) ![]const model_catalog.Entry {
        if (need.providers.len == 0 and need.keys.len == 0) return &.{};
        {
            var read = model_facts_domain.Reading.init(arena, need);
            var job: LaneRead = .{ .query = .{ .catalog = &read } };
            defer job.deinit();
            if (try self.catalogHome().post(&job.loan, "", .direct)) return read.result();
        }
        return self.queue().run(readModelCatalogHeld, self.bind(), .{ arena, need });
    }

    fn readModelCatalogHeld(lane: *Lane, arena: std.mem.Allocator, need: model_catalog.Selection) ![]const model_catalog.Entry {
        const entry = try enter(lane, .readModelCatalog, .none);
        defer entry.release();
        var access: EdgeAccess(.read, error{OutOfMemory}) = .open(&entry);
        defer access.deinit();
        const facts = model_facts_domain.readSelected(&access, arena, need);
        return entry.finish(error{OutOfMemory}, facts);
    }

    pub fn readModelCatalogSource(self: *Store) !?model_facts_domain.Source {
        {
            var job: LaneRead = .{ .query = .{ .catalog_source = null } };
            if (try self.catalogHome().post(&job.loan, "", .direct)) return job.query.catalog_source;
        }
        return self.queue().run(readModelCatalogSourceHeld, self.bind(), .{});
    }

    fn readModelCatalogSourceHeld(lane: *Lane) !?model_facts_domain.Source {
        const entry = try enter(lane, .readModelCatalogSource, .none);
        defer entry.release();
        var access: Access(.read, error{}) = .open(&entry);
        defer access.deinit();
        var result: ?model_facts_domain.Source = null;
        access.read(model_facts_domain.source, .{}, &result);
        try entry.finish(Ordinary.none, access.run());
        return result;
    }

    pub fn modelFact(self: *Store, key: model_catalog.Key) !?model_facts_domain.Fact {
        {
            var job: LaneRead = .{ .query = .{ .fact = .{ .key = key } } };
            if (try self.catalogHome().post(&job.loan, "", .direct)) return job.query.fact.result;
        }
        return self.queue().run(modelFactHeld, self.bind(), .{key});
    }

    fn modelFactHeld(lane: *Lane, key: model_catalog.Key) !?model_facts_domain.Fact {
        const entry = try enter(lane, .modelFact, .none);
        defer entry.release();
        var access: EdgeAccess(.read, error{}) = .open(&entry);
        defer access.deinit();
        var result: ?model_facts_domain.Fact = null;
        access.read(model_facts_domain.fact, key, &result);
        try entry.finish(Ordinary.none, access.run());
        return result;
    }

    pub fn kind(self: *const Store) Kind {
        return std.meta.activeTag(self.bind().engine);
    }

    pub fn storedSelector(self: *const Store) *const Bounded(store_path.max_bytes) {
        return &self.selector;
    }

    pub fn storeId(self: *const Store) []const u8 {
        return self.selector.slice();
    }

    pub fn admissionDiagnostic(self: *const Store) AdmissionDiagnostic {
        return .{ .doublewrite = self.bind().engine.admissionDoublewrite() };
    }

    pub fn hostTools(self: *Store) *const HostTools {
        const owned: *OutOfLine = @fieldParentPtr("ring", self.changes);
        return &owned.tools;
    }

    pub const SavedToolHeader = struct {
        name: []const u8,
        remote_name: []const u8,
        server: []const u8,
        owner: tool_record.Owner,
        app: tool_record.AppPolicy,
        description_len: u64,
        input_schema_len: u64,
        description_unavailable: bool,
        input_schema_unavailable: bool,
    };

    pub const SavedToolEvent = union(enum) {
        header: SavedToolHeader,
        text: struct { field: tool_record.Text, bytes: []const u8 },
        digest: [32]u8,
    };

    const SavedToolPage = struct {
        rows: [tool_set_domain.host_tool_record_batch]tool_set_domain.host_tool_records.Row,
        prefixes: tool_set_domain.ToolPrefixes,
        window: []u8,
    };

    pub fn visitSavedHostTools(self: *Store, allocator: std.mem.Allocator, sink: anytype, comptime emit: fn (@TypeOf(sink), SavedToolEvent) anyerror!void) !void {
        const head = (try self.readHostToolSetSet()) orelse return;
        try self.visitToolSet(allocator, head, sink, emit);
    }

    const SavedSetHead = @typeInfo(tool_set_domain.SavedHostToolSet).optional.child;

    fn savedToolCount(self: *Store, head: SavedSetHead) !usize {
        return std.math.cast(usize, head.member_count) orelse fence(self, error.CorruptStore);
    }

    fn visitToolSet(self: *Store, allocator: std.mem.Allocator, head: SavedSetHead, sink: anytype, comptime emit: fn (@TypeOf(sink), SavedToolEvent) anyerror!void) !void {
        const count = try self.savedToolCount(head);
        if (count == 0) return;
        const page = try allocator.create(SavedToolPage);
        defer allocator.destroy(page);
        page.window = &.{};
        defer allocator.free(page.window);
        var previous: Bounded(tool_record.max_name_bytes) = .{};
        var ordinal: usize = 0;
        while (ordinal < count) {
            const n = try self.readHostToolSetRecords(head.tool_set_id.get(), ordinal, &page.rows);
            if (n != @min(count - ordinal, page.rows.len)) return fence(self, error.CorruptStore);
            const rows = page.rows[0..n];
            try self.readToolPrefixes(&page.prefixes, rows);
            for (rows) |*row| {
                if (row.ordinal != ordinal or std.mem.order(u8, previous.slice(), row.name.slice()) != .lt) return fence(self, error.CorruptStore);
                const description = StoredToolText.of(row, .description) catch return fence(self, error.CorruptStore);
                const schema = StoredToolText.of(row, .input_schema) catch return fence(self, error.CorruptStore);
                const app = tool_set_domain.storedAppPolicy(row.owner, row.replay.slice(), row.restart_limit, row.wait_ms) catch return fence(self, error.CorruptStore);
                const record: tool_record.Record = .{ .name = row.name.slice(), .remote_name = row.remote_name.slice(), .server = row.server.slice(), .owner = row.owner, .app = app orelse .{} };
                if (!record.validMetadata()) return fence(self, error.CorruptStore);
                try emit(sink, .{ .header = .{
                    .name = record.name,
                    .remote_name = record.remote_name,
                    .server = record.server,
                    .owner = record.owner,
                    .app = record.app,
                    .description_len = description.length() catch return fence(self, error.CorruptStore),
                    .input_schema_len = schema.length() catch return fence(self, error.CorruptStore),
                    .description_unavailable = description == .unavailable,
                    .input_schema_unavailable = schema == .unavailable,
                } });
                const identity: tool_record.RecordIdentity = .{
                    .name = record.name,
                    .remote_name = record.remote_name,
                    .server = record.server,
                    .owner = record.owner,
                    .app = app,
                    .description = try self.visitToolText(allocator, page, sink, emit, .description, description),
                    .input_schema = try self.visitToolText(allocator, page, sink, emit, .input_schema, schema),
                };
                try emit(sink, .{ .digest = identity.digest() });
                previous = row.name;
                ordinal += 1;
            }
        }
    }

    pub fn readToolPrefixes(self: *Store, prefixes: *tool_set_domain.ToolPrefixes, rows: []const tool_set_domain.host_tool_records.Row) !void {
        var job: LaneRead = .{ .query = .{ .prefixes = .{ .prefixes = prefixes, .rows = rows } } };
        if (try self.bind().post(&job.loan, "", .direct)) return;
        return self.queue().run(readToolPrefixesHeld, self.bind(), .{ prefixes, rows });
    }

    fn readToolPrefixesHeld(lane: *Lane, prefixes: *tool_set_domain.ToolPrefixes, rows: []const tool_set_domain.host_tool_records.Row) !void {
        const entry = try enter(lane, .readToolPrefixes, .none);
        defer entry.release();
        var access: EdgeAccess(.read, error{}) = .open(&entry);
        defer access.deinit();
        return entry.finish(Ordinary.none, prefixes.read(&access, rows));
    }

    fn visitToolText(self: *Store, allocator: std.mem.Allocator, page: *SavedToolPage, sink: anytype, comptime emit: fn (@TypeOf(sink), SavedToolEvent) anyerror!void, field: tool_record.Text, text: StoredToolText) ![32]u8 {
        const found = switch (text) {
            .unavailable => |bytes| {
                if (bytes.len != 0) try emit(sink, .{ .text = .{ .field = field, .bytes = bytes } });
                return content_string.digest(bytes);
            },
            .stored => |value| value,
        };
        const length = text.length() catch return fence(self, error.CorruptStore);
        const prefix = page.prefixes.get(found.content_id, length) catch return fence(self, error.CorruptStore);
        const reference: content_domain.ContentReference = .{ .length = length, .digest = found.metadata.digest };
        var check: content_domain.DigestCheck = .{};
        if (!check.absorb(reference, 0, prefix)) return fence(self, error.CorruptStore);
        if (prefix.len != 0) try emit(sink, .{ .text = .{ .field = field, .bytes = prefix } });
        var offset = prefix.len;
        if (offset < length and page.window.len == 0) page.window = try allocator.alloc(u8, content_domain.ContentReader.content_window_bytes);
        while (offset < length) {
            const chunk = page.window[0..@min(length - offset, page.window.len)];
            try self.readToolWindow(found.content_id, offset, chunk);
            if (!check.absorb(reference, offset, chunk)) return fence(self, error.CorruptStore);
            try emit(sink, .{ .text = .{ .field = field, .bytes = chunk } });
            offset += chunk.len;
        }
        return reference.digest;
    }

    pub fn readHostToolSet(self: *Store, allocator: std.mem.Allocator) !?SavedHostToolSet {
        const head = (try self.readHostToolSetSet()) orelse return null;
        return try self.materializeToolSet(allocator, head);
    }

    pub fn readToolSet(self: *Store, allocator: std.mem.Allocator, digest: [32]u8) !SavedHostToolSet {
        const head = (try self.readToolSetHead(digest)) orelse return error.ContentNotFound;
        return self.materializeToolSet(allocator, head);
    }

    pub fn readToolSetHead(self: *Store, digest: [32]u8) !tool_set_domain.SavedHostToolSet {
        var job: LaneRead = .{ .query = .{ .tool_head = .{ .digest = digest } } };
        if (try self.bind().post(&job.loan, "", .direct)) return job.query.tool_head.head;
        return self.queue().run(readToolSetHeadHeld, self.bind(), .{digest});
    }

    fn readToolSetHeadHeld(lane: *Lane, digest: [32]u8) !tool_set_domain.SavedHostToolSet {
        const entry = try enter(lane, .readToolSetHead, .none);
        defer entry.release();
        var access: EdgeAccess(.read, error{}) = .open(&entry);
        defer access.deinit();
        return entry.finish(Ordinary.none, tool_set_domain.savedToolSetOf(&access, .{ .digest = digest }));
    }

    fn materializeToolSet(self: *Store, allocator: std.mem.Allocator, head: SavedSetHead) !SavedHostToolSet {
        const count = try self.savedToolCount(head);
        var saved: SavedHostToolSet = .{
            .records = try allocator.alloc(tool_record.Record, count),
            .digests = &.{},
            .unavailable = &.{},
            .texts = &.{},
        };
        errdefer saved.deinit(allocator);
        saved.digests = try allocator.alloc([32]u8, count);
        saved.unavailable = try allocator.alloc(SavedHostToolSet.Unavailable, count);
        var sink: Materializer = .{ .allocator = allocator, .saved = &saved, .lengths = try allocator.alloc(Materializer.Lengths, count) };
        defer allocator.free(sink.lengths);
        defer sink.texts.deinit(allocator);
        try self.visitToolSet(allocator, head, &sink, Materializer.emit);
        try sink.finish();
        return saved;
    }

    const Materializer = struct {
        const Lengths = struct { name: usize, remote: usize, server: usize, description: usize, schema: usize };

        allocator: std.mem.Allocator,
        saved: *SavedHostToolSet,
        lengths: []Lengths,
        texts: std.ArrayList(u8) = .empty,
        index: usize = 0,

        fn emit(self: *Materializer, event: SavedToolEvent) !void {
            switch (event) {
                .header => |header| {
                    self.saved.records[self.index] = .{ .name = "", .owner = header.owner, .app = header.app };
                    self.saved.unavailable[self.index] = .{ .description = header.description_unavailable, .input_schema = header.input_schema_unavailable };
                    self.lengths[self.index] = .{ .name = header.name.len, .remote = header.remote_name.len, .server = header.server.len, .description = @intCast(header.description_len), .schema = @intCast(header.input_schema_len) };
                    try self.texts.appendSlice(self.allocator, header.name);
                    try self.texts.appendSlice(self.allocator, header.remote_name);
                    try self.texts.appendSlice(self.allocator, header.server);
                },
                .text => |part| try self.texts.appendSlice(self.allocator, part.bytes),
                .digest => |digest| {
                    self.saved.digests[self.index] = digest;
                    self.index += 1;
                },
            }
        }

        fn take(texts: []u8, used: *usize, length: usize) []u8 {
            defer used.* += length;
            return texts[used.*..][0..length];
        }

        fn finish(self: *Materializer) !void {
            self.saved.texts = try self.texts.toOwnedSlice(self.allocator);
            var used: usize = 0;
            for (self.saved.records, self.lengths) |*record, lengths| {
                record.name = take(self.saved.texts, &used, lengths.name);
                record.remote_name = take(self.saved.texts, &used, lengths.remote);
                record.server = take(self.saved.texts, &used, lengths.server);
                record.description = take(self.saved.texts, &used, lengths.description);
                record.input_schema = take(self.saved.texts, &used, lengths.schema);
            }
        }
    };

    const StoredToolText = union(enum) {
        stored: content_domain.Field.Present,
        unavailable: []const u8,

        fn of(row: *const tool_set_domain.host_tool_records.Row, comptime text: tool_record.Text) error{CorruptStore}!StoredToolText {
            return switch (try content_domain.Field.of(row, @tagName(text))) {
                .present => |found| if (found.metadata.private) error.CorruptStore else .{ .stored = found },
                .unavailable => .{ .unavailable = tool_record.unavailable(row.owner, text) },
            };
        }

        fn length(self: StoredToolText) error{CorruptStore}!usize {
            return switch (self) {
                .stored => |found| std.math.cast(usize, found.metadata.byte_length) orelse error.CorruptStore,
                .unavailable => |stand_in| stand_in.len,
            };
        }
    };

    pub fn readHostToolSetSet(self: *Store) !tool_set_domain.SavedHostToolSet {
        return self.queue().run(readHostToolSetSetHeld, self.bind(), .{});
    }

    pub fn readHostToolSetRecords(self: *Store, set: u64, ordinal: usize, rows: []tool_set_domain.host_tool_records.Row) !usize {
        var job: LaneRead = .{ .query = .{ .records = .{ .set = set, .ordinal = ordinal, .batch = .{ .rows = rows } } } };
        if (try self.bind().post(&job.loan, "", .direct)) return job.query.records.batch.count;
        return self.queue().run(readHostToolSetRecordsHeld, self.bind(), .{ set, ordinal, rows });
    }

    fn readHostToolSetSetHeld(lane: *Lane) !tool_set_domain.SavedHostToolSet {
        const entry = try enter(lane, .readHostToolSetSet, .none);
        defer entry.release();
        var access: EdgeAccess(.read, error{}) = .open(&entry);
        defer access.deinit();
        return entry.finish(Ordinary.none, tool_set_domain.savedToolSetOf(&access, .host));
    }

    fn readHostToolSetRecordsHeld(lane: *Lane, set: u64, ordinal: usize, rows: []tool_set_domain.host_tool_records.Row) !usize {
        const entry = try enter(lane, .readHostToolSetRecords, .none);
        defer entry.release();
        var access: EdgeAccess(.read, error{}) = .open(&entry);
        defer access.deinit();
        return entry.finish(Ordinary.none, tool_set_domain.hostToolRecordsOf(&access, set, ordinal, rows));
    }

    pub fn readToolDigestsForTesting(self: *Store, set: u64, offer: *tool_offer_domain.Freeze, selection: *tool_set_domain.SavedSelection) !void {
        return self.queue().run(readToolDigestsForTestingHeld, self.bind(), .{ set, offer, selection });
    }

    fn readToolDigestsForTestingHeld(lane: *Lane, set: u64, offer: *tool_offer_domain.Freeze, selection: *tool_set_domain.SavedSelection) !void {
        const entry = try enterFixture(lane, .none);
        defer entry.release();
        var access: Access(.read, error{}) = .open(&entry);
        defer access.deinit();
        return entry.finish(Ordinary.none, tool_offer_domain.roundTripDigestsOf(&access, set, offer, selection));
    }

    pub fn readHostToolSetText(self: *Store, content_id: u64, destination: []u8) !void {
        var start: usize = 0;
        while (start < destination.len) {
            const window = destination[start..][0..@min(destination.len - start, content_domain.ContentReader.content_window_bytes)];
            try self.readToolWindow(content_id, start, window);
            start += window.len;
        }
    }

    fn readToolWindow(self: *Store, id: u64, start: usize, into: []u8) !void {
        var job: LaneRead = .{ .query = .{ .raw = .{ .id = id, .start = start, .into = into, .point = .readHostToolSetText } } };
        const posted = self.bind().post(&job.loan, "", .direct) catch |err|
            return if (err == error.SessionDamaged) fence(self, error.CorruptStore) else err;
        if (posted) return;
        try self.queue().run(readHostToolSetTextHeld, self.bind(), .{ id, start, into });
    }

    fn readHostToolSetTextHeld(lane: *Lane, content_id: u64, start: usize, window: []u8) !void {
        const entry = try enter(lane, .readHostToolSetText, .none);
        defer entry.release();
        var access: EdgeAccess(.read, error{}) = .open(&entry);
        defer access.deinit();
        return entry.finish(Ordinary.none, access.readRaw(content_id, start, window));
    }

    pub fn diagnostic(self: *Store) error{StoreFenced}!Diagnostic {
        return self.queue().run(diagnosticHeld, self.bind(), .{});
    }

    fn diagnosticHeld(lane: *Lane) error{StoreFenced}!Diagnostic {
        const self = lane.host;
        if (self.isFenced()) return error.StoreFenced;
        return lane.engine.diagnostic();
    }

    pub fn sqliteDatabase(self: *const Store) Sqlite.Database {
        return self.bind().engine.sqlite.database;
    }

    pub fn close(self: *Store) !void {
        var failure: ?error{ StoreFenced, StoreCloseFailed } = null;
        const group = if (self.isFenced()) {} else self.closeGroup();
        self.queue().hold();
        var lost_group = false;
        for (self.lanes()) |*lane| lost_group = lost_group or lane.loss.lost_group;
        stopAndClose(self.lanes()) catch |err| {
            if (failure == null) failure = err;
        };
        destroyRing(self.changes);
        self.* = undefined;
        if (failure) |err| return err;
        group catch return error.StoreCloseFailed;
        if (lost_group) return error.StoreCloseFailed;
    }

    pub fn peerCommitted(self: *Store) void {
        self.mailState().notice_pending.store(true, .release);
        for (self.lanes()) |*lane| lane.noticeMail();
        self.notifyDispatch(null);
    }

    pub const WaitingLane = Lane;

    pub fn awaitDispatch(waiting: []const *WaitingLane, wait: DispatchWake.Wait) void {
        var pending: [K]*Mysql = undefined;
        var count: usize = 0;
        for (waiting) |lane| if (lane.engine == .mysql) {
            pending[count] = &lane.engine.mysql;
            count += 1;
        };
        Mysql.awaitDispatch(pending[0..count], wait);
    }

    pub const DispatchRegistration = struct {
        owned: [K]bool = @splat(false),
        sender: DispatchWake.Sender,
        next: ?*DispatchRegistration,
    };

    pub fn attachDispatch(self: *Store, entry: *DispatchRegistration, owned: []const Lane, sender: DispatchWake.Sender) void {
        const list = self.commitWakes();
        const head = list.lock(self.io);
        defer list.unlock(self.io);
        entry.* = .{ .sender = sender, .next = head.* };
        for (owned) |*lane| {
            std.debug.assert(lane.host == self);
            entry.owned[lane.index] = true;
        }
        head.* = entry;
    }

    pub fn detachDispatch(self: *Store, entry: *DispatchRegistration) void {
        const list = self.commitWakes();
        var link = list.lock(self.io);
        defer list.unlock(self.io);
        while (link.*) |current| : (link = &current.next) {
            if (entry == current) {
                link.* = current.next;
                return;
            }
        }
        unreachable;
    }

    fn notifyDispatch(self: *Store, lane: ?*const Lane) void {
        const list = self.commitWakes();
        var cursor = list.lock(self.io).*;
        defer list.unlock(self.io);
        while (cursor) |entry| : (cursor = entry.next) {
            if (lane == null or entry.owned[lane.?.index]) entry.sender.signal();
        }
    }

    fn commandKeys(self: *Store) *Guarded([K]?CommandClaim) {
        const owned: *OutOfLine = @fieldParentPtr("ring", self.changes);
        return &owned.command_keys;
    }

    fn commitWakes(self: *Store) *Guarded(?*DispatchRegistration) {
        const owned: *OutOfLine = @fieldParentPtr("ring", self.changes);
        return &owned.commit_wakes;
    }

    pub fn commitSubscriber(self: *Store) *std.atomic.Value(?*const CommitSubscriber) {
        const owned: *OutOfLine = @fieldParentPtr("ring", self.changes);
        return &owned.commit_subscriber;
    }

    pub fn lockChanges(self: *const Store) *change_ring.Ring {
        return self.changes.lock(self.io);
    }

    pub fn unlockChanges(self: *const Store) void {
        self.changes.unlock(self.io);
    }

    fn recordCommit(lane: *Lane, touched: anytype, marked_at: ?[]const u64) Recorded {
        const self = lane.host;
        const active = self.lanes();
        const changes = self.lockChanges();
        const generation = self.commit_generation.fetchAdd(1, .release) + 1;
        changes.record(generation, touched, marked_at);
        lane.proof.written = @max(lane.proof.written, generation);
        const previous = lane.recorded;
        var stamps: [K]u64 = undefined;
        for (active, stamps[0..active.len]) |*candidate, *stamp| stamp.* = candidate.recorded;
        advanceRecorded(stamps[0..active.len], lane.index, touched, generation);
        for (active, stamps[0..active.len]) |*candidate, stamp| candidate.recorded = stamp;
        self.unlockChanges();
        self.notifyDispatch(null);
        return .{ .generation = generation, .previous = previous };
    }

    pub fn settledGeneration(self: *const Store) u64 {
        const owned: *const OutOfLine = @fieldParentPtr("ring", self.changes);
        return owned.settled_generation.load(.acquire);
    }

    pub fn requestSyncForLines(self: *Store) error{StoreFenced}!void {
        if (self.redoPending()) return;
        const subscriber = self.commitSubscriber().load(.acquire) orelse return;
        const has_lines = subscriber.has_lines orelse return;
        if (!has_lines(subscriber.context) or self.settledGeneration() == self.commitGeneration()) return;
        _ = try self.durableTicket();
    }

    const SettleAsk = struct {
        proofs: [compiled_lanes]Queue.Proof = undefined,
        count: usize = 0,
    };

    pub fn settle(self: *Store) error{StoreFenced}!void {
        self.queue().hold();
        const asked = requestAllHeld(self.bind(), .settle);
        self.queue().release();
        return waitAsked(self, &asked);
    }

    fn requestAllHeld(first: *Lane, cause: CommitCause) SettleAsk {
        const self = first.host;
        for (self.lanes()) |*lane| if (lane.unit != null) {
            var refused: SettleAsk = .{ .count = 1 };
            refused.proofs[0] = .{ .settled = .failed };
            return refused;
        };
        var asked: SettleAsk = .{};
        for (self.lanes()) |*lane| {
            const proof = requestObservation(lane, cause, null);
            asked.proofs[asked.count] = proof;
            asked.count += 1;
            const fenced = switch (proof) {
                .settled => |settlement| settlement != .durable,
                .pending => false,
            };
            if (fenced and self.isFenced()) break;
        }
        return asked;
    }

    fn waitAsked(self: *Store, asked: *const SettleAsk) error{StoreFenced}!void {
        var failure = false;
        for (asked.proofs[0..asked.count], self.lanes()[0..asked.count]) |proof, *lane| {
            const settlement = switch (proof) {
                .settled => |settled| settled,
                .pending => |serial| waitObservation(lane, serial),
            };
            if (settlement != .durable) failure = true;
        }
        if (failure) return error.StoreFenced;
    }

    fn settleDeferred(lane: *Lane) error{StoreFenced}!void {
        if (lane.host.queue().groupedForTesting()) try settleHeld(lane, .settle);
    }

    fn settleHeld(lane: *Lane, cause: CommitCause) error{StoreFenced}!void {
        if (lane.host.queue().resolveHeld(lane, requestObservation(lane, cause, null)) != .durable) return error.StoreFenced;
    }

    fn handoffDurable(lane: *Lane, ticket: ?Ticket, cause: CommitCause) error{StoreFenced}!void {
        const known = ticket orelse return settleHeld(lane, cause);
        if (known.lane != lane.index) return error.StoreFenced;
        const self = lane.host;
        if (self.ticketState(known) == .pending) try settleHeld(lane, cause);
        if (self.ticketState(known) != .durable) return error.StoreFenced;
    }

    fn requestObservation(lane: *Lane, cause: CommitCause, follow: ?*PreflightRead) Queue.Proof {
        if (blockedProof(lane)) |blocked| return blocked;
        return proofOf(lane, requestDurable(lane, cause, follow));
    }

    fn blockedProof(lane: *Lane) ?Queue.Proof {
        const self = lane.host;
        rewindLost(lane);
        if (lane.redoPending() and self.queue().groupedForTesting()) return .{ .settled = .failed };
        if (self.isFenced()) return .{ .settled = if (lane.engine == .mysql) .committed_but_fenced else .failed };
        return null;
    }

    fn proofOf(lane: *Lane, ticket: ?Ticket) Queue.Proof {
        const known = ticket orelse return .{ .settled = .failed };
        if (lane.syncer.durable(known.serial)) return .{ .settled = .durable };
        return .{ .pending = known.serial };
    }

    fn waitObservation(lane: *Lane, serial: Serial) Queue.Settlement {
        return switch (lane.syncer.waitState(serial)) {
            .durable => .durable,
            .given_up, .pending => .failed,
        };
    }

    pub fn redoPending(self: *const Store) bool {
        return self.lossOf().redo.state() == .recovering;
    }

    pub const LaunchGate = RecoveryGate;

    pub fn launchGate(self: *Store) *RecoveryGate {
        return &self.loss().redo;
    }

    pub fn finishRedo(self: *Store) error{StoreFenced}!void {
        _ = try self.redoLost();
    }

    pub fn redoLost(self: *Store) error{StoreFenced}!LostLanes {
        return self.queue().runSettled(finishRedoHeld, self.bind(), .{});
    }

    fn finishRedoHeld(lane: *Lane) error{StoreFenced}!LostLanes {
        const self = lane.host;
        if (self.isFenced()) return error.StoreFenced;
        var lost: LostLanes = .empty;
        for (self.lanes()) |*each| {
            if (each.unit != null or !each.redoPending()) continue;
            rewindLost(each);
            if (self.isFenced()) return error.StoreFenced;
            lost.set(each.index);
            each.resolveLoss();
            each.loss.lost_group = false;
        }
        return lost;
    }

    pub fn closeGroup(self: *Store) error{StoreFenced}!void {
        return self.queue().runSettled(closeAllHeld, self.bind(), .{CommitCause.explicit_close});
    }

    fn closeAllHeld(first: *Lane, cause: CommitCause) error{StoreFenced}!void {
        var failed = false;
        for (first.host.lanes()) |*lane| {
            if (lane.unit != null) return error.StoreFenced;
            if (!closeHeld(lane, cause, null)) failed = true;
            if (!lane.redoPending()) lane.loss.redo_alone = false;
        }
        if (failed) return error.StoreFenced;
    }

    fn closeHeld(lane: *Lane, cause: CommitCause, follow: ?*PreflightRead) bool {
        rewindLost(lane);
        if (!write_batch.outlived(lane.shard.batch)) return true;
        var executor: BatchExecutor = .{ .lane = lane, .follow = follow };
        if (executor.finishGroup(null, cause)) return true;
        rewindLost(lane);
        return false;
    }

    fn requestDurable(lane: *Lane, cause: CommitCause, follow: ?*PreflightRead) ?Ticket {
        return requestTicket(lane, closeHeld(lane, cause, follow));
    }

    fn requestTicket(lane: *Lane, closed: bool) ?Ticket {
        const self = lane.host;
        if (!closed and (self.isFenced() or lane.engine.batches())) return null;
        const serial = lane.syncer.request(&lane.engine, self.commitGeneration()) orelse return null;
        return ticketOf(lane, serial);
    }

    pub fn syncerForTesting(self: *Store) *Syncer {
        if (!@import("builtin").is_test) @compileError("test-only Store fixture");
        return &self.bind().syncer;
    }

    pub fn holdSyncForTesting(self: *Store, stall: *Syncer.Stall) void {
        if (!@import("builtin").is_test) @compileError("test-only Store fixture");
        for (self.lanes()) |*lane| lane.syncer.holdForTesting(stall);
    }

    fn ticketLane(self: *Store, ticket: Ticket) *Lane {
        const owned: *OutOfLine = @fieldParentPtr("ring", self.changes);
        return &owned.lanes[ticket.lane];
    }

    fn syncerOf(self: *Store, ticket: Ticket) *Syncer {
        return &self.ticketLane(ticket).syncer;
    }

    fn laneSyncer(lane: *Lane, io: std.Io) Syncer {
        return .init(io, .{ .context = lane, .durable = landedDurable, .failed = landedFailed, .woken = landedWoken });
    }

    fn stopAndClose(slots: []Lane) !void {
        for (slots) |*lane| lane.syncer.stop();
        var failure: ?error{StoreCloseFailed} = null;
        var at = slots.len;
        while (at > 0) {
            at -= 1;
            slots[at].close() catch |err| {
                if (failure == null) failure = err;
            };
        }
        if (failure) |err| return err;
    }

    fn ticketOf(lane: *Lane, serial: Serial) Ticket {
        return .{ .lane = lane.index, .serial = serial };
    }

    fn landedDurable(context: *anyopaque, generation: u64) void {
        const lane = Lane.fromContext(context);
        const self = lane.host;
        const owned: *OutOfLine = @fieldParentPtr("ring", self.changes);
        const changes = self.lockChanges();
        lane.proof.covered = @max(lane.proof.covered, generation);
        const active = self.lanes();
        var proofs: [K]Proof = undefined;
        for (active, proofs[0..active.len]) |*candidate, *proof| proof.* = candidate.proof;
        const prefix = provenPrefix(changes.newest, proofs[0..active.len]);
        const moved = prefix > owned.settled_generation.raw;
        if (moved) owned.settled_generation.store(prefix, .release);
        self.unlockChanges();
        if (!moved) return;
        if (self.commitSubscriber().load(.acquire)) |subscriber| subscriber.notify(subscriber.context);
    }

    fn landedWoken(context: *anyopaque) void {
        const lane = Lane.fromContext(context);
        lane.answerProven();
        lane.host.notifyDispatch(if (lane.host.isFenced()) null else lane);
    }

    fn landedFailed(context: *anyopaque, err: anyerror) void {
        syncFailed(Lane.fromContext(context).host, err);
    }

    fn syncFailed(self: *Store, err: anyerror) void {
        stderr.print("rui: Store sync failed: {s}\n", .{@errorName(err)});
        _ = @errorName(fence(self, err));
    }

    fn rewindLost(lane: *Lane) void {
        const self = lane.host;
        if (!lane.loss.rewind_pending) return;
        lane.loss.rewind_pending = false;
        const rolled_back = lane.engine.mysql.rolledBackGroup();
        if (!lane.engine.mysql.rewind()) {
            stderr.print("rui: Store connection lost and not regained: {s}\n", .{@errorName(lane.engine.mysql.state.failure orelse error.StoreConnectionLost)});
            self.launchGate().fail();
            return;
        }
        if (rolled_back)
            stderr.print("rui: a write failed inside a group; the group was rolled back and its chats are redone from the Store one by one\n", .{})
        else
            stderr.print("rui: Store connection lost; reconnected, and the unsaved work is redone from the Store\n", .{});
        var executor: BatchExecutor = .{ .lane = lane };
        executor.apply(.none);
        executor.endTransaction();
        invalidateReadiness(lane);
        BatchExecutor.loadIdentities(lane) catch |err| {
            stderr.print("rui: Store identities not reloaded after a reconnect: {s}\n", .{@errorName(err)});
            self.launchGate().fail();
            return;
        };
        lane.syncer.giveUpAsked() catch |err| return syncFailed(self, err);
        lane.outbox.discard();
        if (lane.count == 1) _ = Store.recordCommit(lane, &change_ring.Touched{ .everything = true }, null);
    }

    fn invalidateReadiness(lane: *Lane) void {
        lane.survey.kept = .none;
        lane.forgetEmptyMail();
        lane.ready.distrust();
    }

    fn loss(self: *Store) *HostLoss {
        const owned: *OutOfLine = @fieldParentPtr("ring", self.changes);
        return &owned.loss;
    }

    fn lossOf(self: *const Store) *const HostLoss {
        const owned: *const OutOfLine = @fieldParentPtr("ring", self.changes);
        return &owned.loss;
    }

    pub fn queue(self: *Store) *Queue {
        const owned: *OutOfLine = @fieldParentPtr("ring", self.changes);
        return &owned.queue;
    }

    pub fn validateRetryWaits(self: *Store, waits_ms: retry_policy.Waits) !void {
        try retry_policy.validateWaits(waits_ms, try readUnixMilliseconds(self.io));
    }

    pub fn commandExists(self: *Store, key: []const u8) !bool {
        return self.commandExistsFor(key, "");
    }

    pub fn commandExistsFor(self: *Store, key: []const u8, session: []const u8) !bool {
        const lane = if (session.len == 0) self.bindRoot(key) else self.bindToRef(session);
        {
            var job: LaneRead = .{ .query = .{ .exists = .{ .key = key } } };
            if (try lane.post(&job.loan, session, .direct)) return job.query.exists.saved != null;
        }
        return self.queue().run(commandExistsHeld, lane, .{ key, null, null });
    }

    fn commandExistsHeld(lane: *Lane, key: []const u8, parent: ?[]const u8, workspace: ?*Bounded(workspace_path.max_bytes)) !bool {
        const entry = try enter(lane, .commandExists, .none);
        defer entry.release();
        var access: EdgeAccess(.read, Ordinary.none) = .open(&entry);
        defer access.deinit();
        if (parent) |reference| {
            var row: configuration_domain.creation_hint.Row = .{ .replay = false, .workspace = workspace.? };
            var found: @import("access.zig").Found = .missing;
            access.readInto(configuration_domain.creation_hint, .{ .key = key, .parent = reference }, &row, &found);
            return entry.finishSessionRead(Ordinary.none, "command lookup", creationHintOn(&access, &row, &found));
        }
        return entry.finishSessionRead(Ordinary.none, "command lookup", commandExistsOn(&access, key));
    }

    fn commandExistsOn(a: anytype, key: []const u8) !bool {
        var saved: command_domain.saved_command.Result = undefined;
        command_domain.lookupCommand(a, key, &saved);
        try a.run();
        return saved != null;
    }

    pub fn crossHomeReady(self: *Store) bool {
        for (self.lanes()) |*lane| if (!lane.acceptsClients()) return false;
        return true;
    }

    pub fn acceptsClient(self: *Store, key: []const u8, session: []const u8) bool {
        if (session.len == 0 and key.len == 0) return false;
        const lane = if (session.len == 0) self.bindRoot(key) else self.bindToRef(session);
        return lane.acceptsClients();
    }

    pub const MessageDispatch = enum { direct, host };
    pub const MessageRefusal = error{MultiLaneDispatchUnavailable};

    pub const MessagePreflight = enum { replay, session_gone, fresh };

    pub fn messagePreflight(self: *Store, key: []const u8, session: []const u8, workspace: *Bounded(workspace_path.max_bytes)) !MessagePreflight {
        return self.preflightMessage(.direct, key, session, workspace);
    }

    pub fn preflightMessage(self: *Store, dispatch: MessageDispatch, key: []const u8, session: []const u8, workspace: *Bounded(workspace_path.max_bytes)) !MessagePreflight {
        var settled: PreflightRead = .{ .key = key, .session = session, .row = .{ .workspace = workspace } };
        {
            if (try self.bindToRef(session).post(&settled.loan, session, dispatch)) return settled.answer();
        }
        return self.queue().runFollowed(messagePreflightHeld, self.bindToRef(session), .{&settled}, &settled);
    }

    fn messagePreflightHeld(lane: *Lane, settled: *const PreflightRead) !MessagePreflight {
        const self = lane.host;
        if (settled.answered and !self.isFenced()) return settled.answer();
        var read: PreflightRead = .{ .key = settled.key, .session = settled.session, .row = .{ .workspace = settled.row.workspace } };
        const entry = try enter(lane, .messagePreflight, .none);
        defer entry.release();
        var access: EdgeAccess(.read, Ordinary.none) = .open(&entry);
        defer access.deinit();
        return entry.finishSessionRead(Ordinary.none, "preflight read", read.run(&access));
    }

    pub const PreflightRead = struct {
        loan: LaneLoan = .{ .kind = .preflight },
        key: []const u8,
        session: []const u8,
        saved: command_domain.saved_command.Result = undefined,
        row: agents_md_domain.workspace.Row,
        state: command_domain.state_present.Result = null,
        found: store_access.Found = .missing,
        answered: bool = false,

        pub fn queue(read: *PreflightRead, a: anytype) void {
            command_domain.lookupCommand(a, read.key, &read.saved);
            a.read(command_domain.state_present, .{ .session = read.session }, &read.state);
            a.readInto(agents_md_domain.workspace, .{ .session = read.session }, &read.row, &read.found);
        }

        pub fn followed(read: *PreflightRead) void {
            read.answered = true;
        }

        fn run(read: *PreflightRead, a: anytype) !MessagePreflight {
            read.queue(a);
            try a.run();
            return read.answer();
        }

        pub fn answer(read: *const PreflightRead) MessagePreflight {
            if (read.saved != null) return .replay;
            return if (read.found.get() and read.state != null) .fresh else .session_gone;
        }
    };

    pub fn creationHint(self: *Store, key: []const u8, parent: []const u8, workspace: *Bounded(workspace_path.max_bytes)) !bool {
        {
            var job: LaneRead = .{ .query = .{ .hint = .{ .key = key, .parent = parent, .row = .{ .replay = false, .workspace = workspace } } } };
            if (try self.bindToRef(parent).post(&job.loan, parent, .direct)) return job.query.hint.row.replay;
        }
        return self.queue().run(commandExistsHeld, self.bindToRef(parent), .{ key, parent, workspace });
    }

    fn creationHintOn(a: anytype, row: *const configuration_domain.creation_hint.Row, found: *const @import("access.zig").Found) !bool {
        try a.run();
        if (!found.get()) return error.CorruptStore;
        return row.replay;
    }

    pub const SkillsState = LaneRead.SkillsState;

    pub fn readSkills(self: *Store, allocator: std.mem.Allocator, session: []const u8) !*SkillsState {
        const out = try allocator.create(SkillsState);
        errdefer allocator.destroy(out);
        out.* = .{ .workspace = .{ .len = 0 } };
        {
            var job: LaneRead = .{ .query = .{ .skills = .{ .reading = .{ .session = session, .allocator = allocator }, .out = out } } };
            defer job.deinit();
            if (try self.bindToRef(session).post(&job.loan, session, .direct)) return out;
        }
        try self.queue().runSettled(readSkillsHeld, self.bindToRef(session), .{ allocator, session, out });
        return out;
    }

    fn readSkillsHeld(lane: *Lane, allocator: std.mem.Allocator, session: []const u8, out: *SkillsState) !void {
        const entry = try enter(lane, .readSkills, .none);
        defer entry.release();
        var access: Access(.read, error{ SessionNotFound, OutOfMemory }) = .open(&entry);
        defer access.deinit();
        return entry.finishSessionRead(error{ SessionNotFound, OutOfMemory }, "skills read", readSkillsOn(&access, allocator, session, out));
    }

    fn readSkillsOn(a: anytype, allocator: std.mem.Allocator, session: []const u8, out: *SkillsState) !void {
        var row: skills_domain.latest.Row = .{ .workspace = &out.workspace, .session = undefined };
        var found: store_access.Found = .missing;
        a.readInto(skills_domain.latest, .{ .session = session }, &row, &found);
        try a.run();
        if (!found.get()) return error.SessionNotFound;
        out.catalog = try skills_domain.read(a, allocator, session);
    }

    pub const AgentsMdCaptured = agents_md_domain.captured.Result;

    pub const AgentsMdQuery = LaneRead.AgentsMdQuery;

    pub fn readAgentsMd(self: *Store, session: []const u8, query: *AgentsMdQuery) !void {
        std.debug.assert(query.directories.len == query.captured.len);
        {
            var job: LaneRead = .{ .query = .{ .agents = .{ .session = session, .query = query } } };
            if (try self.bindToRef(session).post(&job.loan, session, .direct)) return;
        }
        try self.queue().run(readAgentsMdHeld, self.bindToRef(session), .{ session, query });
    }

    fn readAgentsMdHeld(lane: *Lane, session: []const u8, query: *AgentsMdQuery) !void {
        const entry = try enter(lane, .readAgentsMd, .none);
        defer entry.release();
        var access: Access(.read, error{SessionNotFound}) = .open(&entry);
        defer access.deinit();
        return entry.finishSessionRead(error{SessionNotFound}, "AGENTS.md read", readAgentsMdOn(&access, session, query));
    }

    fn readAgentsMdOn(a: anytype, session: []const u8, query: *AgentsMdQuery) !void {
        var row: agents_md_domain.workspace.Row = .{ .workspace = &query.workspace };
        var found: store_access.Found = .missing;
        a.readInto(agents_md_domain.workspace, .{ .session = session }, &row, &found);
        for (query.directories, query.captured) |digest, *captured| a.read(agents_md_domain.captured, .{ .session = session, .directory_digest = digest }, captured);
        try a.run();
        if (!found.get()) return error.SessionNotFound;
    }

    pub fn readAgentsMdLatest(self: *Store, arena: std.mem.Allocator, session: []const u8) ![]const agents_md_domain.Latest {
        return self.queue().run(readAgentsMdLatestHeld, self.bindToRef(session), .{ arena, session });
    }

    fn readAgentsMdLatestHeld(lane: *Lane, arena: std.mem.Allocator, session: []const u8) ![]const agents_md_domain.Latest {
        const entry = try enter(lane, .readAgentsMdLatest, .none);
        defer entry.release();
        var access: Access(.read, error{ SessionNotFound, OutOfMemory }) = .open(&entry);
        defer access.deinit();
        return entry.finishSessionRead(error{ SessionNotFound, OutOfMemory }, "AGENTS.md read", readAgentsMdLatestOn(&access, arena, session));
    }

    fn readAgentsMdLatestOn(a: anytype, arena: std.mem.Allocator, session: []const u8) ![]const agents_md_domain.Latest {
        const workspace = try arena.create(Bounded(workspace_path.max_bytes));
        var row: agents_md_domain.workspace.Row = .{ .workspace = workspace };
        var found: store_access.Found = .missing;
        a.readInto(agents_md_domain.workspace, .{ .session = session }, &row, &found);
        const latest = try arena.create(agents_md_domain.LatestList);
        latest.* = .{ .arena = arena };
        latest.queue(a, session);
        try a.run();
        if (!found.get()) return error.SessionNotFound;
        return latest.result();
    }

    pub fn configure(
        self: *Store,
        command: *const content_custody.ConfigureCommand,
        faults: Faults,
    ) error{OutOfMemory}!ConfigureReply {
        return self.configureWithInitialSkills(command, null, null, faults);
    }

    pub fn configureWithPreset(
        self: *Store,
        command: *const content_custody.ConfigureCommand,
        preset: *const configuration_domain.PresetDecision,
        faults: Faults,
    ) error{OutOfMemory}!ConfigureReply {
        return self.configureWithInitialSkills(command, preset, null, faults);
    }

    pub fn configureWithInitialSkills(self: *Store, command: *const content_custody.ConfigureCommand, preset: ?*const configuration_domain.PresetDecision, initial_skills: ?*const skills_domain.Initial, faults: Faults) error{OutOfMemory}!ConfigureReply {
        return self.configureWithCapturedSkills(command, preset, initial_skills, null, std.heap.c_allocator, faults);
    }

    pub fn configureWithCapturedSkills(self: *Store, command: *const content_custody.ConfigureCommand, preset: ?*const configuration_domain.PresetDecision, initial_skills: ?*const skills_domain.Initial, reload_capture: ?*const skills_domain.Capture, allocator: std.mem.Allocator, faults: Faults) error{OutOfMemory}!ConfigureReply {
        return self.configureWithCreationCommitted(command, preset, initial_skills, reload_capture, allocator, null, faults);
    }

    pub const CreationCommitted = struct {
        context: *anyopaque,
        call: *const fn (context: *anyopaque, session: []const u8) void,
    };

    pub fn configureWithCreationCommittedInto(self: *Store, dispatch: MessageDispatch, command: *const content_custody.ConfigureCommand, preset: ?*const configuration_domain.PresetDecision, initial_skills: ?*const skills_domain.Initial, reload_capture: ?*const skills_domain.Capture, allocator: std.mem.Allocator, committed: ?CreationCommitted, receipt: ?*command_reply.CreationConfiguration, faults: Faults) error{OutOfMemory}!ConfigureReply {
        return configureCommand(self, dispatch, command, preset, initial_skills, reload_capture, allocator, committed, receipt, null, faults);
    }

    pub fn configureWithCreationCommitted(self: *Store, command: *const content_custody.ConfigureCommand, preset: ?*const configuration_domain.PresetDecision, initial_skills: ?*const skills_domain.Initial, reload_capture: ?*const skills_domain.Capture, allocator: std.mem.Allocator, committed: ?CreationCommitted, faults: Faults) error{OutOfMemory}!ConfigureReply {
        return self.configureWithCreationCommittedInto(.direct, command, preset, initial_skills, reload_capture, allocator, committed, null, faults);
    }

    pub fn configureInto(self: *Store, command: *const content_custody.ConfigureCommand, receipt: *command_reply.CreationConfiguration, faults: Faults) error{OutOfMemory}!ConfigureReply {
        return self.configureWithCreationCommittedInto(.direct, command, null, null, null, std.heap.c_allocator, null, receipt, faults);
    }

    fn configureCommand(
        self: *Store,
        dispatch: MessageDispatch,
        command: *const content_custody.ConfigureCommand,
        preset: ?*const configuration_domain.PresetDecision,
        initial_skills: ?*const skills_domain.Initial,
        reload_capture: ?*const skills_domain.Capture,
        allocator: std.mem.Allocator,
        committed: ?CreationCommitted,
        receipt: ?*command_reply.CreationConfiguration,
        import_step: ?*const history_import_domain.Step,
        faults: Faults,
    ) error{OutOfMemory}!ConfigureReply {
        var reply: ConfigureReply = undefined;
        self.mail.configure(self, .{
            .io = self.io,
            .served = undefined,
            .tools = undefined,
            .command = command,
            .preset = preset,
            .initial_skills = initial_skills,
            .reload_capture = reload_capture,
            .allocator = allocator,
            .committed = committed,
            .reply = &reply,
            .receipt = receipt,
            .import_step = import_step,
        }, faults, dispatch) catch |err| {
            if (err == error.SessionDamaged) return .session_damaged;
            stderr.print("rui: Store configure transition failed: {s}\n", .{@errorName(err)});
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => reply = .infrastructure_failure,
            }
        };
        return reply;
    }

    pub const MessageAdmission = struct {
        session: []const u8,
        admission_id: u64,
        from_peer: bool,
    };

    pub const MessageCommitted = struct {
        context: *anyopaque,
        call: *const fn (context: *anyopaque, admission: MessageAdmission) void,
    };

    pub fn submitMessageWithModel(
        self: *Store,
        command: *const content_custody.MessageCommand,
        committed: ?MessageCommitted,
        faults: Faults,
    ) MessageReply {
        return self.submitMessageWithInitialSkills(command, committed, null, faults);
    }

    pub fn submitMessageWithInitialSkills(self: *Store, command: *const content_custody.MessageCommand, committed: ?MessageCommitted, initial_skills: ?*const skills_domain.Initial, faults: Faults) MessageReply {
        return self.submitMessageCapturedSkills(command, committed, initial_skills, null, faults);
    }

    pub fn submitMessageCapturedSkills(self: *Store, command: *const content_custody.MessageCommand, committed: ?MessageCommitted, initial_skills: ?*const skills_domain.Initial, captured_skill: ?*const skills_domain.MessageCapture, faults: Faults) MessageReply {
        return self.submitMessageCapturedSkillsInto(command, committed, initial_skills, captured_skill, null, faults);
    }

    pub fn submitMessageCapturedSkillsInto(self: *Store, command: *const content_custody.MessageCommand, committed: ?MessageCommitted, initial_skills: ?*const skills_domain.Initial, captured_skill: ?*const skills_domain.MessageCapture, receipt: ?*command_reply.CreationConfiguration, faults: Faults) MessageReply {
        return self.submitMessageQueued(.direct, command, committed, initial_skills, captured_skill, null, receipt, faults) catch .infrastructure_failure;
    }

    pub fn submitMessageWithModelInto(self: *Store, command: *const content_custody.MessageCommand, committed: ?MessageCommitted, receipt: *command_reply.CreationConfiguration, faults: Faults) MessageReply {
        return self.submitMessageCapturedSkillsInto(command, committed, null, null, receipt, faults);
    }

    pub fn submitMessageParts(self: *Store, command: *const content_custody.MessageCommand, loan: @import("../InputCapture.zig").Loan, committed: ?MessageCommitted, faults: Faults) !MessageReply {
        return self.submitMessagePartsCapturedSkills(command, loan, committed, null, null, faults);
    }

    pub fn submitMessagePartsCapturedSkills(
        self: *Store,
        command: *const content_custody.MessageCommand,
        loan: @import("../InputCapture.zig").Loan,
        committed: ?MessageCommitted,
        initial_skills: ?*const skills_domain.Initial,
        captured_skill: ?*const skills_domain.MessageCapture,
        faults: Faults,
    ) !MessageReply {
        return self.submitMessagePartsCapturedSkillsInto(command, loan, committed, initial_skills, captured_skill, null, faults);
    }

    pub fn submitMessagePartsCapturedSkillsInto(
        self: *Store,
        command: *const content_custody.MessageCommand,
        loan: @import("../InputCapture.zig").Loan,
        committed: ?MessageCommitted,
        initial_skills: ?*const skills_domain.Initial,
        captured_skill: ?*const skills_domain.MessageCapture,
        receipt: ?*command_reply.CreationConfiguration,
        faults: Faults,
    ) !MessageReply {
        var saving = try content_parts.Saving.init(.{ .captured = loan });
        return self.submitMessageQueued(.direct, command, committed, initial_skills, captured_skill, &saving, receipt, faults);
    }

    pub fn submitMessagePartsCapturedSkillsForTesting(
        self: *Store,
        command: *const content_custody.MessageCommand,
        loan: @import("../InputCapture.zig").Loan,
        initial_skills: ?*const skills_domain.Initial,
        captured_skill: ?*const skills_domain.MessageCapture,
    ) !MessageReply {
        if (!@import("builtin").is_test) @compileError("test-only compound Message fixture");
        return self.submitMessagePartsCapturedSkills(command, loan, null, initial_skills, captured_skill, .{});
    }

    pub fn submitHostMessage(
        self: *Store,
        dispatch: MessageDispatch,
        command: *const content_custody.MessageCommand,
        loan: ?@import("../InputCapture.zig").Loan,
        committed: ?MessageCommitted,
        initial: ?*const skills_domain.Initial,
        captured: ?*const skills_domain.MessageCapture,
        receipt: ?*command_reply.CreationConfiguration,
        faults: Faults,
    ) MessageRefusal!MessageReply {
        var saving = if (loan) |parts| content_parts.Saving.init(.{ .captured = parts }) catch return .infrastructure_failure else null;
        return self.submitMessageQueued(dispatch, command, committed, initial, captured, if (saving) |*value| value else null, receipt, faults);
    }

    fn submitMessageQueued(
        self: *Store,
        dispatch: MessageDispatch,
        command: *const content_custody.MessageCommand,
        committed: ?MessageCommitted,
        initial_skills: ?*const skills_domain.Initial,
        captured_skill: ?*const skills_domain.MessageCapture,
        saving: ?*content_parts.Saving,
        receipt: ?*command_reply.CreationConfiguration,
        faults: Faults,
    ) MessageRefusal!MessageReply {
        var reply: MessageReply = undefined;
        const input: command_domain.SubmitMessage.Input = .{
            .io = self.io,
            .served = self.servedSet(),
            .tools = self.hostTools(),
            .command = command,
            .committed = committed,
            .initial_skills = initial_skills,
            .captured = captured_skill,
            .parts_saving = saving,
            .reply = &reply,
            .receipt = receipt,
        };
        self.mail.submit_message(self, dispatch, input, faults) catch |err| switch (err) {
            error.MultiLaneDispatchUnavailable => return error.MultiLaneDispatchUnavailable,
            error.SessionDamaged => return .session_damaged,
            else => return .infrastructure_failure,
        };
        return reply;
    }

    pub fn stopSession(
        self: *Store,
        command: *const command_input.SessionStopCommand,
        faults: Faults,
    ) SessionStopReply {
        EntryTrace.fromControl(faults.control_trace).mark(.requested);
        {
            var cancel_batch: command_domain.CancellationBatch = undefined;
            var job: Mutation(command_domain.StopSession) = .{ .input = .ofStop(command, &cancel_batch), .faults = faults };
            const session = command.session.slice();
            if (self.bindToRef(session).post(&job.loan, session, .direct) catch |err| return commandFailure(SessionStopReply, err)) return job.reply;
        }
        return self.queue().write(stopSessionHeld, self.bindTo(command.session.bytes[0..session_id.bytes]), .{ command, faults });
    }

    fn stopSessionHeld(
        lane: *Lane,
        command: *const command_input.SessionStopCommand,
        faults: Faults,
    ) SessionStopReply {
        var cancel_batch: command_domain.CancellationBatch = undefined;
        const result = transition.apply(lane, .stopSession, command_domain.StopSession, .ofStop(command, &cancel_batch), faults) catch |err| return commandFailure(SessionStopReply, err);
        return noteControl(lane, result);
    }

    pub fn retrySession(self: *Store, command: *const command_input.SessionRetryCommand, faults: Faults) SessionRetryReply {
        return self.queue().write(retrySessionHeld, self.bindTo(command.session.bytes[0..session_id.bytes]), .{ command, faults });
    }

    fn retrySessionHeld(lane: *Lane, command: *const command_input.SessionRetryCommand, faults: Faults) SessionRetryReply {
        return transition.apply(lane, .retrySession, command_domain.SaveSessionControl(.session_retry), .{ .command = command }, faults) catch |err| commandFailure(SessionRetryReply, err);
    }

    pub fn pinSession(self: *Store, command: *const command_input.SessionPinCommand, faults: Faults) SessionPinReply {
        return self.queue().write(pinSessionHeld, self.bindTo(command.session.bytes[0..session_id.bytes]), .{ command, faults });
    }

    fn pinSessionHeld(lane: *Lane, command: *const command_input.SessionPinCommand, faults: Faults) SessionPinReply {
        return transition.apply(lane, .pinSession, command_domain.SaveSessionControl(.session_pin), .{ .command = command }, faults) catch |err| commandFailure(SessionPinReply, err);
    }

    pub fn archiveSession(self: *Store, command: *const command_input.SessionArchiveCommand, faults: Faults) SessionArchiveReply {
        EntryTrace.fromControl(faults.control_trace).mark(.requested);
        {
            var cancel_batch: command_domain.CancellationBatch = undefined;
            var job: Mutation(command_domain.ArchiveSession) = .{ .input = .{ .command = command, .scratch = &cancel_batch }, .faults = faults };
            const session = command.session.slice();
            if (self.bindToRef(session).post(&job.loan, session, .direct) catch |err| return commandFailure(SessionArchiveReply, err)) return job.reply;
        }
        return self.queue().write(archiveSessionHeld, self.bindTo(command.session.bytes[0..session_id.bytes]), .{ command, faults });
    }

    fn archiveSessionHeld(lane: *Lane, command: *const command_input.SessionArchiveCommand, faults: Faults) SessionArchiveReply {
        var cancel_batch: command_domain.CancellationBatch = undefined;
        return noteControl(lane, transition.apply(lane, .archiveSession, command_domain.ArchiveSession, .{ .command = command, .scratch = &cancel_batch }, faults) catch |err| commandFailure(SessionArchiveReply, err));
    }

    pub fn interruptModel(
        self: *Store,
        command: *const command_input.ModelInterruptionCommand,
        faults: Faults,
    ) ModelInterruptionReply {
        EntryTrace.fromControl(faults.control_trace).mark(.requested);
        {
            var job: Mutation(command_domain.InterruptModel) = .{ .input = .{ .command = command }, .faults = faults };
            const session = command.session.slice();
            if (self.bindToRef(session).post(&job.loan, session, .direct) catch |err| return commandFailure(ModelInterruptionReply, err)) return job.reply;
        }
        return self.queue().write(interruptModelHeld, self.bindTo(command.session.bytes[0..session_id.bytes]), .{ command, faults });
    }

    fn interruptModelHeld(
        lane: *Lane,
        command: *const command_input.ModelInterruptionCommand,
        faults: Faults,
    ) ModelInterruptionReply {
        return noteControl(lane, transition.apply(lane, .interruptModel, command_domain.InterruptModel, .{ .command = command }, faults) catch |err| commandFailure(ModelInterruptionReply, err));
    }

    pub fn decidePermission(
        self: *Store,
        command: *const command_input.PermissionDecisionCommand,
        faults: Faults,
    ) PermissionDecisionReply {
        EntryTrace.fromControl(faults.control_trace).mark(.requested);
        return self.permissionDecision(command, null, faults);
    }

    pub const message_denial = "declined: a new message arrived; ask again if still needed";

    pub fn declineForMessage(self: *Store, command: *const command_input.PermissionDecisionCommand, faults: Faults) PermissionDecisionReply {
        return self.permissionDecision(command, message_denial, faults);
    }

    fn permissionDecision(self: *Store, command: *const command_input.PermissionDecisionCommand, reason: ?[]const u8, faults: Faults) PermissionDecisionReply {
        var input: command_domain.DecidePermission.Input = .{ .command = command, .target = null, .denial_reason = reason };
        {
            var job: Mutation(command_domain.DecidePermission) = .{ .input = input, .faults = faults };
            const session = command.session.slice();
            if (self.bindToRef(session).post(&job.loan, session, .direct) catch |err| {
                if (err != error.PermissionRedirect) return commandFailure(PermissionDecisionReply, err);
                const target = job.input.ownerRef();
                var redirected: Mutation(command_domain.DecidePermission) = .{ .input = job.input, .faults = faults };
                if (self.bindToRef(target).post(&redirected.loan, target, .direct) catch |redirect_err| return commandFailure(PermissionDecisionReply, redirect_err)) return redirected.reply;
                return .infrastructure_failure;
            }) return job.reply;
        }
        input.target = self.permissionTarget(command) catch |err| return commandFailure(PermissionDecisionReply, err);
        return self.queue().write(decidePermissionHeld, self.bindToRef(command_domain.DecidePermission.Input.ownerRef(&input)), .{ input, faults });
    }

    pub fn permissionTarget(self: *Store, command: *const command_input.PermissionDecisionCommand) !command_domain.PermissionTarget {
        {
            const session = command.session.slice();
            var job: LaneRead = .{ .query = .{ .permission = .{ .command = command } } };
            if (try self.bindToRef(session).post(&job.loan, session, .direct)) return job.query.permission.target;
        }
        return self.queue().run(permissionTargetHeld, self.bindToRef(command.session.slice()), .{command});
    }

    fn permissionTargetHeld(lane: *Lane, command: *const command_input.PermissionDecisionCommand) !command_domain.PermissionTarget {
        try settleDeferred(lane);
        const entry = try enter(lane, .permissionTarget, .none);
        defer entry.release();
        var access: EdgeReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finishSessionRead(Ordinary.none, "permission target read", command_domain.permissionTarget(&access, command));
    }

    fn decidePermissionHeld(lane: *Lane, input: command_domain.DecidePermission.Input, faults: Faults) PermissionDecisionReply {
        return noteControl(lane, transition.apply(lane, if (input.denial_reason == null) .decidePermission else .declineForMessage, command_domain.DecidePermission, input, faults) catch |err| commandFailure(PermissionDecisionReply, err));
    }

    pub fn publishActionValue(self: *Store, handle: []const u8, key: []const u8, payload: []const u8) !action_value.Result {
        return self.publishActionValueFrom(null, handle, key, payload, .{});
    }

    pub fn publishActionValueForTesting(self: *Store, handle: []const u8, key: []const u8, payload: []const u8, faults: Faults) !action_value.Result {
        return self.publishActionValueFrom(null, handle, key, payload, faults);
    }

    pub fn publishActionValueFrom(self: *Store, session: ?change_ring.Id, handle: []const u8, key: []const u8, payload: []const u8, faults: Faults) !action_value.Result {
        const known = session orelse return self.routeScan(publishActionValueHeld, .{ session, handle, key, payload, faults });
        return switch (try self.queue().write(publishActionValueHeld, self.bindTo(&known), .{ session, handle, key, payload, faults })) {
            .done => |result| result,
            .routed => error.SessionOutsideLane,
        };
    }

    pub fn publishActionValuePassForTesting(self: *Store, handle: []const u8, key: []const u8, payload: []const u8, faults: Faults) !transition.Routed(action_value.Result) {
        comptime std.debug.assert(@import("builtin").is_test);
        return self.queue().write(publishActionValueHeld, self.bind(), .{ @as(?change_ring.Id, null), handle, key, payload, faults });
    }

    fn publishActionValueHeld(lane: *Lane, session: ?change_ring.Id, handle: []const u8, key: []const u8, payload: []const u8, faults: Faults) !transition.Routed(action_value.Result) {
        const entry = try enter(lane, .publishActionValue, .fromControl(faults.control_trace));
        defer entry.release();
        const publication = try entry.finishSessionRead(Ordinary.none, "Action value publication", entry.lookup(action_value.Publication, .{ .known = session, .handle = handle, .key = key, .bytes = payload }));
        var publish: action_value.Publish = .{ .input = switch (publication) {
            .answered => |result| return .{ .done = result },
            .publish => |input| input,
        } };
        if (!lane.homes(&publish.input.session)) return .{ .routed = publish.input.session };
        return .{ .done = try entry.finishRequest(action_value.Publish.Ordinary, faults, "Action value publication", transition.run(&entry, action_value.Publish, &publish, faults)) };
    }

    pub fn backgroundAction(self: *Store, source: action_control_domain.Control.Source, faults: Faults) @import("../action_control.zig").Reply {
        EntryTrace.fromControl(faults.control_trace).mark(.requested);
        return self.queue().write(backgroundActionHeld, switch (source) {
            .command => |command| self.bindTo(command.session.bytes[0..session_id.bytes]),
            .live_action => |*live| self.bindTo(&live.session),
        }, .{ source, faults });
    }

    fn backgroundActionHeld(lane: *Lane, source: action_control_domain.Control.Source, faults: Faults) @import("../action_control.zig").Reply {
        const entry = enter(lane, .backgroundAction, .fromControl(faults.control_trace)) catch return .infrastructure_failure;
        defer entry.release();
        const Control = action_control_domain.Control;
        var control: Control = .{ .input = .{ .source = source, .scratch = lane.reportScratch(Control.Scratch) } };
        const ran = transition.run(&entry, Control, &control, faults);
        const finished = if (source == .command) entry.finishRequest(Control.Ordinary, faults, "Action decision", ran) else entry.finishTransaction(Control.Ordinary, faults, ran);
        const result = finished catch |err| commandFailure(Control.Result, err);
        return noteControl(lane, result);
    }

    fn unchangedSession(self: *const Store, since: ?change_ring.SessionToken) ?change_ring.SessionToken {
        const token = since orelse return null;
        return if (self.notModified(.{ .instance = token.instance, .generation = token.generation })) token else null;
    }

    fn unchangedSessionHeld(self: *const Store, since: ?change_ring.SessionToken, generation: u64) ?change_ring.SessionToken {
        const token = since orelse return null;
        if (!std.mem.eql(u8, &token.instance, &self.instance) or token.generation > generation) return null;
        const changes = self.lockChanges();
        defer self.unlockChanges();
        return if (changes.mayHave(&token.session, token.generation, generation, .change, null, 0)) null else token.at(generation);
    }

    fn sessionSince(session: []const u8, since: ?change_ring.SessionToken) ?change_ring.SessionToken {
        const token = since orelse return null;
        return if (std.mem.eql(u8, session, &token.session)) token else null;
    }

    fn activitySince(request: *const activity_read.ActivityPage) ?change_ring.SessionToken {
        if (request.direction != .forward or request.end != null or request.ordinal != null) return null;
        return sessionSince(request.session.slice(), request.since);
    }

    pub fn observeCommand(self: *Store, key: []const u8, since: ?change_ring.SessionToken, out: *Observed) !void {
        if (self.unchangedSession(since)) |token| {
            out.* = .{ .not_modified = token };
            return;
        }
        if (self.bindRoot(key).acceptsClients()) if (self.unchangedSessionHeld(since, self.settledGeneration())) |token| {
            out.* = .{ .not_modified = token };
            return;
        };
        {
            out.* = .{ .full = .{ .token = null } };
            var read: command_domain.Observe = .{ .key = key, .observation = &out.full.observation };
            var job: LaneRead = .{ .query = .{ .observe = .{ .read = &read } } };
            var generation = self.settledGeneration();
            if (try self.bindRoot(key).post(&job.loan, "", .direct)) {
                if (job.query.observe.elsewhere) |session| {
                    read = .{ .key = key, .observation = &out.full.observation };
                    var homed: LaneRead = .{ .query = .{ .observe = .{ .read = &read } } };
                    generation = self.settledGeneration();
                    if (!try self.bindToRef(&session).post(&homed.loan, &session, .direct)) return error.StoreFenced;
                    if (out.full.observation.status != .absent and !out.full.observation.target.eql(&session)) return error.SessionDamaged;
                }
                out.full.token = self.observedToken(generation, &out.full.observation);
                return;
            }
        }
        return self.queue().run(observeCommandHeld, self.bind(), .{ key, since, out });
    }

    fn observeCommandHeld(lane: *Lane, key: []const u8, since: ?change_ring.SessionToken, out: *Observed) !void {
        const self = lane.host;
        const entry = try enter(lane, .observeCommand, .none);
        defer entry.release();
        const generation = self.commitGeneration();
        if (self.unchangedSessionHeld(since, generation)) |token| {
            entry.answering();
            out.* = .{ .not_modified = token };
            return;
        }
        out.* = .{ .full = .{ .token = null } };
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        try entry.finishSessionRead(Ordinary.none, "command observation", command_domain.observeCommand(&access, key, &out.full.observation));
        out.full.token = self.observedToken(generation, &out.full.observation);
    }

    fn observedToken(self: *const Store, generation: u64, observation: *const command_domain.CommandObservation) ?change_ring.SessionToken {
        if (observation.status == .absent or !session_id.valid(observation.target.slice())) return null;
        return .{ .instance = self.instance, .generation = generation, .session = observation.target.slice()[0..session_id.bytes].* };
    }

    pub fn commandResult(self: *Store, key: []const u8) !ContentReference {
        return self.queue().run(commandResultHeld, self.bind(), .{key});
    }

    fn commandResultHeld(lane: *Lane, key: []const u8) !ContentReference {
        const entry = try enter(lane, .commandResult, .none);
        defer entry.release();
        var access: EdgeReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finishSessionRead(Ordinary.result, "command result", command_domain.commandResult(&access, key));
    }

    pub fn inspectSession(self: *Store, session_ref: []const u8, out: *SessionObservation) !void {
        {
            var read: reads_domain.Inspection = .{ .session = session_ref, .out = out };
            var job: LaneRead = .{ .query = .{ .inspect = &read } };
            if (try self.bindToRef(session_ref).post(&job.loan, session_ref, .direct)) return;
        }
        return self.queue().run(inspectSessionHeld, self.bindToRef(session_ref), .{ session_ref, out });
    }

    fn inspectSessionHeld(lane: *Lane, session_ref: []const u8, out: *SessionObservation) !void {
        const entry = try enter(lane, .inspectSession, .none);
        defer entry.release();
        var access: EdgeReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finishSessionRead(Ordinary.none, "session read", reads_domain.inspectSession(&access, session_ref, out));
    }

    pub fn readDiagnostics(self: *Store, request: *const diagnostic_read.Request, out: *diagnostic_read.Page) !void {
        try request.validate();
        return self.queue().run(readDiagnosticsHeld, self.bindToRef(request.session.slice()), .{ request, out });
    }

    fn readDiagnosticsHeld(lane: *Lane, request: *const diagnostic_read.Request, out: *diagnostic_read.Page) !void {
        const entry = try enter(lane, .readDiagnostics, .none);
        defer entry.release();
        var access: EdgeReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finishSessionRead(Ordinary.page, "diagnostics read", @import("domain/diagnostic_read.zig").read(&access, request, out));
    }

    pub fn activityPage(self: *Store, request: *const activity_read.ActivityPage, out: *activity_facts.Page) !void {
        try request.validate();
        var job: LaneRead = .{ .query = .{ .activity_page = .{ .request = request, .out = out } } };
        if (try self.readSnapshot(&job)) return;
        if (self.unchangedSession(activitySince(request))) |token| {
            out.not_modified = true;
            out.token = token;
            return;
        }
        return self.queue().run(activityPageHeld, self.bindToRef(request.session.slice()), .{&job});
    }

    fn activityPageHeld(lane: *Lane, job: *LaneRead) !void {
        try settleDeferred(lane);
        const entry = try enter(lane, .activityPage, .none);
        defer entry.release();
        var scratch: reads_domain.ActivityQuery.Scratch = undefined;
        var query = lane.activityQuery(job, &scratch) orelse return entry.answering();
        defer query.deinit();
        try entry.finishSessionRead(Ordinary.page, "activity read", transition.run(&entry, reads_domain.ActivityQuery, &query, .{}));
        lane.host.completeActivity(query.request, query.page, job.query.activity_page.generation);
    }

    fn completeActivity(self: *Store, request: *const activity_read.ActivityPage, out: *activity_facts.Page, generation: u64) void {
        out.not_modified = false;
        out.work.read_version = .{ .instance = self.instance, .generation = self.commitGeneration() };
        if (request.direction == .forward and request.end == null and !out.more and
            out.work.work.state != .retrying and out.work.work.state != .pending) out.token = .{
            .instance = self.instance,
            .generation = generation,
            .session = request.session.slice()[0..session_id.bytes].*,
        };
    }

    pub fn catchUpCorpus(self: *Store) !bool {
        if (self.kind() != .sqlite) return false;
        const lane = self.bind();
        if (lane.unit != null) return catchUpCorpusHeld(lane);
        return self.queue().run(catchUpCorpusHeld, lane, .{});
    }

    fn catchUpCorpusHeld(lane: *Lane) !bool {
        const entry = try enter(lane, .catchUpCorpus, .none);
        defer entry.release();
        return entry.finish(Ordinary.none, lane.engine.sqlite.catchUpCorpus(&entry));
    }

    pub fn searchSessions(self: *Store, request: *const @import("../session_search.zig").Request, out: *@import("../session_search.zig").Page) !void {
        var job: LaneRead = .{ .query = .{ .corpus = .{ .request = request, .out = out } } };
        if (try self.bind().post(&job.loan, "", .direct)) return;
        return self.queue().run(searchSessionsHeld, self.bind(), .{ request, out });
    }

    fn searchSessionsHeld(lane: *Lane, request: *const @import("../session_search.zig").Request, out: *@import("../session_search.zig").Page) !void {
        if (lane.engine != .sqlite) {
            out.reset(.unsupported);
            return;
        }
        const entry = try enter(lane, .searchSessions, .none);
        defer entry.release();
        return entry.finish(Ordinary.corpus_search, lane.engine.sqlite.searchCorpus(&entry, request, out));
    }

    pub fn searchActivity(self: *Store, request: *const activity_read.ActivitySearch, out: *activity_facts.Search) !void {
        try request.validate();
        const mapped = try @import("../os/pages.zig").Mapped(reads_domain.ActivitySearchState).map();
        defer mapped.unmap();
        mapped.value.* = .{ .request = request, .out = out };
        var read: reads_domain.ActivityRead = .{ .input = .{ .search = mapped.value } };
        defer read.deinit();
        var job: LaneRead = .{ .query = .{ .activity = &read } };
        defer self.bindToRef(request.session.slice()).noteContentRead(mapped.value.read_bytes);
        try self.readPublic(&job, request.session.slice(), .snapshot);
    }

    pub fn openActivityBody(self: *Store, request: *const activity_read.ReadActivityContent) !reads_domain.ActivityBody {
        if (request.position == 0 or request.position > std.math.maxInt(i64) or request.ordinal > std.math.maxInt(i64)) return error.ContentNotFound;
        var read: reads_domain.ActivityRead = .{ .input = .{ .body = .{ .request = request } } };
        defer read.deinit();
        var job: LaneRead = .{ .query = .{ .activity = &read } };
        try self.readPublic(&job, request.session.slice(), .snapshot);
        return read.input.body.result;
    }

    pub fn openActivityContent(self: *Store, request: *const activity_read.ReadActivityContent) !ContentLocation {
        return switch (try self.openActivityBody(request)) {
            .content => |stored| self.contentAt(self.bindToRef(request.session.slice()), stored),
            .tool_set => error.ContentNotFound,
        };
    }

    pub fn contentAt(self: *Store, lane: *Lane, stored: @FieldType(reads_domain.ActivityBody, "content")) ContentLocation {
        std.debug.assert(lane.host == self);
        return .{ .lane = lane, .content_id = stored.content_id, .reference = stored.reference };
    }

    pub fn activityTool(self: *Store, request: *const activity_read.ReadActivityContent) !reads_domain.ActivityTool {
        return self.queue().run(activityToolHeld, self.bindToRef(request.session.slice()), .{request});
    }

    fn activityToolHeld(lane: *Lane, request: *const activity_read.ReadActivityContent) !reads_domain.ActivityTool {
        if (request.position == 0 or request.position > std.math.maxInt(i64) or request.ordinal > std.math.maxInt(i64)) return error.ContentNotFound;
        const entry = try enter(lane, .activityTool, .none);
        defer entry.release();
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finishSessionRead(Ordinary.content, "activity tool read", reads_domain.activityTool(&access, request));
    }

    pub fn failedResponseBinding(self: *Store, session_ref: []const u8, operation: u64, attempt_ordinal: u64) !AttemptBinding {
        return self.queue().run(failedResponseBindingHeld, self.bindToRef(session_ref), .{ session_ref, operation, attempt_ordinal });
    }

    fn failedResponseBindingHeld(lane: *Lane, session_ref: []const u8, operation: u64, attempt_ordinal: u64) !AttemptBinding {
        const entry = try enter(lane, .failedResponseBinding, .none);
        defer entry.release();
        var access: EdgeReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finishSessionRead(error{ContentNotFound}, "failed response read", report_domain.failedResponseBinding(&access, session_ref, operation, attempt_ordinal));
    }

    pub fn readSessionReport(self: *Store, session_ref: []const u8, profile: cli_value.ReportProfile, visitor: anytype) !void {
        const PressureRead = model_admission_domain.PartsPressure.Read;
        var mapped: ?@import("../os/pages.zig").Mapped(PressureRead) = null;
        defer if (mapped) |work| {
            work.value.deinit();
            work.unmap();
        };
        var pressure: session_report_read.Pressure = .{};
        var token: ?change_ring.SessionToken = null;
        while (!try self.readSessionReportStep(session_ref, profile, visitor, &pressure, &token)) {
            if (mapped == null) mapped = try @import("../os/pages.zig").Mapped(PressureRead).map();
            try pressure.resolve(self, mapped.?.value);
        }
    }

    pub fn readSessionReportStep(self: *Store, session_ref: []const u8, profile: cli_value.ReportProfile, visitor: anytype, pressure: *session_report_read.Pressure, token: *?change_ring.SessionToken) !bool {
        var watched: session_report_read.Watched(@TypeOf(visitor)) = .{ .visitor = visitor };
        if (profile == .current) {
            const mapped = try @import("../os/pages.zig").Mapped(session_report_read.CurrentPage).map();
            defer mapped.unmap();
            const page = mapped.value;
            page.init(session_ref, visitor);
            defer page.deinit();
            if (try self.bindToRef(session_ref).post(&page.loan, session_ref, .direct)) return true;
        }
        return self.queue().runSettled(SessionReportHeld(@TypeOf(visitor)).readSessionReportHeld, self.bindToRef(session_ref), .{ session_ref, profile, &watched, pressure, token });
    }

    fn SessionReportHeld(comptime Visitor: type) type {
        return struct {
            fn readSessionReportHeld(lane: *Lane, session_ref: []const u8, profile: cli_value.ReportProfile, watched: *session_report_read.Watched(Visitor), pressure: *session_report_read.Pressure, token: *?change_ring.SessionToken) !bool {
                const self = lane.host;
                const entry = try enter(lane, .readSessionReport, .none);
                defer entry.release();
                const generation = self.commitGeneration();
                if (pressure.hasRead() and self.unchangedSessionHeld(token.*, generation) == null) pressure.* = .{};
                var access: EdgeReadAccess = .open(&entry);
                defer access.deinit();
                const result = session_report_read.readSessionReportWithPressure(&access, session_ref, profile, watched, pressure);
                if (result) |_| {} else |err| {
                    if (err == error.PartsPressureRequired) {
                        token.* = .{ .instance = self.instance, .generation = generation, .session = session_ref[0..session_id.bytes].* };
                        entry.answering();
                        return false;
                    }
                    if (watched.failed) {
                        entry.answering();
                        return err;
                    }
                }
                try entry.finishSessionRead(Ordinary.none, "report read", result);
                return true;
            }
        };
    }

    pub fn publishRetryCrossings(self: *Store, from: u64, now: u64) !u64 {
        return self.queue().runSettled(publishRetryCrossingsHeld, self.bind(), .{ from, now });
    }

    fn publishRetryCrossingsHeld(lane: *Lane, from: u64, now: u64) !u64 {
        const self = lane.host;
        const entry = try enter(lane, .publishRetryCrossings, .none);
        defer entry.release();
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        var crossings: session_list_read.RetryCrossings = .{};
        try entry.finish(Ordinary.none, session_list_read.retryCrossings(&access, from, now, &crossings));
        try lane.publishCrossings(&crossings);
        return self.commitGeneration();
    }

    pub fn readSessionList(self: *Store, request: *const session_list.ListSessions, visitor: anytype, pages: *session_list_read.Scratch) !void {
        try request.validate();
        {
            var job: LaneRead = .{ .query = .{ .list = .{ .request = request, .scratch = pages } } };
            defer job.deinit();
            if (try self.readSnapshot(&job)) return job.query.list.visit(visitor);
        }
        var watched: session_list_read.Watched(@TypeOf(visitor)) = .{ .visitor = visitor };
        try self.queue().runSettled(SessionListHeld(@TypeOf(visitor)).readSessionListHeld, self.bind(), .{ request, pages, &watched });
    }

    fn readSnapshot(self: *Store, job: *LaneRead) !bool {
        const homes = self.lanes();
        job.loan.kind = .snapshot;
        var held: usize = 0;
        defer for (homes[0..held]) |*lane| lane.releaseMarker();
        for (homes[0 .. homes.len - 1]) |*lane| {
            var marker: LaneLoan = .{ .kind = .marker };
            if (!try lane.post(&marker, "", .direct)) return if (held == 0) false else error.StoreFenced;
            held += 1;
        }
        if (!try homes[held].post(&job.loan, "", .direct)) return if (held == 0) false else error.StoreFenced;
        return true;
    }

    fn SessionListHeld(comptime Visitor: type) type {
        return struct {
            fn readSessionListHeld(lane: *Lane, request: *const session_list.ListSessions, pages: *session_list_read.Scratch, watched: *session_list_read.Watched(Visitor)) !void {
                const entry = try enter(lane, LaneRead.listPoint(request), .none);
                defer entry.release();
                var access: EdgeReadAccess = .open(&entry);
                defer access.deinit();
                const result = session_list_read.readSessionList(&access, request, pages, watched);
                return entry.finishCapture(watched.failed, result);
            }
        };
    }

    pub fn readAction(self: *Store, request: *const @import("../action_read.zig").Request, out: *@import("../action_read.zig").Read) !void {
        return self.queue().run(readActionHeld, self.bindToRef(request.session.slice()), .{ request, out });
    }

    fn readActionHeld(lane: *Lane, request: *const @import("../action_read.zig").Request, out: *@import("../action_read.zig").Read) !void {
        const entry = try enter(lane, .readAction, .none);
        defer entry.release();
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finishSessionRead(Ordinary.action_read, "Action read", action_read_domain.actionRead(&access, request, out));
    }

    pub fn actionArguments(self: *Store, session_ref: []const u8, action_id: u64) !ContentReference {
        return self.actionContent(session_ref, action_id, .arguments);
    }

    pub fn actionCallId(self: *Store, session_ref: []const u8, action_id: u64) !ContentReference {
        return self.actionContent(session_ref, action_id, .call_id);
    }

    fn actionContent(self: *Store, session_ref: []const u8, action_id: u64, field: tool_proposal.Field) !ContentReference {
        return self.queue().run(actionContentHeld, self.bindToRef(session_ref), .{ session_ref, action_id, field });
    }

    fn actionContentHeld(lane: *Lane, session_ref: []const u8, action_id: u64, field: tool_proposal.Field) !ContentReference {
        const entry = try enter(lane, .actionContent, .none);
        defer entry.release();
        if (action_id == 0 or action_id > std.math.maxInt(i64)) {
            entry.answering();
            return error.ActionNotFound;
        }
        var access: EdgeReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finishSessionRead(Ordinary.action_content, "Action content read", action_domain.actionContent(&access, session_ref, action_id, field));
    }

    pub fn admitNextModelAttempt(self: *Store, faults: Faults) !?AttemptAdmission {
        if (!@import("builtin").is_test) @compileError("Production admission must select an explicit work kind");
        return try self.admitModelAttempt(.message, faults) orelse
            self.admitModelAttempt(.tool_continuation, faults);
    }

    pub fn admitModelAttempt(self: *Store, admission_kind: ModelAdmissionKind, faults: Faults) !?AttemptAdmission {
        return self.admitModelAttemptInto(admission_kind, faults, null);
    }

    pub fn admitModelAttemptInto(self: *Store, admission_kind: ModelAdmissionKind, faults: Faults, start: ?historical_domain.RequestStart) !?AttemptAdmission {
        const mapped = try @import("../os/pages.zig").Mapped(model_admission_domain.AdmissionPreparation).map();
        defer mapped.unmap();
        mapped.value.init();
        defer mapped.value.deinit();
        while (true) switch (try self.admitModelAttemptStep(admission_kind, faults, start, mapped.value)) {
            .progress => {},
            .done => |selected_attempt| return selected_attempt,
        };
    }

    pub fn admitModelAttemptStep(self: *Store, admission_kind: ModelAdmissionKind, faults: Faults, start: ?historical_domain.RequestStart, preparation: *model_admission_domain.AdmissionPreparation) !model_admission_domain.AdmissionProgress {
        var out: [1]AttemptAdmission = undefined;
        if (try self.admitModels(admission_kind, faults, start, preparation, &out) != 0) return .{ .done = out[0] };
        return if (preparation.pending()) .progress else .{ .done = null };
    }

    pub fn advanceModelAdmissionReads(self: *Store, preparation: *model_admission_domain.AdmissionPreparation) !bool {
        if (!preparation.pending() or preparation.pendingReady()) return false;
        errdefer preparation.deinit();
        const session = preparation.owner();
        self.readModelAdmission(preparation) catch |err| {
            if (err != error.SessionDamaged) return err;
            try self.leaveOut(session);
            preparation.deinit();
        };
        return true;
    }

    pub fn leaveOut(self: *Store, session: change_ring.Id) !void {
        return self.queue().run(leaveOutHeld, self.bindTo(&session), .{session});
    }

    pub fn leavesOut(self: *const Store, session: *const change_ring.Id) bool {
        return self.bindTo(session).ready.leftOut().contains(session.*);
    }

    fn leaveOutHeld(lane: *Lane, session: change_ring.Id) error{}!void {
        lane.leaveOut(session);
    }

    fn readModelAdmission(self: *Store, preparation: *model_admission_domain.AdmissionPreparation) !void {
        if (preparation.phase == .weighing) {
            if (try self.advancePartsPressure(&preparation.read)) preparation.phase = .ready;
        } else {
            _ = try self.advanceHistoryFloorFor(&preparation.floor_session, preparation.floor.?.value);
        }
    }

    pub const ModelAdmissions = model_admission_domain.Admissions;

    fn closeStartedRequest(items: []const AttemptAdmission, start: ?historical_domain.RequestStart) void {
        for (items) |answer| if (answer.request_started) start.?.view.close();
    }

    fn discardAdmissions(batch: *ModelAdmissions, start: ?historical_domain.RequestStart) void {
        closeStartedRequest(batch.items(), start);
        batch.len = 0;
    }

    pub fn admitModels(self: *Store, admission_kind: ModelAdmissionKind, faults: Faults, start: ?historical_domain.RequestStart, preparation: *model_admission_domain.AdmissionPreparation, out: []AttemptAdmission) !usize {
        var batch: ModelAdmissions = .{ .out = out };
        errdefer discardAdmissions(&batch, start);
        return self.admitModelBatch(admission_kind, faults, start, preparation, &batch);
    }

    pub fn admitModelBatch(self: *Store, admission_kind: ModelAdmissionKind, faults: Faults, start: ?historical_domain.RequestStart, preparation: *model_admission_domain.AdmissionPreparation, batch: *ModelAdmissions) !usize {
        comptime std.debug.assert(@import("builtin").is_test);
        batch.len = 0;
        var completion: Queue.Completion = .rejected;
        errdefer if (completion == .rejected) discardAdmissions(batch, start);
        if (batch.out.len == 0) return 0;
        const selected = switch (try self.admissionSelect(admission_kind, preparation, batch.out.len)) {
            .done => return 0,
            .work => |work| work,
        };
        return self.admitModelsFrom(admission_kind, faults, start, preparation, batch, selected, &completion);
    }

    pub const AdmissionUnit = struct {
        const T = model_admission_domain.AdmitModel;
        const Group = T.Group;
        pub const limit = @min(4, transition.cohort_max);
        pauses: connection_pause.Pauses,
        prep: *model_admission_domain.AdmissionPreparation,
        timing: ?*Faults.AdmissionTiming,
        run: Group.Resumable,
        entry: Entry,
        starting: ?T.Starting = null,
        inputs: [limit]T.Input,
        contexts: [limit]T.Context,
        picks: [limit]ready_set.Pick,
        answers: [limit]Group.Answer,
        admitted: [limit]AttemptAdmission,
        width: usize = 0,
        n: usize = 0,
        fallback: bool = false,
        result: anyerror!usize = 0,

        pub fn begin(slot: *AdmissionUnit, lane: *Lane, admission_kind: ModelAdmissionKind, preparation: *model_admission_domain.AdmissionPreparation, width: usize, start: ?historical_domain.RequestStart, faults: Faults) bool {
            std.debug.assert(width > 0 and width <= limit);
            if (faults.admission_timing) |timing| timing.acquired_ns = Faults.AdmissionTiming.now(lane.host.io);
            slot.* = .{ .prep = preparation, .pauses = undefined, .timing = faults.admission_timing, .run = undefined, .entry = undefined, .inputs = undefined, .contexts = undefined, .picks = undefined, .answers = undefined, .admitted = undefined };
            slot.entry = enter(lane, .admitModelLane, .none) catch |err| {
                slot.result = err;
                return false;
            };
            slot.fallback = !lane.current();
            if (slot.fallback) {
                slot.entry.answering();
                slot.entry.release();
                return false;
            }
            slot.starting = lane.requestStarting(start);
            const members = model_admission_domain.AdmitModel.Input.cohort(lane, admission_kind, null, preparation, if (slot.starting) |*value| value else null, slot.picks[0..width], &slot.inputs, &slot.contexts);
            if (members.len == 0) {
                slot.entry.answering();
                slot.entry.release();
                return false;
            }
            slot.pauses = lane.host.connectionPauses().*;
            T.Input.usePauses(members, &slot.pauses);
            for (slot.picks[0..members.len], 0..) |*pick, i| {
                std.debug.assert(lane.homes(&pick.session));
                for (slot.picks[0..i]) |*previous| std.debug.assert(!std.mem.eql(u8, &pick.session, &previous.session));
                lane.selectSession(pick.session);
            }
            slot.width = members.len;
            slot.run.start(&slot.entry, members, slot.answers[0..members.len], model_admission_domain.AdmitModel.Input.options(members, faults));
            return true;
        }

        pub fn finish(slot: *AdmissionUnit, lane: *Lane, began: bool) void {
            defer if (slot.timing) |timing| {
                timing.released_ns = Faults.AdmissionTiming.now(lane.host.io);
            };
            if (!began) return;
            slot.run.deinit();
            var admissions: ModelAdmissions = .{ .out = slot.admitted[0..] };
            var stale: T.Stale = .{};
            var result: anyerror!usize = 0;
            var deferred = false;
            if (slot.run.outcome) |selected| {
                deferred = model_admission_domain.AdmitModel.Input.oldestDeferred(slot.answers[0..slot.width], selected);
                result = model_admission_domain.AdmitModel.Input.gather(slot.entry.lane, slot.inputs[0..slot.width], slot.answers[0..slot.width], selected, &admissions, &stale);
            } else |err| {
                result = err;
            }
            if (result) |_| {
                if (stale.len != 0 and slot.entry.lane.unit != null) {
                    slot.entry.lane.readAgainOrLeaveOut(.of(slot.inputs[0].kind), stale.sessions[0], "AdmitModel");
                    slot.fallback = deferred;
                } else if (refreshStaleModels(&slot.entry, &stale)) |_| {
                    slot.fallback = deferred or admissions.len == 0;
                } else |err| {
                    result = err;
                }
            } else |_| {}
            slot.result = slot.entry.finish(error{}, result);
            slot.n = admissions.len;
            slot.entry.release();
        }

        pub fn discard(slot: *AdmissionUnit, lane: *Lane) void {
            slot.resolve(lane, true);
            slot.result = 0;
            slot.fallback = false;
        }

        pub fn items(slot: *AdmissionUnit) []AttemptAdmission {
            return slot.admitted[0..slot.n];
        }

        pub fn resolve(slot: *AdmissionUnit, lane: *Lane, lost: bool) void {
            if (!lost and slot.fallback and slot.width != 0 and slot.answers[0].verdict == .deferred) {
                _ = slot.prep.deferPick(&slot.inputs[0], &slot.answers[0], null) catch |err| blk: {
                    slot.result = err;
                    break :blk null;
                };
            } else slot.prep.deinit();
            if (lost) {
                closeStartedRequest(slot.items(), if (slot.starting) |*starting| starting.start else null);
                slot.n = 0;
                slot.result = Queue.lostAnswer(anyerror!usize, slot.result);
            }
            const proven = slot.items();
            for (proven) |*answer| answer.* = watchedFrom(lane, answer.*).?;
            for (slot.picks[0..slot.width]) |*pick| {
                for (proven) |*answer| {
                    if (std.mem.eql(u8, &answer.session, &pick.session)) {
                        lane.authorize(answer.*);
                        break;
                    }
                } else lane.releaseSession(pick.session);
            }
        }
    };

    fn admissionSelect(self: *Store, admission_kind: ModelAdmissionKind, preparation: *model_admission_domain.AdmissionPreparation, width: usize) !union(enum) { done, work: model_admission_domain.AdmitModel.Work } {
        var work: model_admission_domain.AdmitModel.Work = .{ .select = .{} };
        if (preparation.pending()) {
            const owner = preparation.owner();
            if (preparation.kind != admission_kind) {
                work.select.skip = owner;
            } else if (!try self.advanceModelAdmissionReads(preparation)) {
                work.select.target = owner;
            } else {
                if (width == 1) return .done;
                work.select.skip = owner;
            }
        }
        return .{ .work = work };
    }

    fn admitModelsFrom(self: *Store, admission_kind: ModelAdmissionKind, faults: Faults, start: ?historical_domain.RequestStart, preparation: *model_admission_domain.AdmissionPreparation, batch: *ModelAdmissions, first_work: model_admission_domain.AdmitModel.Work, completion: *Queue.Completion) !usize {
        errdefer preparation.deinit();
        if (faults.admission_timing) |timing| timing.requested_ns = Faults.AdmissionTiming.now(self.io);
        var work = first_work;
        while (true) {
            const lane = try self.modelLane(work);
            switch (try self.queue().writeWithCompletion(admitModelsWatched, lane, .{ admission_kind, faults, start, preparation, batch, work }, completion)) {
                .done => |n| {
                    if (n != 0) try self.markTurnServed(lane);
                    if (n != 0 or batch.out.len == 1 or work.select.skip != null or !preparation.pending()) return n;
                    work = .{ .select = .{ .skip = preparation.owner() } };
                },
                .next => |next| {
                    if (work == .freeze and self.queue().groupedForTesting()) try self.settle();
                    work = next;
                },
            }
        }
    }

    fn modelLane(self: *Store, work: model_admission_domain.AdmitModel.Work) error{StoreFenced}!*Lane {
        if (work == .freeze) return self.bindTo(&work.freeze.session);
        if (work.select.target) |target| return self.bindTo(&target);
        return try self.pickTurn(.model);
    }

    pub const TurnRequest = enum { model, bash, core, action, retry };
    pub const TurnOrder = struct { lanes: [store_slice.max_count]u8 = undefined, len: u8 = 0 };

    fn turnLane(self: *Store, request: TurnRequest) *Lane {
        const owned_lanes = self.lanes();
        if (owned_lanes.len == 1) return self.bind();
        const owned: *OutOfLine = @fieldParentPtr("ring", self.changes);
        var has_work: [store_slice.max_count]bool = undefined;
        for (owned_lanes, has_work[0..owned_lanes.len]) |*lane, *work| work.* = lane.eligible(request);
        const index = owned.turns.next(has_work[0..owned_lanes.len]) orelse return self.bind();
        return &owned_lanes[index];
    }

    fn turnOrderHeld(lane: *Lane, request: TurnRequest) error{}!TurnOrder {
        const owned_lanes = lane.host.lanes();
        const owned: *OutOfLine = @fieldParentPtr("ring", lane.host.changes);
        var has_work: [store_slice.max_count]bool = undefined;
        for (owned_lanes, has_work[0..owned_lanes.len]) |*other, *work| work.* = other.eligible(request);
        var order: TurnOrder = .{};
        const indices = owned.turns.order(has_work[0..owned_lanes.len], &order.lanes);
        order.len = @intCast(indices.len);
        return order;
    }

    fn turnServed(self: *Store, lane: *Lane) void {
        const count = self.lanes().len;
        if (count == 1) return;
        const owned: *OutOfLine = @fieldParentPtr("ring", self.changes);
        owned.turns.served(lane.index, @intCast(count));
    }

    fn pickTurn(self: *Store, request: TurnRequest) error{StoreFenced}!*Lane {
        if (self.lanes().len == 1) return self.bind();
        return self.queue().run(pickTurnHeld, self.bind(), .{request});
    }

    fn pickTurnHeld(lane: *Lane, request: TurnRequest) error{}!*Lane {
        return lane.host.turnLane(request);
    }

    fn markTurnServed(self: *Store, lane: *Lane) error{StoreFenced}!void {
        if (self.lanes().len == 1) return;
        return self.queue().runSettled(markTurnServedHeld, lane, .{});
    }

    fn markTurnServedHeld(lane: *Lane) error{}!void {
        lane.host.turnServed(lane);
    }

    pub fn advancePartsPressure(self: *Store, read: *model_admission_domain.PartsPressure.Read) !bool {
        return self.queue().run(advancePartsPressureHeld, self.bindTo(read.owner()), .{read});
    }

    fn advancePartsPressureHeld(lane: *Lane, read: *model_admission_domain.PartsPressure.Read) !bool {
        const entry = try enter(lane, .advancePartsPressure, .none);
        defer entry.release();
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finishSessionRead(Ordinary.none, "Session size read", read.step(&access));
    }

    noinline fn admitModelsWatched(lane: *Lane, admission_kind: ModelAdmissionKind, faults: Faults, start: ?historical_domain.RequestStart, preparation: *model_admission_domain.AdmissionPreparation, batch: *ModelAdmissions, work: model_admission_domain.AdmitModel.Work) !model_admission_domain.AdmitModel.Pass {
        const self = lane.host;
        if (faults.admission_timing) |timing| timing.acquired_ns = Faults.AdmissionTiming.now(self.io);
        defer if (faults.admission_timing) |timing| {
            timing.released_ns = Faults.AdmissionTiming.now(self.io);
        };
        discardAdmissions(batch, start);
        defer for (batch.items()) |*answer| {
            answer.* = watchedFrom(lane, answer.*).?;
        };
        const pass = try admitModelsHeld(lane, admission_kind, faults, start, preparation, batch, work);
        if (pass == .next) return pass;
        if (work.select.skip == null and preparation.pendingReady()) preparation.deinit();
        return pass;
    }

    pub fn stampWatch(lane: *Lane, session: *const change_ring.Id) struct { generation: u64, staged: u64 } {
        return .{ .generation = lane.host.recordedGeneration(), .staged = if (lane.homes(session)) lane.staged else 0 };
    }

    pub fn watchedFrom(lane: *Lane, result: ?AttemptAdmission) ?AttemptAdmission {
        var admission = result orelse return null;
        if (admission.watch) |*watch| {
            const stamp = stampWatch(lane, &watch.session);
            watch.generation = stamp.generation;
            watch.staged = stamp.staged;
        }
        return admission;
    }

    pub fn admitModelPassForTesting(self: *Store, admission_kind: ModelAdmissionKind, preparation: *model_admission_domain.AdmissionPreparation, out: []AttemptAdmission, work: model_admission_domain.AdmitModel.Work) !model_admission_domain.AdmitModel.Pass {
        comptime std.debug.assert(@import("builtin").is_test);
        var batch: ModelAdmissions = .{ .out = out };
        return self.queue().write(admitModelsWatched, try self.modelLane(work), .{ admission_kind, Faults{}, null, preparation, &batch, work });
    }

    fn admitModelsHeld(lane: *Lane, admission_kind: ModelAdmissionKind, faults: Faults, start: ?historical_domain.RequestStart, preparation: *model_admission_domain.AdmissionPreparation, batch: *ModelAdmissions, work: model_admission_domain.AdmitModel.Work) !model_admission_domain.AdmitModel.Pass {
        const entry = try enter(lane, .admitModels, .none);
        defer entry.release();
        var starting = lane.requestStarting(start);
        const outcome = admitPicked(&entry, admission_kind, faults, if (starting) |*value| value else null, preparation, batch, work);
        return entry.finish(error{FloorPreparationRequired}, outcome) catch |err| {
            if (err != error.FloorPreparationRequired) return err;
            try preparation.prepareFloor(preparation.floor_operation);
            preparation.kind = admission_kind;
            return .{ .done = 0 };
        };
    }

    fn admitPicked(entry: *const Entry, admission_kind: ModelAdmissionKind, faults: Faults, starting: ?*model_admission_domain.AdmitModel.Starting, preparation: *model_admission_domain.AdmissionPreparation, batch: *ModelAdmissions, work: model_admission_domain.AdmitModel.Work) !model_admission_domain.AdmitModel.Pass {
        const T = model_admission_domain.AdmitModel;
        if (work == .freeze) {
            const offer = try T.FreezeOffer.run(entry, work.freeze.offered, faults);
            return .{ .next = .{ .select = .{ .target = work.freeze.session, .offer = offer } } };
        }
        const ready = &entry.lane.ready;
        if (work.select.skip != null and batch.out.len > 1 and !entry.lane.current()) try refreshSelection(entry);
        var select = work.select;
        var inputs: [transition.cohort_max]T.Input = undefined;
        var contexts: [inputs.len]T.Context = undefined;
        var picks: [inputs.len]ready_set.Pick = undefined;
        var refreshed = false;
        while (true) {
            const cold = try mustSurvey(entry);
            const width = if (select.target != null or cold) width: {
                const session = select.target orelse try T.survey(entry, admission_kind) orelse return .{ .done = 0 };
                if (select.skip) |owner| if (std.mem.eql(u8, &session, &owner)) return .{ .done = 0 };
                if (select.target == null and !entry.lane.homes(&session)) return .{ .next = .{ .select = .{ .target = session, .skip = select.skip } } };
                inputs[0] = T.input(entry.lane, admission_kind, session, 0, if (select.skip == null) preparation else null, &contexts[0]);
                inputs[0].offer = select.offer;
                inputs[0].starting = starting;
                break :width 1;
            } else model_admission_domain.AdmitModel.Input.cohort(entry.lane, admission_kind, select.skip, preparation, starting, picks[0..@min(batch.out.len, picks.len)], &inputs, &contexts).len;
            if (width == 0) return .{ .done = 0 };
            var stale: T.Stale = .{};
            const pass = try T.admit(entry, inputs[0..width], preparation, faults, batch, &stale);
            try refreshStaleModels(entry, &stale);
            if (stale.damaged_len != 0) {
                if (cold) {
                    try refreshSelection(entry);
                    for (stale.damaged[0..stale.damaged_len]) |session| entry.lane.leaveOut(session);
                }
                if (preparation.pending()) for (stale.damaged[0..stale.damaged_len]) |session| {
                    if (std.mem.eql(u8, &session, &preparation.owner())) {
                        preparation.deinit();
                        break;
                    }
                };
            }
            if (pass == .next or pass.done != 0 or preparation.pending()) return pass;
            if (stale.damaged_len != 0 and entry.lane.current()) {
                select.target = null;
                select.offer = .{};
                continue;
            }
            if (select.target != null or cold) return pass;
            if (refreshed) ready.distrust();
            refreshed = true;
        }
    }

    fn mustSurvey(entry: *const Entry) !bool {
        if (!entry.lane.current() and entry.lane.ready.leavesAnyOut()) try refreshSelection(entry);
        return !entry.lane.current();
    }

    fn refreshSelection(entry: *const Entry) !void {
        var reader = ReadAccess.open(entry);
        defer reader.deinit();
        errdefer entry.lane.ready.distrust();
        var queued = catchUpReady(entry.lane, &reader, false, null);
        defer queued.discard();
        try reader.run();
        entry.lane.destination().settle(&queued, entry.lane.host.servedSet());
    }

    fn refreshStaleModels(entry: *const Entry, stale: *const model_admission_domain.AdmitModel.Stale) !void {
        const ready = &entry.lane.ready;
        if (!ready.trusted() or stale.len == 0) return;
        entry.lane.survey.kept = .none;
        var reader = ReadAccess.open(entry);
        defer reader.deinit();
        errdefer ready.distrust();
        for (stale.sessions[0..stale.len], 0..) |session, i| try entry.lane.destination().refreshModel(&reader, session, stale.stopped.isSet(i), entry.lane.host.servedSet());
    }

    fn refreshStale(entry: *const Entry, session: change_ring.Id) !void {
        const store = entry.lane.host;
        const ready = &entry.lane.ready;
        var access: ReadAccess = .open(entry);
        defer access.deinit();
        var queued = entry.lane.destination().queueStale(&entry.lane.reading, &access, session);
        defer queued.discard();
        store_access.runNamed(&access, .{}, error.TurnReadFailed) catch |err| {
            ready.distrust();
            return err;
        };
        entry.lane.destination().settle(&queued, store.servedSet());
    }

    pub fn admitNextActionAttempt(
        self: *Store,
        capacity: action_domain.Capacity,
        timeout_ms: u64,
        faults: Faults,
    ) !?ActionAttemptAdmission {
        var input: ActionExecutionInput = undefined;
        return self.admitNextBash(capacity, timeout_ms, faults, &input);
    }

    pub fn admitNextBash(self: *Store, capacity: action_domain.Capacity, timeout_ms: u64, faults: Faults, out: *ActionExecutionInput) !?ActionAttemptAdmission {
        const outs = [_]*ActionExecutionInput{out};
        var admissions: BashAdmissions = .{ .outs = &outs };
        try self.admitBash(capacity, timeout_ms, faults, &admissions);
        return admissions.answers[0];
    }

    pub const BashAdmissions = struct {
        pub const Answer = anyerror!?ActionAttemptAdmission;

        outs: []const *ActionExecutionInput,
        testing: if (@import("builtin").is_test) ?struct {
            context: *anyopaque,
            beforePick: ?*const fn (*anyopaque) anyerror!void = null,
            afterRead: ?*const fn (*anyopaque, []const action_domain.AdmitNextBash.Input) anyerror!void = null,
        } else void = if (@import("builtin").is_test) null else {},
        answers: [transition.cohort_max]Answer = undefined,
        chosen: ?ready_set.ActionPick = null,
        routed: ?ready_set.ActionPick = null,

        pub fn answered(admissions: *const BashAdmissions) []const Answer {
            return admissions.answers[0..admissions.outs.len];
        }
    };

    pub fn bashDemand(self: *Store, capacity: action_domain.Capacity, most: usize) usize {
        return self.queue().run(bashDemandHeld, self.bind(), .{ capacity, most }) catch @min(most, 1);
    }

    fn bashDemandHeld(first: *Lane, capacity: action_domain.Capacity, most: usize) error{}!usize {
        var picks: [transition.cohort_max]ready_set.ActionPick = undefined;
        var demand: usize = 0;
        for (first.host.lanes()) |*lane| {
            if (demand == most) break;
            const remaining: usize = most - demand;
            const count: usize = if (!lane.current()) @min(remaining, 1) else lane.ready.oldestBash(capacity, picks[0..@min(remaining, picks.len)]).len;
            demand += count;
        }
        return demand;
    }

    pub fn admitBash(self: *Store, capacity: action_domain.Capacity, timeout_ms: u64, faults: Faults, admissions: *BashAdmissions) !void {
        comptime std.debug.assert(@import("builtin").is_test);
        std.debug.assert(admissions.outs.len != 0 and admissions.outs.len <= transition.cohort_max);
        defer admissions.chosen = null;
        while (true) {
            admissions.routed = null;
            const lane = if (admissions.chosen) |pick| self.bindTo(&pick.session) else try self.pickTurn(.bash);
            try self.queue().write(admitBashWatched, lane, .{ capacity, timeout_ms, faults, admissions });
            const next = admissions.routed orelse {
                for (admissions.answered()) |answer| if ((answer catch null) != null) {
                    try self.markTurnServed(lane);
                    break;
                };
                return;
            };
            admissions.chosen = next;
        }
    }

    pub fn admitBashPassForTesting(self: *Store, capacity: action_domain.Capacity, timeout_ms: u64, faults: Faults, admissions: *BashAdmissions) !void {
        comptime std.debug.assert(@import("builtin").is_test);
        return self.queue().write(admitBashWatched, self.bind(), .{ capacity, timeout_ms, faults, admissions });
    }

    fn admitBashWatched(lane: *Lane, capacity: action_domain.Capacity, timeout_ms: u64, faults: Faults, admissions: *BashAdmissions) !void {
        for (admissions.answers[0..admissions.outs.len]) |*answer| answer.* = null;
        try action_domain.validateTimeout(timeout_ms);
        if (@import("builtin").is_test) if (admissions.testing) |hook| if (hook.beforePick) |before| try before(hook.context);
        const held = admitBashHeld(lane, capacity, timeout_ms, faults, admissions);
        for (admissions.answers[0..admissions.outs.len]) |*answer| {
            const result = answer.* catch continue;
            answer.* = actionWatchedFrom(lane, result);
        }
        return held;
    }

    pub fn actionWatchedFrom(lane: *Lane, result: ?ActionAttemptAdmission) ?ActionAttemptAdmission {
        var admission = result orelse return null;
        const watch = &admission.watch.?;
        const stamp = stampWatch(lane, &watch.session);
        watch.generation = stamp.generation;
        watch.staged = stamp.staged;
        return admission;
    }

    fn admitBashHeld(lane: *Lane, capacity: action_domain.Capacity, timeout_ms: u64, faults: Faults, admissions: *BashAdmissions) !void {
        const entry = try enter(lane, .admitBash, .none);
        defer entry.release();
        return entry.finish(Ordinary.none, admitBashPicked(&entry, capacity, timeout_ms, faults, admissions));
    }

    fn admitBashPicked(entry: *const Entry, capacity: action_domain.Capacity, timeout_ms: u64, faults: Faults, admissions: *BashAdmissions) !void {
        const store = entry.lane.host;
        const ready = &entry.lane.ready;
        const T = action_domain.AdmitNextBash;
        const Group = transition.Plan(T);
        var free: [transition.cohort_max]u8 = undefined;
        var free_len: usize = admissions.outs.len;
        for (free[0..free_len], 0..) |*at, i| at.* = @intCast(i);
        var reread: [transition.cohort_max]change_ring.Id = undefined;
        var reread_len: usize = 0;
        while (free_len != 0) {
            var picks: [transition.cohort_max]ready_set.ActionPick = undefined;
            const cold = try mustSurvey(entry);
            const surveyed = cold or admissions.chosen != null;
            const run = if (admissions.chosen) |pick| chosen_run: {
                picks[0] = pick;
                break :chosen_run picks[0..1];
            } else if (cold) cold_run: {
                const found = try oldestBash(entry, capacity, &picks);
                if (found.len == 1 and !entry.lane.homes(&found[0].session)) {
                    admissions.routed = found[0];
                    return;
                }
                break :cold_run found;
            } else ready.oldestBash(capacity, picks[0..free_len]);
            if (run.len == 0) return;
            var inputs: [transition.cohort_max]T.Input = undefined;
            var answers: [transition.cohort_max]Group.Answer = undefined;
            for (run, free[0..run.len], 0..) |pick, at, i| {
                const offer: action_domain.BashOffer = .{ .out = admissions.outs[at], .timeout_ms = timeout_ms };
                inputs[i] = .{ .id = pick.key, .session = pick.session, .capacity = capacity, .timeout_ms = timeout_ms, .handle = try action_domain.BashOffer.sender(store.io), .workspace = offer.workspace() };
            }
            var options: Group.Options = .{
                .faults = faults,
                .credit = free_len,
                .before_commit = if (faults.attempt_before_commit) error.InjectedAttemptCommitFailure else null,
            };
            if (@import("builtin").is_test) if (admissions.testing) |hook| {
                if (hook.afterRead) |after| options.testing = .{ .context = hook.context, .afterRead = after };
            };
            const selected = try Group.run(entry, inputs[0..run.len], &answers, options);
            var missed: usize = 0;
            var left: usize = 0;
            var failure: ?anyerror = null;
            for (selected.slice()) |i| {
                const at = free[i];
                const selection = entry.lane.resolveBash(inputs[i], answers[i], admissions.outs[at], &admissions.answers[at]) catch |err| {
                    failure = failure orelse err;
                    continue;
                };
                if (selection == .current) continue;
                if (selection == .left) left += 1;
                free[missed] = at;
                missed += 1;
            }
            if (failure) |err| return err;
            if (left != 0 and left == selected.len and !cold and ready.trusted()) {
                admissions.chosen = null;
                continue;
            }
            if (missed == left or surveyed or !ready.trusted()) return;
            for (free[selected.len..free_len]) |at| {
                free[missed] = at;
                missed += 1;
            }
            free_len = missed;
            if (reread_len != 0) {
                var dropped = false;
                for (selected.slice()) |i| {
                    if (answers[i].verdict != .gone or !contains(reread[0..reread_len], &inputs[i].session)) continue;
                    entry.lane.dropDamaged(inputs[i].session, error.CorruptStore, "AdmitBash");
                    dropped = true;
                }
                if (!dropped) ready.distrust();
                continue;
            }
            for (selected.slice()) |i| {
                if (answers[i].verdict != .gone) continue;
                try refreshStale(entry, inputs[i].session);
                if (!ready.trusted()) return;
                reread[reread_len] = inputs[i].session;
                reread_len += 1;
            }
        }
    }

    fn contains(sessions: []const change_ring.Id, wanted: *const change_ring.Id) bool {
        for (sessions) |*session| if (std.mem.eql(u8, session, wanted)) return true;
        return false;
    }

    fn oldestBash(entry: *const Entry, capacity: action_domain.Capacity, into: []ready_set.ActionPick) ![]ready_set.ActionPick {
        var access: ReadAccess = .open(entry);
        defer access.deinit();
        var oldest: action_domain.OldestBash = undefined;
        action_domain.queueOldestBash(&access, capacity, &oldest);
        try access.run();
        into[0] = action_domain.oldestBashPick(&oldest) orelse return into[0..0];
        return into[0..1];
    }

    pub fn admitActionAttempt(self: *Store, selected: ReadyAction, timeout_ms: u64, faults: Faults) !?ActionAttemptAdmission {
        return self.queue().write(admitActionAttemptHeld, self.bindTo(&selected.session), .{ selected, timeout_ms, faults });
    }
    fn admitActionAttemptHeld(lane: *Lane, selected: ReadyAction, timeout_ms: u64, faults: Faults) !?ActionAttemptAdmission {
        const self = lane.host;
        try action_domain.validateTimeout(timeout_ms);
        return lane.selectedAnswer(selected.session, transition.apply(lane, .admitActionAttempt, action_domain.AdmitSelected, .{ .io = self.io, .selected = selected, .timeout_ms = timeout_ms }, faults));
    }
    pub fn readActionExecutionInput(self: *Store, comptime runner: tool_record.Runner, binding: ActionAttemptBinding, out: *ActionExecutionInput) !void {
        return switch (runner) {
            .read_image, .github_pr_watch, .timer => self.queue().run(readLocalExecutionInputHeld, self.bindTo(&binding.session), .{ runner, binding, out }),
            .mcp => self.queue().run(readMcpExecutionInputHeld, self.bindTo(&binding.session), .{ binding, out }),
            .bash, .core, .provider, .app, .imported => @compileError("Bash reads its execution input with its admission (admitNextBash); only other Action runners read it here"),
        };
    }

    fn readMcpExecutionInputHeld(lane: *Lane, binding: ActionAttemptBinding, out: *ActionExecutionInput) !void {
        const entry = try enter(lane, .readMcpExecutionInput, .none);
        defer entry.release();
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finish(Ordinary.action_attempt, action_domain.readMcpExecutionInput(&access, binding, out));
    }

    fn readLocalExecutionInputHeld(lane: *Lane, runner: tool_record.Runner, binding: ActionAttemptBinding, out: *ActionExecutionInput) !void {
        const entry = try enter(lane, .readLocalExecutionInput, .none);
        defer entry.release();
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finish(Ordinary.action_attempt, switch (runner) {
            inline .read_image, .github_pr_watch, .timer => |local_runner| action_domain.readLocalExecutionInput(&access, local_runner, binding, out),
            else => unreachable,
        });
    }

    pub fn revokeActionSender(self: *Store, binding: ActionAttemptBinding) !void {
        return self.queue().write(revokeActionSenderHeld, self.bindTo(&binding.session), .{binding});
    }

    fn revokeActionSenderHeld(lane: *Lane, binding: ActionAttemptBinding) !void {
        return transition.apply(lane, .revokeActionSender, action_domain.RevokeSender, .{ .binding = binding }, .{});
    }

    pub fn actionSupersededByStop(self: *Store, binding: ActionAttemptBinding) !?SupersedingControl {
        return self.queue().run(actionSupersededByStopHeld, self.bindTo(&binding.session), .{binding});
    }

    fn actionSupersededByStopHeld(lane: *Lane, binding: ActionAttemptBinding) !?SupersedingControl {
        const entry = try enter(lane, .actionSupersededByStop, .none);
        defer entry.release();
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finish(Ordinary.none, action_domain.actionSupersededByStop(&access, binding));
    }

    pub fn independentHome(self: *Store, session: *const change_ring.Id) bool {
        return self.bindTo(session).unit != null;
    }

    pub fn withActionDispatchHandoff(
        self: *Store,
        binding: ActionAttemptBinding,
        context: anytype,
        comptime handoff: anytype,
    ) !void {
        _ = try self.queue().callHeld(withActionDispatchHandoffHeld, self.bindTo(&binding.session), .{ binding, null, null });
        defer self.queue().release();
        try handoff(context);
    }

    pub fn withActionLaunchHandoff(self: *Store, binding: ActionAttemptBinding, ticket: ?Ticket, admission: ?attempt.MessageCutoff, context: anytype, comptime handoff: anytype) !void {
        return self.withActionStart(binding, ticket, admission, false, context, handoff);
    }

    pub fn withActionStart(self: *Store, binding: ActionAttemptBinding, ticket: ?Ticket, admission: ?attempt.MessageCutoff, channel: bool, context: anytype, comptime handoff: anytype) !void {
        const lane = self.bindTo(&binding.session);
        if (lane.unit != null) {
            const watch = admission orelse return error.MissingLaunchAuthority;
            const event: Launch.Event = if (channel) .open else .submit;
            const launch = try lane.lockLaunch(binding, ticket orelse return error.MissingLaunchAuthority, event);
            defer lane.inbox.mutex.unlock(self.io);
            if (watch.cutoff != launch.watch.cutoff or !std.mem.eql(u8, &watch.session, &binding.session)) return error.MissingLaunchAuthority;
            try handoff(context, watch);
            lane.handedOff(launch, event);
            return;
        }
        const watch = try self.queue().callHeld(withActionDispatchHandoffHeld, lane, .{ binding, ticket, admission });
        defer self.queue().release();
        try handoff(context, watch);
    }

    pub fn dispatchChannel(self: *Store, binding: ActionAttemptBinding, context: anytype, comptime send: anytype) !void {
        const lane = self.bindTo(&binding.session);
        const launch = try lane.lockLaunch(binding, null, .write);
        defer lane.inbox.mutex.unlock(self.io);
        if (try send(context)) lane.handedOff(launch, .write);
    }

    fn withActionDispatchHandoffHeld(lane: *Lane, binding: ActionAttemptBinding, ticket: ?Ticket, watch: ?attempt.MessageCutoff) !attempt.MessageCutoff {
        const entry = try enter(lane, .withActionDispatchHandoff, .none);
        defer entry.release();
        if (watch) |known| {
            entry.answering();
            try handoffDurable(lane, ticket, .action_handoff);
            if (lane.watchHolds(known, &.{ .control, .message })) return known;
        }
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        const stamp = stampWatch(lane, &binding.session);
        var facts = try entry.finish(Ordinary.action_dispatch, action_domain.validateActionDispatch(&access, binding, stamp.generation));
        facts.staged = stamp.staged;
        try handoffDurable(lane, ticket, .action_handoff);
        return facts;
    }

    pub fn recordedGeneration(self: *Store) u64 {
        const changes = self.lockChanges();
        defer self.unlockChanges();
        return changes.newest;
    }

    pub fn sessionMessaged(self: *Store, session: *const change_ring.Id, since: u64, through: u64, staged_after: u64) bool {
        const changes = self.lockChanges();
        defer self.unlockChanges();
        return changes.mayHave(session, since, through, .message, null, staged_after);
    }

    pub fn messageAfterActionLaunch(self: *Store, binding: ActionAttemptBinding, cutoff: u64) !bool {
        return self.queue().run(messageAfterActionLaunchHeld, self.bindTo(&binding.session), .{ binding, cutoff });
    }

    fn messageAfterActionLaunchHeld(lane: *Lane, binding: ActionAttemptBinding, cutoff: u64) !bool {
        const entry = try enter(lane, .messageAfterActionLaunch, .none);
        defer entry.release();
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finish(Ordinary.none, action_domain.messageAfterLaunch(&access, binding, cutoff));
    }

    pub const ActionValue = union(enum) {
        text: []const u8,
        parts: @import("../InputCapture.zig").Loan,

        pub fn save(value: ActionValue, saving: *content_parts.Saving) !void {
            saving.* = try .init(switch (value) {
                .text => |text| .{ .text = .{ .slice = text } },
                .parts => |captured| .{ .captured = captured },
            });
            if (saving.reference == .bytes and saving.reference.bytes.length == 0) return error.InvalidActionResult;
        }
    };

    pub const ImportedResult = union(import_result.Outcome) {
        succeeded: ActionValue,
        failed: ActionValue,
        lost,
    };

    pub const AttemptResult = struct {
        evidence: ?@import("../diagnostic.zig").Evidence = null,
        value: ActionValue,
        agents_md: []const agents_md_domain.Candidate = &.{},
        claimant: ?*const [app_call_domain.handle_bytes]u8 = null,
    };

    pub fn settleActionAttempt(self: *Store, binding: ActionAttemptBinding, code: ActionResolutionCode, result: []const u8, faults: Faults) !ActionSettlement {
        return self.settleActionAttemptResult(binding, code, .{ .value = .{ .text = result } }, faults);
    }

    pub fn settleActionAttemptParts(self: *Store, binding: ActionAttemptBinding, code: ActionResolutionCode, result: @import("../InputCapture.zig").Loan, faults: Faults) !ActionSettlement {
        return self.settleActionAttemptResult(binding, code, .{ .value = .{ .parts = result } }, faults);
    }

    pub fn settleActionAttemptResult(self: *Store, binding: ActionAttemptBinding, code: ActionResolutionCode, result: AttemptResult, faults: Faults) !ActionSettlement {
        return self.queue().write(settleActionAttemptHeld, self.bindTo(&binding.session), .{ binding, code, result, faults });
    }

    fn settleActionAttemptHeld(lane: *Lane, binding: ActionAttemptBinding, code: ActionResolutionCode, result: AttemptResult, faults: Faults) !ActionSettlement {
        const self = lane.host;
        comptime std.debug.assert(@sizeOf(content_parts.Saving) <= scratch_bytes and @alignOf(content_parts.Saving) <= scratch_align);
        const saving: *content_parts.Saving = @ptrCast(@alignCast(lane.scratch(.action)));
        defer lane.releaseScratch();
        var stopped: content_parts.Saving = undefined;
        var captures: agents_md_domain.Saving = undefined;
        const item: ActionSettleItem = .{ .binding = binding, .code = code, .result = result, .faults = faults };
        return transition.apply(lane, .settleActionAttempt, action_domain.SettleAttempt, try self.prepareActionSettlement(item, saving, &stopped, &captures), faults);
    }

    pub const ActionSettleItem = struct {
        reached: ?*agents_md_domain.Reached = null,
        binding: ActionAttemptBinding,
        code: ActionResolutionCode,
        result: AttemptResult,
        faults: Faults,
    };

    pub fn prepareActionSettlement(self: *Store, item: ActionSettleItem, saving: *content_parts.Saving, stopped: *content_parts.Saving, captures: *agents_md_domain.Saving) !action_domain.SettleAttempt.Input {
        try item.result.value.save(saving);
        captures.* = .{ .candidates = item.result.agents_md };
        return .{
            .binding = item.binding,
            .code = item.code,
            .evidence = item.result.evidence,
            .result = switch (item.result.value) {
                .text => |text| text,
                .parts => &.{},
            },
            .saving = saving,
            .stopped = stopped,
            .captures = captures,
            .io = self.io,
            .claimant = item.result.claimant,
        };
    }

    pub const ActionUnit = struct {
        const Settle = action_domain.SettleAttempt;
        run: transition.Run(Settle),
        t: Settle,
        saving: content_parts.Saving,
        stopped: content_parts.Saving,
        captures: agents_md_domain.Saving,
        pub fn init(slot: *ActionUnit, self: *Store, item: ActionSettleItem) !void {
            slot.t = .{ .unshown_bytes = 0, .reached = item.reached, .input = try self.prepareActionSettlement(item, &slot.saving, &slot.stopped, &slot.captures) };
        }
    };

    pub fn handActionToServer(self: *Store, binding: ActionAttemptBinding, handle: action_task_domain.Handle, faults: Faults) !void {
        if (!action_task_domain.validHandle(handle)) return error.InvalidActionTask;
        return self.queue().write(handActionToServerHeld, self.bindTo(&binding.session), .{ binding, handle, faults });
    }

    fn handActionToServerHeld(lane: *Lane, binding: ActionAttemptBinding, handle: action_task_domain.Handle, faults: Faults) !void {
        return transition.apply(lane, .handActionToServer, action_task_domain.HandToServer, .{ .binding = binding, .handle = handle }, faults);
    }

    pub fn beginHistoryImport(self: *Store, session: []const u8, source: history_import_domain.Source, transcript_version: u32, faults: Faults) !history_import_domain.BeginAnswer {
        if (!source.valid() or transcript_version == 0) return error.InvalidHistoryImport;
        return self.queue().write(beginHistoryImportHeld, self.bindToRef(session), .{ session, source, transcript_version, faults });
    }

    fn beginHistoryImportHeld(lane: *Lane, session: []const u8, source: history_import_domain.Source, transcript_version: u32, faults: Faults) !history_import_domain.BeginAnswer {
        return transition.apply(lane, .beginHistoryImport, history_import_domain.Begin, .{ .session = session, .source = source, .transcript_version = transcript_version }, faults);
    }

    pub fn sealHistoryImport(self: *Store, import_id: u64, items: u64, faults: Faults) !history_import_domain.SealAnswer {
        return self.routeScan(sealHistoryImportHeld, .{ import_id, items, faults });
    }

    fn sealHistoryImportHeld(lane: *Lane, import_id: u64, items: u64, faults: Faults) !transition.Routed(history_import_domain.SealAnswer) {
        const entry = try enter(lane, .sealHistoryImport, .fromControl(faults.control_trace));
        defer entry.release();
        const found = entry.lookup(history_import_domain.SealFacts, import_id);
        const facts = try entry.finishSessionRead(Ordinary.none, "history import seal", found) orelse return .{ .done = .import_not_found };
        if (!lane.homes(&facts.session.ref)) return .{ .routed = facts.session.ref };
        var seal: history_import_domain.Seal = .{ .input = .{ .import_id = import_id, .items = items, .facts = facts } };
        return .{ .done = try entry.finishRequest(history_import_domain.Seal.Ordinary, faults, "history import seal", transition.run(&entry, history_import_domain.Seal, &seal, faults)) };
    }

    pub fn openImportedOperation(self: *Store, session: []const u8, step: history_import_domain.Step, tool_set_id: u64, faults: Faults) !import_open.Answer {
        return self.queue().write(openImportedOperationHeld, self.bindToRef(session), .{ session, step, tool_set_id, faults });
    }

    fn openImportedOperationHeld(lane: *Lane, session: []const u8, step: history_import_domain.Step, tool_set_id: u64, faults: Faults) !import_open.Answer {
        defer lane.releaseScratch();
        return transition.apply(lane, .openImportedOperation, import_open.OpenImported, .{ .served = lane.host.servedSet(), .lists = lane.reportScratch(model_admission_domain.ImportLists), .session = session, .step = &step, .tool_set_id = tool_set_id }, faults);
    }

    pub fn openImportedHead(self: *Store, session: []const u8, step: history_import_domain.Step, tool_set_id: u64, first_kept: u64, faults: Faults) !import_open.Answer {
        return self.queue().write(openImportedHeadHeld, self.bindToRef(session), .{ session, step, tool_set_id, first_kept, faults });
    }

    fn openImportedHeadHeld(lane: *Lane, session: []const u8, step: history_import_domain.Step, tool_set_id: u64, first_kept: u64, faults: Faults) !import_open.Answer {
        defer lane.releaseScratch();
        return transition.apply(lane, .openImportedHead, import_open.OpenImported, .{ .served = lane.host.servedSet(), .lists = lane.reportScratch(model_admission_domain.ImportLists), .session = session, .step = &step, .tool_set_id = tool_set_id, .head = .{ .first_kept = first_kept } }, faults);
    }

    pub fn resolveImportedCall(self: *Store, session: []const u8, step: history_import_domain.Step, call_id: []const u8, recorded: ImportedResult, faults: Faults) !import_result.Answer {
        return self.queue().write(resolveImportedCallHeld, self.bindToRef(session), .{ session, step, call_id, recorded, faults });
    }

    fn resolveImportedCallHeld(lane: *Lane, session: []const u8, step: history_import_domain.Step, call_id: []const u8, recorded: ImportedResult, faults: Faults) !import_result.Answer {
        const self = lane.host;
        const saving: *content_parts.Saving = @ptrCast(@alignCast(lane.scratch(.action)));
        defer lane.releaseScratch();
        switch (recorded) {
            .succeeded, .failed => |value| try value.save(saving),
            .lost => {},
        }
        return transition.apply(lane, .resolveImportedCall, import_result.ResolveImported, .{ .session = session, .step = &step, .call_id = call_id, .outcome = recorded, .saving = saving, .io = self.io }, faults);
    }

    pub fn configureImported(self: *Store, command: *const content_custody.ConfigureCommand, step: history_import_domain.Step, faults: Faults) error{OutOfMemory}!ConfigureReply {
        return configureCommand(self, .direct, command, null, null, null, std.heap.c_allocator, null, null, &step, faults);
    }

    pub fn appendImportedMessage(self: *Store, command: *const content_custody.MessageCommand, loan: ?@import("../InputCapture.zig").Loan, step: history_import_domain.Step, faults: Faults) !MessageReply {
        var saving: ?content_parts.Saving = null;
        if (loan) |captured| saving = try content_parts.Saving.init(.{ .captured = captured });
        return self.queue().write(appendImportedMessageHeld, self.bindTo(command.session.bytes[0..session_id.bytes]), .{ command, if (saving) |*value| value else null, step, faults });
    }

    fn appendImportedMessageHeld(lane: *Lane, command: *const content_custody.MessageCommand, saving: ?*content_parts.Saving, step: history_import_domain.Step, faults: Faults) MessageReply {
        const self = lane.host;
        var reply: MessageReply = undefined;
        transition.apply(lane, .appendImportedMessage, command_domain.SubmitMessage, .{
            .io = self.io,
            .served = self.servedSet(),
            .tools = self.hostTools(),
            .command = command,
            .committed = null,
            .initial_skills = null,
            .captured = null,
            .parts_saving = saving,
            .reply = &reply,
            .receipt = null,
            .import_step = &step,
        }, faults) catch |err| {
            reply = commandFailure(MessageReply, err);
        };
        return reply;
    }

    pub fn readServerTasks(self: *Store, after: u64, out: []action_task_domain.Open) !usize {
        return self.queue().run(readServerTasksAcross, self.bind(), .{ after, out });
    }

    fn readServerTasksAcross(first: *Lane, after: u64, out: []action_task_domain.Open) !usize {
        std.debug.assert(out.len > 0 and out.len <= action_task_domain.max_server_page);
        var scratch: [action_task_domain.max_server_page]action_task_domain.Open = undefined;
        const page = scratch[0..out.len];
        var cursor = after;
        var kept: usize = 0;
        while (true) {
            var bound: u64 = std.math.maxInt(u64);
            var any_full = false;
            for (first.host.lanes()) |*lane| {
                const count = try readServerTasksHeld(lane, cursor, page);
                if (count == out.len) {
                    any_full = true;
                    bound = @min(bound, page[count - 1].binding.action_id);
                }
                for (page[0..count]) |row| {
                    if (lane.homes(&row.binding.session)) kept = action_task_domain.keepSmallest(out, kept, row);
                }
            }
            kept = action_task_domain.throughBound(out[0..kept], bound);
            if (kept == out.len or !any_full) return kept;
            cursor = bound;
        }
    }

    fn readServerTasksHeld(lane: *Lane, after: u64, out: []action_task_domain.Open) !usize {
        const entry = try enter(lane, .readServerTasks, .none);
        defer entry.release();
        var access: EdgeReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finish(Ordinary.none, action_task_domain.readOpen(&access, after, out));
    }

    pub fn appCallWaits(self: *const Store) u64 {
        return self.identities().app_call_waits.load(.acquire);
    }

    pub fn noteAppCallWaits(self: *const Store) void {
        _ = self.identities().app_call_waits.fetchAdd(1, .release);
    }

    pub fn nextAppCallDue(self: *Store) !?u64 {
        return self.queue().run(nextAppCallDueAcross, self.bind(), .{});
    }

    fn nextAppCallDueAcross(first: *Lane) !?u64 {
        var due: ?u64 = null;
        for (first.host.lanes()) |*lane| {
            if (try nextAppCallDueHeld(lane)) |next| due = if (due) |earliest| @min(earliest, next) else next;
        }
        return due;
    }

    fn nextAppCallDueHeld(lane: *Lane) !?u64 {
        const entry = try enter(lane, .nextAppCallDue, .none);
        defer entry.release();
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finish(Ordinary.none, app_call_steps.nextDue(&access));
    }

    pub fn heldAppCall(self: *Store, handle: *const [app_call_domain.handle_bytes]u8) !?app_call_steps.Claimed {
        return self.queue().run(heldAppCallAcross, self.bind(), .{handle});
    }

    fn heldAppCallAcross(first: *Lane, handle: *const [app_call_domain.handle_bytes]u8) !?app_call_steps.Claimed {
        for (first.host.lanes()) |*lane| {
            const claim = (try heldAppCallHeld(lane, handle)) orelse continue;
            if (lane.homes(&claim.binding.session)) return claim;
        }
        return null;
    }

    fn heldAppCallHeld(lane: *Lane, handle: *const [app_call_domain.handle_bytes]u8) !?app_call_steps.Claimed {
        const entry = try enter(lane, .heldAppCall, .none);
        defer entry.release();
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finishSessionRead(Ordinary.none, "app call lookup", app_call_steps.heldBy(&access, handle));
    }

    fn ScanAnswer(comptime held: anytype) type {
        return @FieldType(@typeInfo(@typeInfo(@TypeOf(held)).@"fn".return_type.?).error_union.payload, "done");
    }

    pub fn routeScan(self: *Store, comptime held: anytype, args: anytype) !ScanAnswer(held) {
        var lane = self.bind();
        while (true) switch (try self.queue().write(held, lane, args)) {
            .done => |answer| return answer,
            .routed => |session| {
                const home = self.bindTo(&session);
                if (home == lane) return error.SessionOutsideLane;
                lane = home;
            },
        };
    }

    pub fn expireAppCall(self: *Store, now_ms: u64, faults: Faults) !bool {
        return self.routeScan(expireAppCallHeld, .{ now_ms, faults });
    }

    fn expireAppCallHeld(lane: *Lane, now_ms: u64, faults: Faults) !transition.Routed(bool) {
        return transition.apply(lane, .expireAppCall, app_call_steps.ExpireOne, .{ .now_ms = now_ms }, faults);
    }

    pub fn dispatchWork(self: *Store, paused: bool, capacity: action_domain.Capacity) !DispatchWork {
        return self.queue().runSettled(surveyLanesHeld, self.bind(), .{ paused, capacity });
    }

    fn surveyLanesHeld(lane: *Lane, paused: bool, capacity: action_domain.Capacity) !DispatchWork {
        var work = DispatchWork{ .core = false, .mcp = false, .bash = false, .message = false, .tool_continuation = false, .retry = false, .retry_waiting = false };
        for (lane.host.lanes()) |*each| work = work.merge(try dispatchWorkHeld(each, paused, capacity));
        return work;
    }

    pub fn dispatchWorkHeld(lane: *Lane, paused: bool, capacity: action_domain.Capacity) !DispatchWork {
        const self = lane.host;
        defer lane.ready.arrive();
        const survey = lane.survey;
        const asked: @FieldType(Survey, "asked") = if (paused) .paused else .running;
        lane.survey.kept = .none;
        lane.survey.asked = asked;
        lane.survey.capacity = capacity;
        if (survey.answers(asked, capacity, self.isFenced())) |work| return work;
        const entry = try enter(lane, .dispatchWork, .none);
        defer entry.release();
        var access: store_access.Access(.survey, error{}) = .open(&entry);
        defer access.deinit();
        const ready = &lane.ready;
        var queued = catchUpReady(lane, &access, false, null);
        defer queued.discard();
        var oracle: readiness_domain.Oracle = .{};
        defer if (@import("builtin").is_test) oracle.deinit();
        if (@import("builtin").is_test) if (self.testing_oracles) {
            oracle.queue(&access, self.servedSet(), paused, capacity, lane.home());
            oracle.queueChecks(&access, &queued);
        };
        const work = entry.finish(Ordinary.none, concludeSurvey(lane, &access, &queued, &oracle, paused, capacity)) catch |err| {
            ready.distrust();
            return err;
        };
        if (@import("builtin").is_test) if (self.testing_oracles and ready.matchesSurvey())
            oracle.expectWork(ready, work, connection_pause.Gate.of(self.servedSet(), self.connectionPauses()), capacity) catch |err| {
                oracle.report(ready, connection_pause.Gate.of(self.servedSet(), self.connectionPauses()), capacity);
                std.debug.panic("ready set disagrees with the survey: {s}", .{@errorName(err)});
            };
        return work;
    }

    fn concludeSurvey(lane: *Lane, access: anytype, queued: *readiness_domain.Ready.Queued, oracle: *const readiness_domain.Oracle, paused: bool, capacity: action_domain.Capacity) !DispatchWork {
        const self = lane.host;
        try store_access.runAs(access, error.TurnReadFailed);
        if (@import("builtin").is_test) if (self.testing_oracles)
            oracle.expectConsistent(queued) catch |err| std.debug.panic("the idle statements disagree with the ready set's facts: {s}", .{@errorName(err)});
        lane.destination().settle(queued, self.servedSet());
        return model_admission_domain.dispatchWork(readyKept(lane, paused, capacity));
    }

    fn readyKept(lane: *Lane, paused: bool, capacity: action_domain.Capacity) model_admission_domain.Kept {
        const self = lane.host;
        const ready = &lane.ready;
        if (!ready.trusted()) return .unknown;
        return ready.answers(connection_pause.Gate.of(self.servedSet(), self.connectionPauses()), paused, capacity).kept();
    }

    fn catchUpReady(lane: *Lane, reader: anytype, touching: bool, committed: ?*const rsql.HeadsRead) readiness_domain.Ready.Queued {
        const self = lane.host;
        const changes = self.lockChanges();
        defer self.unlockChanges();
        const targets: readiness_domain.Ready.Targets = .of(&.{lane.recorded});
        return lane.destination().catchUp(&lane.reading, reader, self.servedSet(), changes, if (touching) &lane.shard.touched else null, if (lane.ready.held) lane.outbox.pending() else null, committed, targets);
    }

    pub fn nextCoreWork(self: *Store, capacity: action_domain.Capacity) !?CoreWork {
        comptime std.debug.assert(@import("builtin").is_test);
        const order = try self.queue().run(turnOrderHeld, self.bind(), .{TurnRequest.core});
        for (order.lanes[0..order.len]) |index| {
            const lane = &self.lanes()[index];
            if (try self.queue().run(nextCoreWorkHeld, lane, .{capacity})) |work| {
                try self.markTurnServed(lane);
                return work;
            }
        }
        return null;
    }

    fn nextCoreWorkHeld(lane: *Lane, capacity: action_domain.Capacity) !?CoreWork {
        const entry = try enter(lane, .nextCoreWork, .none);
        defer entry.release();
        return entry.finish(Ordinary.none, readPicked(&entry, capacity, .core));
    }

    fn readPicked(entry: *const Entry, capacity: action_domain.Capacity, comptime runner: tool_record.Runner) !PickWork(runner).Result {
        const Query = PickWork(runner);
        while (true) {
            var storage: Query.Scratch = .{};
            var query: Query = .{ .lane = entry.lane, .capacity = capacity, .scratch = &storage };
            if (try query.orLeftOut(transition.run(entry, Query, &query, .{}))) |result| return result;
        }
    }

    pub fn sendAgentMessage(self: *Store, binding: ActionAttemptBinding, target: []const u8, faults: Faults) !command_domain.SendResult {
        if (!@import("builtin").is_test) @compileError("use postAgentMessage with the decoded text");
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();
        const work = try self.nextCoreWork(.fromFree(1, true)) orelse return error.StaleActionAttemptBinding;
        if (work != .action or work.action.binding.action_id != binding.action_id) return error.StaleActionAttemptBinding;
        const decoded = try self.decodeAgentMessage(arena.allocator(), work.action.session.slice(), work.action.arguments);
        return self.postAgentMessage(binding, target, decoded.text, faults);
    }

    pub fn postAgentMessage(self: *Store, binding: ActionAttemptBinding, target: []const u8, text: []const u8, faults: Faults) !command_domain.SendResult {
        const birth = try self.targetBirth(target);
        const lane = self.bindTo(&binding.session);
        if (try self.mail.send(lane, .{ .binding = binding, .target = target, .birth = birth, .message = text }, faults)) |result| return result;
        return self.queue().write(sendAgentMessageHeld, lane, .{ binding, target, birth, text, faults });
    }

    pub fn targetBirth(self: *Store, target: []const u8) !?u64 {
        if (!session_id.valid(target)) return null;
        {
            var job: LaneRead = .{ .query = .{ .birth = .{ .target = target } } };
            if (try self.bindToRef(target).post(&job.loan, target, .direct)) return if (job.query.birth.answer) |found| found.birth_id else null;
        }
        return self.queue().run(targetBirthHeld, self.bindToRef(target), .{target});
    }

    fn targetBirthHeld(lane: *Lane, target: []const u8) !?u64 {
        const entry = try enter(lane, .targetBirth, .none);
        defer entry.release();
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finish(Ordinary.none, command_domain.targetBirth(&access, target));
    }

    fn sendAgentMessageHeld(lane: *Lane, binding: ActionAttemptBinding, target: []const u8, birth: ?u64, text: []const u8, faults: Faults) !command_domain.SendResult {
        return transition.apply(lane, .sendAgentMessage, command_domain.SendAgentMessage, .{ .binding = binding, .target = target, .birth = birth, .message = text }, faults);
    }

    pub fn startAgent(self: *Store, binding: ActionAttemptBinding, caller: []const u8, task: []const u8, attached: bool, configuration: *content_custody.Configuration, committed: ?MessageCommitted, faults: Faults) !AgentStart {
        return self.startAgentWithInitialSkills(binding, caller, task, attached, configuration, committed, null, null, faults);
    }

    pub fn startAgentWithInitialSkills(self: *Store, binding: ActionAttemptBinding, caller: []const u8, task: []const u8, attached: bool, configuration: *content_custody.Configuration, committed: ?MessageCommitted, initial_skills: ?*const skills_domain.Initial, captured: ?*const skills_domain.MessageCapture, faults: Faults) !AgentStart {
        return self.startAgentWithChoice(binding, caller, task, attached, configuration, committed, initial_skills, captured, null, faults);
    }

    pub const ModelConnectionChoice = command_domain.ModelConnectionChoice;

    pub fn modelConnectionChoice(self: *Store, parent: []const u8, model: []const u8) !?@import("../connection.zig").Name {
        {
            var job: LaneRead = .{ .query = .{ .choice = .{ .session = parent, .model = model } } };
            if (try self.bindToRef(parent).post(&job.loan, parent, .direct)) return if (job.query.choice.answer) |found| found.provider else null;
        }
        return self.queue().run(modelConnectionChoiceHeld, self.bindToRef(parent), .{ parent, model });
    }

    fn modelConnectionChoiceHeld(lane: *Lane, parent: []const u8, model: []const u8) !?@import("../connection.zig").Name {
        const entry = try enter(lane, .modelConnectionChoice, .none);
        defer entry.release();
        var access: Access(.read, error{}) = .open(&entry);
        defer access.deinit();
        var result: command_domain.model_connection_choice.Result = null;
        access.read(command_domain.model_connection_choice, .{ .session = parent, .model = model }, &result);
        try entry.finish(Ordinary.none, access.run());
        return if (result) |row| row.provider else null;
    }

    pub fn startAgentWithChoice(self: *Store, binding: ActionAttemptBinding, caller: []const u8, task: []const u8, attached: bool, configuration: *content_custody.Configuration, committed: ?MessageCommitted, initial_skills: ?*const skills_domain.Initial, captured: ?*const skills_domain.MessageCapture, choice: ?ModelConnectionChoice, faults: Faults) !AgentStart {
        var result_buffer: [tool_record.HostToolSet.max_refusal_message_bytes]u8 = undefined;
        return (try self.mail.start_agent(self, .{
            .io = self.io,
            .served = undefined,
            .tools = undefined,
            .binding = binding,
            .caller = caller,
            .task = task,
            .attached = attached,
            .configuration = configuration,
            .committed = committed,
            .initial_skills = initial_skills,
            .captured = captured,
            .choice = choice,
            .result_buffer = &result_buffer,
        }, faults)).?;
    }

    pub fn findTools(self: *Store, binding: ActionAttemptBinding, arena: std.mem.Allocator, words: *const @import("../find_tools_words.zig").FindTools, refusal: ?[]const u8, faults: Faults) !bool {
        return self.queue().write(findToolsHeld, self.bindTo(&binding.session), .{ binding, arena, words, refusal, faults });
    }

    fn findToolsHeld(lane: *Lane, binding: ActionAttemptBinding, arena: std.mem.Allocator, words: *const @import("../find_tools_words.zig").FindTools, refusal: ?[]const u8, faults: Faults) !bool {
        return transition.apply(lane, .findTools, @import("domain/find_tools.zig").FindTools, .{ .binding = binding, .arena = arena, .words = words, .refusal = refusal }, faults);
    }

    pub fn settleSkillTool(self: *Store, binding: ActionAttemptBinding, allocator: std.mem.Allocator, captured: *const skills_domain.Capture, faults: Faults) !bool {
        return self.queue().write(settleSkillToolHeld, self.bindTo(&binding.session), .{ binding, allocator, captured, faults });
    }

    fn settleSkillToolHeld(lane: *Lane, binding: ActionAttemptBinding, allocator: std.mem.Allocator, captured: *const skills_domain.Capture, faults: Faults) !bool {
        return transition.apply(lane, .settleSkillTool, skills_domain.SettleTool, .{ .binding = binding, .allocator = allocator, .captured = captured }, faults);
    }

    pub fn stopAction(self: *Store, source: ActionAttemptBinding, target: u64, faults: Faults) !@import("domain/action_stop.zig").Outcome {
        const result = try self.queue().write(stopActionHeld, self.bindTo(&source.session), .{ @as(@import("domain/action_stop.zig").Source, .{ .model = .{ .binding = source, .target = target } }), faults });
        return result.model;
    }

    pub fn requestActionStop(self: *Store, request: *const @import("../command_input.zig").ActionStopCommand, faults: Faults) @import("domain/action_stop.zig").Reply {
        const result = self.queue().write(stopActionHeld, self.bindTo(request.session.bytes[0..session_id.bytes]), .{ @as(@import("domain/action_stop.zig").Source, .{ .command = request }), faults }) catch |err| return commandFailure(@import("domain/action_stop.zig").Reply, err);
        return result.command;
    }

    fn stopActionHeld(lane: *Lane, source: @import("domain/action_stop.zig").Source, faults: Faults) !@import("domain/action_stop.zig").Stop.Result {
        defer lane.releaseScratch();
        const Stop = @import("domain/action_stop.zig").Stop;
        const result = try transition.apply(lane, .stopAction, Stop, .{ .source = source, .scratch = lane.reportScratch(Stop.Scratch) }, faults);
        const selected = switch (result) {
            .model => |outcome| outcome == .selected or outcome == .pending,
            .command => |reply| reply == .accepted,
        };
        if (selected) announce(lane, .control);
        return result;
    }

    pub fn failCoreCall(self: *Store, binding: ActionAttemptBinding, result: []const u8, faults: Faults) !bool {
        return self.queue().write(resolveCoreCallHeld, self.bindTo(&binding.session), .{ binding, ActionResolutionCode.failed, result, faults });
    }

    pub fn succeedCoreCall(self: *Store, binding: ActionAttemptBinding, result: []const u8, faults: Faults) !bool {
        return self.queue().write(resolveCoreCallHeld, self.bindTo(&binding.session), .{ binding, ActionResolutionCode.succeeded, result, faults });
    }

    fn resolveCoreCallHeld(lane: *Lane, binding: ActionAttemptBinding, code: ActionResolutionCode, result: []const u8, faults: Faults) !bool {
        return transition.apply(lane, .resolveCoreCall, command_domain.ResolveCoreCall, .{ .binding = binding, .code = code, .result = result }, faults);
    }

    pub fn nextAction(self: *Store, comptime runner: tool_record.Runner, capacity: action_domain.Capacity) !?ReadyAction {
        if (runner != .bash and runner != .mcp and runner != .read_image and runner != .github_pr_watch and runner != .timer) @compileError("only Action runners can select Actions");
        const request: TurnRequest = if (runner == .bash) .bash else .action;
        const order = try self.queue().run(turnOrderHeld, self.bind(), .{request});
        for (order.lanes[0..order.len]) |index| {
            const lane = &self.lanes()[index];
            if (try self.queue().run(nextActionHeld, lane, .{ runner, capacity })) |selected| {
                try self.markTurnServed(lane);
                return selected;
            }
        }
        return null;
    }
    fn nextActionHeld(lane: *Lane, runner: tool_record.Runner, capacity: action_domain.Capacity) !?ReadyAction {
        const entry = try enter(lane, .nextAction, .none);
        defer entry.release();
        return entry.finish(Ordinary.none, switch (runner) {
            inline .bash, .mcp, .read_image, .github_pr_watch, .timer => |action_runner| readPicked(&entry, capacity, action_runner),
            .core, .provider, .app, .imported => unreachable,
        });
    }
    pub fn resolveAction(self: *Store, selected: ReadyAction, code: ActionResolutionCode, text: []const u8, faults: Faults) !void {
        return self.queue().write(resolveActionHeld, self.bindTo(&selected.session), .{ selected, code, text, faults });
    }
    fn resolveActionHeld(lane: *Lane, selected: ReadyAction, code: ActionResolutionCode, text: []const u8, faults: Faults) !void {
        if (text.len == 0) return error.InvalidActionResult;
        return transition.apply(lane, .resolveAction, action_domain.ResolveSelected, .{ .selected = selected, .code = code, .text = text }, faults);
    }

    pub fn recoverOneUncertainAction(self: *Store, active: ActiveOperationFilter) !bool {
        return self.routeScan(recoverOneUncertainActionHeld, .{active});
    }

    pub fn recoverUncertainPassForTesting(self: *Store, active: ActiveOperationFilter) !transition.Routed(bool) {
        comptime std.debug.assert(@import("builtin").is_test);
        return self.queue().write(recoverOneUncertainActionHeld, self.bind(), .{active});
    }

    pub fn appClaimant(self: *const Store, line: u32) app_call_domain.Claimant {
        return .{ .instance = self.instance, .line = line };
    }

    pub fn cutOffAppCall(self: *Store, open: app_call_domain.OpenLine) !bool {
        return self.routeScan(cutOffAppCallHeld, .{open});
    }

    fn recoverPaged(lane: *Lane, point: EntryPoint, comptime T: type, input: T.Input) !transition.Routed(bool) {
        var page: action_domain.RecoveryPage = .{ .left = lane.ready.leftOut() };
        var job = input;
        job.page = &page;
        while (true) {
            const result = transition.apply(lane, point, T, job, .{}) catch |err| {
                const chosen = page.chosen orelse return err;
                if (err != error.SessionDamaged) return err;
                lane.dropDamaged(chosen.session, err, @typeName(T));
                if (!page.skips(chosen.session)) return err;
                continue;
            };
            switch (result) {
                .routed => |away| {
                    if (page.chosen == null or !lane.host.leavesOut(&away)) return result;
                    page.passChosen();
                },
                .done => |recovered| if (recovered or !page.advance()) return result,
            }
        }
    }

    fn cutOffAppCallHeld(lane: *Lane, open: app_call_domain.OpenLine) !transition.Routed(bool) {
        const self = lane.host;
        const instance = app_call_domain.Claimant.instanceRange(self.instance);
        return recoverPaged(lane, .cutOffAppCall, action_domain.RecoverUncertain, .{ .page = undefined, .active = ActiveOperationFilter.empty(), .scope = .{ .closed = .{ .instance = instance, .open = open } } });
    }

    fn recoverOneUncertainActionHeld(lane: *Lane, active: ActiveOperationFilter) !transition.Routed(bool) {
        const self = lane.host;
        return recoverPaged(lane, .recoverOneUncertainAction, action_domain.RecoverUncertain, .{ .page = undefined, .active = active, .scope = .{ .host = app_call_domain.Claimant.instanceRange(self.instance) } });
    }

    pub fn claimAppCall(self: *Store, lane: []const u8, served: []const [32]u8, handle: *const [app_call_domain.handle_bytes]u8, now_ms: u64, faults: Faults) !?app_call_steps.Claimed {
        if (served.len == 0 or served.len > app_call_steps.max_served) return error.InvalidAppCallClaim;
        return self.routeScan(claimAppCallHeld, .{ lane, served, handle, now_ms, faults });
    }

    fn claimAppCallHeld(lane: *Lane, app_lane: []const u8, served: []const [32]u8, handle: *const [app_call_domain.handle_bytes]u8, now_ms: u64, faults: Faults) !transition.Routed(?app_call_steps.Claimed) {
        return transition.apply(lane, .claimAppCall, app_call_steps.ClaimNext, .{ .lane = app_lane, .served = served, .handle = handle, .clock = .{ .at = now_ms } }, faults);
    }

    pub fn tryAdmitNextModelRetry(
        self: *Store,
        active: ActiveOperationFilter,
        faults: Faults,
        scheduled: ?*?u64,
    ) !?AttemptAdmission {
        var out: [1]AttemptAdmission = undefined;
        return if (try self.admitRetries(active, faults, scheduled, &out) == 0) null else out[0];
    }

    pub fn admitRetries(self: *Store, active: ActiveOperationFilter, faults: Faults, scheduled: ?*?u64, out: []AttemptAdmission) !usize {
        var batch: ModelAdmissions = .{ .out = out };
        return self.admitRetryBatch(active, faults, scheduled, &batch);
    }

    const RetryRoute = struct {
        base: usize = 0,
        chosen: [transition.cohort_max]ready_set.DueRetry = undefined,
        chosen_len: usize = 0,
        routed: [transition.cohort_max]ready_set.DueRetry = undefined,
        routed_len: usize = 0,
    };

    pub fn admitRetryBatch(self: *Store, active: ActiveOperationFilter, faults: Faults, scheduled: ?*?u64, batch: *ModelAdmissions) !usize {
        comptime std.debug.assert(@import("builtin").is_test);
        batch.len = 0;
        var route: RetryRoute = .{};
        var completion: Queue.Completion = .rejected;
        errdefer if (completion == .rejected) {
            batch.len = route.base;
        };
        if (batch.out.len == 0) return 0;
        var pending: [transition.cohort_max]ready_set.DueRetry = undefined;
        var pending_len: usize = 0;
        var lane = self.bind();
        var next_scheduled = scheduled;
        while (true) {
            route.base = batch.len;
            completion = .rejected;
            _ = try self.queue().writeWithCompletion(admitRetriesHeld, lane, .{ active, faults, next_scheduled, batch, &route }, &completion);
            next_scheduled = null;
            for (route.routed[0..route.routed_len]) |due| {
                pending[pending_len] = due;
                pending_len += 1;
            }
            if (pending_len == 0 or batch.len == batch.out.len) return batch.len;
            const home = self.bindTo(&pending[0].session);
            route.chosen_len = 0;
            var kept: usize = 0;
            for (pending[0..pending_len]) |due| {
                if (route.chosen_len < batch.out.len - batch.len and self.bindTo(&due.session) == home) {
                    route.chosen[route.chosen_len] = due;
                    route.chosen_len += 1;
                } else {
                    pending[kept] = due;
                    kept += 1;
                }
            }
            pending_len = kept;
            lane = home;
        }
    }

    pub fn admitRetryPassForTesting(self: *Store, active: ActiveOperationFilter, out: []AttemptAdmission, routed: []ready_set.DueRetry) !struct { admitted: usize, routed: usize } {
        comptime std.debug.assert(@import("builtin").is_test);
        var batch: ModelAdmissions = .{ .out = out };
        var route: RetryRoute = .{};
        const admitted = try self.queue().write(admitRetriesHeld, self.bind(), .{ active, Faults{}, null, &batch, &route });
        @memcpy(routed[0..route.routed_len], route.routed[0..route.routed_len]);
        return .{ .admitted = admitted, .routed = route.routed_len };
    }

    fn admitRetriesHeld(lane: *Lane, active: ActiveOperationFilter, faults: Faults, scheduled: ?*?u64, batch: *ModelAdmissions, route: *RetryRoute) !usize {
        batch.len = route.base;
        route.routed_len = 0;
        const entry = try enter(lane, .admitRetries, .none);
        defer entry.release();
        return entry.finish(Ordinary.none, admitRetriesPicked(&entry, active, faults, scheduled, batch, route));
    }

    fn admitRetriesPicked(entry: *const Entry, active: ActiveOperationFilter, faults: Faults, scheduled: ?*?u64, batch: *ModelAdmissions, route: *RetryRoute) !usize {
        const store = entry.lane.host;
        const T = model_admission_domain.AdmitRetry;
        const Group = transition.Plan(T);
        const now_ms = std.math.cast(u64, try readUnixMilliseconds(store.io)) orelse return error.IntegerOutOfRange;
        var picked: [transition.cohort_max]ready_set.DueRetry = undefined;
        const width = @min(batch.out.len - batch.len, picked.len);
        if (width == 0) return batch.len;
        const ready = &entry.lane.ready;
        var chosen_len = route.chosen_len;
        var next_scheduled = scheduled;
        while (true) {
            const cold = try mustSurvey(entry);
            const sessions = if (chosen_len != 0) route.chosen[0..chosen_len] else if (!cold) ready: {
                const admitted = readiness_domain.admitted(entry.lane.admissionGate());
                if (next_scheduled) |next| next.* = ready.set.nextRetryDue(now_ms, admitted);
                break :ready ready.set.pickDueRetries(now_ms, admitted, .scheduled_and_running, active, picked[0..width]);
            } else surveyed: {
                var access: ReadAccess = .open(entry);
                defer access.deinit();
                const found = try model_admission_domain.surveyDueRetries(&access, active, now_ms, next_scheduled, picked[0..width]);
                var kept: usize = 0;
                for (found) |due| {
                    if (entry.lane.homes(&due.session)) {
                        picked[kept] = due;
                        kept += 1;
                    } else {
                        route.routed[route.routed_len] = due;
                        route.routed_len += 1;
                    }
                }
                break :surveyed picked[0..kept];
            };
            chosen_len = 0;
            next_scheduled = null;
            if (sessions.len == 0) return batch.len;
            var inputs: [transition.cohort_max]T.Input = undefined;
            for (sessions, inputs[0..sessions.len]) |due, *input| input.* = .{ .id = due.operation, .session = due.session, .now_ms = now_ms };
            var answers: [transition.cohort_max]Group.Answer = undefined;
            const selected = try Group.run(entry, inputs[0..sessions.len], &answers, .{
                .faults = faults,
                .credit = width,
                .before_commit = if (faults.attempt_before_commit) error.InjectedAttemptCommitFailure else null,
            });
            var failure: ?anyerror = null;
            var left: [transition.cohort_max]change_ring.Id = undefined;
            var left_len: usize = 0;
            for (selected.slice()) |index| {
                const session = inputs[index].session;
                if (entry.lane.retryAnswer(session, answers[index].verdict)) |answer| switch (answer) {
                    .admitted => |admission| batch.add(watchedFrom(entry.lane, admission).?),
                    .none => {},
                    .left => {
                        left[left_len] = session;
                        left_len += 1;
                    },
                } else |err| if (failure == null) {
                    failure = err;
                }
            }
            if (failure) |err| return err;
            if (left_len == 0) return batch.len;
            if (cold) {
                try refreshSelection(entry);
                for (left[0..left_len]) |session| entry.lane.leaveOut(session);
            }
            if (batch.len != route.base or !entry.lane.current()) return batch.len;
        }
    }

    pub fn readRequestPage(self: *Store, page: *RequestPage) !void {
        return historical_domain.readPage(self, page);
    }

    pub fn readPublicParts(self: *Store, reader: *@import("domain/public_parts.zig").Reader) !@import("domain/public_parts.zig").Progress {
        var reading: @import("domain/public_parts.zig").Reading = .{ .session = reader.session.slice(), .owner = reader.owner, .target = .{ .list = .{ .reader = reader } } };
        var job: LaneRead = .{ .query = .{ .parts = &reading } };
        try self.readPublic(&job, reading.session, if (reader.phase == .resolve) .snapshot else .immutable);
        return reading.target.list.progress;
    }

    pub fn openPublicPart(self: *Store, session: []const u8, owner: @import("../content_value.zig").Owner, part: u32, start: u64) !ContentLocation {
        var reading: @import("domain/public_parts.zig").Reading = .{ .session = session, .owner = owner, .target = .{ .part = .{ .ordinal = part, .start = start } } };
        var job: LaneRead = .{ .query = .{ .parts = &reading } };
        try self.readPublic(&job, session, .snapshot);
        const stored = reading.target.part.stored;
        return .{ .lane = self.bindToRef(session), .content_id = @intCast(stored.content_id), .reference = stored.reference };
    }

    fn readPublic(self: *Store, job: *LaneRead, session: []const u8, scope: enum { snapshot, immutable }) !void {
        const lane = self.bindToRef(session);
        switch (scope) {
            .snapshot => if (try self.readSnapshot(job)) return,
            .immutable => if (try lane.post(&job.loan, "", .direct)) return,
        }
        return self.queue().run(readPublicHeld, lane, .{job});
    }

    fn readPublicHeld(lane: *Lane, job: *LaneRead) !void {
        try settleDeferred(lane);
        const entry = try enter(lane, job.point(), .none);
        defer entry.release();
        var access: EdgeReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finishSessionRead(LaneRead.PublicErrors, "content read", drivePublic(lane, job, &access));
    }

    fn drivePublic(lane: *Lane, job: *LaneRead, access: *EdgeReadAccess) !void {
        switch (job.query) {
            .activity => |read| {
                const scratch = lane.reportScratch(reads_domain.ActivityItemReads);
                while (true) switch (try read.step(scratch, access)) {
                    .rows => try store_access.runNamed(access, reads_domain.activity_failures, error.CorruptStore),
                    .raw => {},
                    .done => return,
                };
            },
            .parts => |read| {
                var first = true;
                while (true) {
                    switch (try read.step(access, first)) {
                        .rows => try access.run(),
                        .raw => {},
                        .done => return,
                    }
                    first = false;
                }
            },
            else => unreachable,
        }
    }

    pub fn leaveDamaged(self: *Store, session: change_ring.Id, operation: []const u8) !void {
        return self.queue().run(leaveDamagedHeld, self.bindTo(&session), .{ session, operation });
    }

    fn leaveDamagedHeld(lane: *Lane, session: change_ring.Id, operation: []const u8) !void {
        lane.dropDamaged(session, error.SessionDamaged, operation);
    }

    pub fn modelOperationKind(self: *Store, binding: AttemptBinding) !ModelOperationKind {
        return model_settlement_domain.checkAttempt(self, binding);
    }

    pub fn isFenced(self: *const Store) bool {
        return self.lossOf().redo.state() == .fenced;
    }

    pub fn commitGeneration(self: *const Store) u64 {
        return self.commit_generation.load(.acquire);
    }

    pub fn controlGeneration(self: *const Store) u64 {
        return @as(*OutOfLine, @fieldParentPtr("ring", self.changes)).control_generation.load(.acquire);
    }

    pub fn stagedWrites(self: *const Store) u64 {
        return @as(*OutOfLine, @fieldParentPtr("ring", self.changes)).staged_writes.load(.acquire);
    }

    fn controlCommitted(self: *Store) void {
        _ = @as(*OutOfLine, @fieldParentPtr("ring", self.changes)).control_generation.fetchAdd(1, .release);
    }

    pub fn commandFailure(comptime Reply: type, err: anyerror) Reply {
        return if (err == error.SessionDamaged) .session_damaged else .infrastructure_failure;
    }

    pub fn noteControl(lane: *Lane, reply: anytype) @TypeOf(reply) {
        if (reply == .accepted) announce(lane, .control);
        return reply;
    }

    pub fn operationSupersededByControl(self: *Store, binding: AttemptBinding) !?SupersedingControl {
        return self.queue().run(operationSupersededByControlHeld, self.bindTo(&binding.session), .{binding});
    }

    pub fn supersededSince(self: *Store, since: u64, models: []model_settlement_domain.SupersededModel, bashes: []model_settlement_domain.SupersededBash) !u64 {
        return self.queue().run(supersededLanesHeld, self.bind(), .{ since, models, bashes });
    }

    fn supersededLanesHeld(lane: *Lane, since: u64, models: []model_settlement_domain.SupersededModel, bashes: []model_settlement_domain.SupersededBash) !u64 {
        const self = lane.host;
        var named: [model_settlement_domain.superseded_sessions]change_ring.Id = undefined;
        if (self.lanes().len == 1) {
            const controls = controls: {
                const changes = self.lockChanges();
                defer self.unlockChanges();
                break :controls changes.controls(since, &lane.shard.touched, &named);
            };
            try supersededSinceHeld(lane, &controls, models, bashes, null);
            return controls.through;
        }
        const controls = controls: {
            const changes = self.lockChanges();
            defer self.unlockChanges();
            break :controls changes.controls(since, null, &named);
        };
        for (self.lanes(), 0..) |*each, index| {
            const home: model_settlement_domain.Home = .{ .index = @intCast(index), .count = @intCast(self.lanes().len) };
            try supersededSinceHeld(each, &controls, models, bashes, home);
        }
        return controls.through;
    }

    fn supersededSinceHeld(lane: *Lane, controls: *const change_ring.Controls, models: []model_settlement_domain.SupersededModel, bashes: []model_settlement_domain.SupersededBash, home: ?model_settlement_domain.Home) !void {
        if (!model_settlement_domain.reached(controls, models, bashes, home)) return;
        const entry = try enter(lane, .supersededSince, .none);
        defer entry.release();
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        try entry.finish(Ordinary.none, model_settlement_domain.scan(&access, controls, models, bashes, home));
    }

    fn operationSupersededByControlHeld(lane: *Lane, binding: AttemptBinding) !?SupersedingControl {
        const entry = try enter(lane, .operationSupersededByControl, .none);
        defer entry.release();
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finish(Ordinary.none, model_settlement_domain.operationSupersededByControl(&access, binding));
    }

    pub fn withDispatchHandoff(
        self: *Store,
        binding: AttemptBinding,
        watch: ?attempt.Watch,
        ticket: Ticket,
        context: anytype,
        comptime handoff: anytype,
    ) !void {
        const lane = self.bindTo(&binding.session);
        if (lane.unit != null) {
            const launch = try lane.lockLaunch(binding, ticket, .submit);
            defer lane.inbox.mutex.unlock(self.io);
            const original = watch orelse return error.MissingLaunchAuthority;
            if (original.cutoff != launch.watch.cutoff or !std.mem.eql(u8, &original.session, &binding.session)) return error.MissingLaunchAuthority;
            try handoff(context);
            lane.handedOff(launch, .submit);
            return;
        }
        try self.queue().callHeld(withDispatchHandoffHeld, lane, .{ binding, watch, ticket });
        defer self.queue().release();
        try handoff(context);
    }

    fn withDispatchHandoffHeld(lane: *Lane, binding: AttemptBinding, watch: ?attempt.Watch, ticket: Ticket) !void {
        const entry = try enter(lane, .withDispatchHandoff, .none);
        defer entry.release();
        if (watch) |known| {
            entry.answering();
            try handoffDurable(lane, ticket, .model_handoff);
            if (lane.watchHolds(known, &.{.control})) return;
        }
        _ = try entry.finish(Ordinary.attempt_binding, model_settlement_domain.readAttemptKind(&entry, binding));
        try handoffDurable(lane, ticket, .model_handoff);
    }

    pub fn durableTicket(self: *Store) error{StoreFenced}!TicketSet {
        return self.durableTicketWithTiming(false);
    }

    pub fn durableTicketWithTiming(self: *Store, timed: bool) error{StoreFenced}!TicketSet {
        return self.queue().runSettled(ticketsHeld, self.bind(), .{timed});
    }

    fn ticketsHeld(first: *Lane, timed: bool) error{StoreFenced}!TicketSet {
        var set: TicketSet = .{};
        for (first.host.lanes()) |*lane| {
            set.items[set.len] = try durableTicketHeld(lane, timed);
            set.len += 1;
        }
        return set;
    }

    pub fn ticketSetState(self: *Store, set: *const TicketSet) TicketState {
        var state: TicketState = .durable;
        for (set.slice()) |item| state = foldTicketState(state, self.ticketState(item));
        return state;
    }

    pub fn durableTicketFor(self: *Store, session: *const change_ring.Id, timed: bool) error{StoreFenced}!Ticket {
        const lane = self.bindTo(session);
        if (lane.unit != null) {
            if (!Lane.allowed(lane) or self.isFenced()) return error.StoreFenced;
            return requestTicket(lane, true) orelse error.StoreFenced;
        }
        return self.queue().runSettled(durableTicketHeld, lane, .{timed});
    }

    fn durableTicketHeld(lane: *Lane, timed: bool) error{StoreFenced}!Ticket {
        const self = lane.host;
        if (self.isFenced() or (lane.redoPending() and self.queue().groupedForTesting())) return error.StoreFenced;
        if (write_batch.outlived(lane.shard.batch) and self.queue().groupedForTesting()) {
            if (timed and lane.engine == .mysql) lane.engine.mysql.noteTicketAsk();
            return ticketOf(lane, lane.syncer.askHeld());
        }
        return requestDurable(lane, .observation, null) orelse error.StoreFenced;
    }

    pub fn durable(self: *Store, ticket: Ticket) bool {
        return self.syncerOf(ticket).durable(ticket.serial);
    }

    pub fn ticketState(self: *Store, ticket: Ticket) TicketState {
        return self.ticketStateWithTiming(ticket, null);
    }

    pub fn ticketStateWithTiming(self: *Store, ticket: Ticket, publication: ?*?TicketTiming) TicketState {
        const active = self.lanes();
        var syncers: [store_slice.max_count]*Syncer = undefined;
        for (active, 0..) |*lane, index| syncers[index] = &lane.syncer;
        return ticketStateIn(syncers[0..active.len], ticket, self.isFenced(), publication);
    }

    pub fn claimModelAuthRefresh(self: *Store, binding: AttemptBinding) !bool {
        return self.claimModelAuthRefreshObserved(binding, .{ .primary = .{ .cause = .{ .http = 401 }, .effect = .answered } });
    }

    pub fn claimModelAuthRefreshObserved(self: *Store, binding: AttemptBinding, evidence: Evidence) !bool {
        if (!@import("domain/diagnostic.zig").validClaim(evidence)) return false;
        return self.queue().write(claimModelAuthRefreshHeld, self.bindTo(&binding.session), .{ binding, evidence });
    }

    fn claimModelAuthRefreshHeld(lane: *Lane, binding: AttemptBinding, evidence: Evidence) !bool {
        return transition.apply(lane, .claimModelAuthRefresh, model_settlement_domain.ClaimAuthRefresh, .{ .binding = binding, .evidence = evidence }, .{});
    }

    pub fn settleModelAttemptFailure(
        self: *Store,
        binding: AttemptBinding,
        failure: ModelFailure,
        disposition: ModelFailureClass,
        faults: Faults,
    ) !void {
        if (try self.settleModelAttemptFailurePrepared(binding, failure, disposition, faults, null)) return;
        const FloorPreparation = @import("domain/history_floor.zig").Preparation;
        const mapped = try @import("../os/pages.zig").Mapped(FloorPreparation).map();
        defer mapped.unmap();
        const work = mapped.value;
        work.init(binding.operation_id);
        defer work.deinit();
        while (true) {
            while (!try self.advanceHistoryFloorFor(&binding.session, work)) {}
            if (try self.settleModelAttemptFailurePrepared(binding, failure, disposition, faults, &work.prepared.?)) return;
            work.deinit();
            work.init(binding.operation_id);
        }
    }

    pub fn advanceHistoryFloor(self: *Store, work: *@import("domain/history_floor.zig").Preparation) !bool {
        comptime std.debug.assert(@import("builtin").is_test);
        return self.queue().run(advanceHistoryFloorHeld, self.bind(), .{work});
    }

    pub fn advanceHistoryFloorFor(self: *Store, session: *const change_ring.Id, work: *@import("domain/history_floor.zig").Preparation) !bool {
        return self.queue().run(advanceHistoryFloorHeld, self.bindTo(session), .{work});
    }

    fn advanceHistoryFloorHeld(lane: *Lane, work: *@import("domain/history_floor.zig").Preparation) !bool {
        const entry = try enter(lane, .advanceHistoryFloor, .none);
        defer entry.release();
        var access: ReadAccess = .open(&entry);
        defer access.deinit();
        return entry.finishSessionRead(Ordinary.none, "AdmitModel", work.step(&access));
    }

    pub fn settleModelAttemptFailurePrepared(
        self: *Store,
        binding: AttemptBinding,
        failure: ModelFailure,
        disposition: ModelFailureClass,
        faults: Faults,
        prepared: ?*const @import("domain/history_floor.zig").Prepared,
    ) !bool {
        return self.queue().write(settleModelAttemptFailurePreparedHeld, self.bindTo(&binding.session), .{ binding, failure, disposition, faults, prepared });
    }

    fn settleModelAttemptFailurePreparedHeld(
        lane: *Lane,
        binding: AttemptBinding,
        failure: ModelFailure,
        disposition: ModelFailureClass,
        faults: Faults,
        prepared: ?*const @import("domain/history_floor.zig").Prepared,
    ) !bool {
        const self = lane.host;
        const code = failure.code();
        if (code.len == 0 or code.len > 96 or !std.unicode.utf8ValidateSlice(code)) {
            return error.InvalidFailureCode;
        }
        if (failure.diagnostic()) |detail| {
            std.debug.assert(detail.len <= 512 and std.unicode.utf8ValidateSlice(detail));
        }
        const entry = try enter(lane, .settleModelAttemptFailurePrepared, .fromControl(faults.control_trace));
        defer entry.release();
        var settlement: model_settlement_domain.SettleFailure = .{ .input = .{ .entry = &entry, .floor = lane.reportScratch(@import("domain/history_floor.zig").FloorSearch), .prepared = prepared, .io = self.io, .binding = binding, .failure = &failure, .disposition = &disposition } };
        entry.finishRequest(model_settlement_domain.SettleFailure.Ordinary, faults, "model failure save", transition.run(&entry, model_settlement_domain.SettleFailure, &settlement, faults)) catch |err| {
            if (err == error.FloorPreparationRequired) return false;
            return err;
        };
        return true;
    }

    pub fn recoverOneExhaustedModelAttempt(
        self: *Store,
        active: ActiveOperationFilter,
    ) !bool {
        return self.routeScan(recoverOneExhaustedModelAttemptHeld, .{active});
    }

    fn recoverOneExhaustedModelAttemptHeld(
        lane: *Lane,
        active: ActiveOperationFilter,
    ) !transition.Routed(bool) {
        return recoverPaged(lane, .recoverOneExhaustedModelAttempt, model_settlement_domain.RecoverExhausted, .{ .page = undefined, .active = active });
    }

    pub fn recordPrefixSeal(self: *Store, binding: AttemptBinding, session: rsql.SessionHead, seal: *const PrefixSeal) !void {
        self.queue().write(recordPrefixSealHeld, self.bindTo(&binding.session), .{ binding, session, seal }) catch |err| {
            if (err == error.StaleAttemptBinding and try self.operationSupersededByControl(binding) != null) return error.SupersededByControl;
            return err;
        };
    }

    fn recordPrefixSealHeld(lane: *Lane, binding: AttemptBinding, session: rsql.SessionHead, seal: *const PrefixSeal) !void {
        return transition.apply(lane, .recordPrefixSeal, historical_domain.RecordSeal, .{ .binding = binding, .session = session, .seal = seal }, .{});
    }

    pub fn settleModelSuccess(
        self: *Store,
        binding: AttemptBinding,
        output: *const ValidatedOutput,
        faults: Faults,
    ) !void {
        _ = try self.settleOutput(binding, output, null, faults, null);
    }

    pub fn settleModelSuccessForBash(self: *Store, binding: AttemptBinding, output: *const ValidatedOutput, faults: Faults, capacity: action_domain.Capacity, timeout_ms: u64, out: *ActionExecutionInput, head: ?*action_domain.ArgumentsHead) !?ActionAttemptAdmission {
        try action_domain.validateTimeout(timeout_ms);
        return self.settleOutput(binding, output, null, faults, .{ .capacity = capacity, .timeout_ms = timeout_ms, .out = out, .head = head });
    }

    pub fn settleImportedOperation(self: *Store, binding: AttemptBinding, output: *const ValidatedOutput, item: model_settlement_domain.ImportedItem, faults: Faults) !void {
        _ = try self.settleOutput(binding, output, item, faults, null);
    }

    pub const SettleItem = struct {
        binding: AttemptBinding,
        output: *const ValidatedOutput,
        faults: Faults,
        bash: ?action_domain.BashReservation = null,

        pub fn resolve(item: *const SettleItem, lane: *Lane, answer: BashAdmissions.Answer, ticket: ?Ticket) BashAdmissions.Answer {
            const admitted = answer catch |err| {
                if (err == error.SupersededByControl) lane.finishAttempt(.of(item.binding), null);
                return err;
            };
            const next = if (lane.engine.batches()) actionWatchedFrom(lane, admitted) else admitted;
            if (lane.unit != null) lane.finishAttempt(.of(item.binding), if (next) |saved| Lane.provenLaunch(saved, ticket.?) else null);
            return next;
        }
    };

    pub const OutputUnit = struct {
        const Settle = model_settlement_domain.SettleSuccess;
        run: transition.Run(Settle),
        t: Settle,
        scratch: model_settlement_domain.SettlementScratch,

        pub fn finish(slot: *OutputUnit) void {
            slot.run.finishUnit();
        }

        pub fn answer(slot: *const OutputUnit, lane: *Lane) BashAdmissions.Answer {
            const saved = try slot.run.answer;
            return if (lane.engine.batches()) saved else actionWatchedFrom(lane, saved);
        }

        pub fn init(slot: *OutputUnit, self: *Store, item: SettleItem) !void {
            if (item.bash) |reserved| try action_domain.validateTimeout(reserved.timeout_ms);
            EntryTrace.fromSettlement(item.faults.settlement_trace).mark(.requested);
            slot.t = .{ .input = .{ .io = self.io, .binding = item.binding, .output = item.output, .faults = item.faults, .scratch = &slot.scratch, .bash = item.bash } };
        }
    };

    fn settleOutput(self: *Store, binding: AttemptBinding, output: *const ValidatedOutput, imported: ?model_settlement_domain.ImportedItem, faults: Faults, reservation: ?action_domain.BashReservation) !?ActionAttemptAdmission {
        EntryTrace.fromSettlement(faults.settlement_trace).mark(.requested);
        const lane = self.bindTo(&binding.session);
        const args = .{ binding, output, imported, faults, reservation };
        return self.queue().write(settleModelSuccessWatched, lane, args);
    }

    fn settleModelSuccessWatched(
        lane: *Lane,
        binding: AttemptBinding,
        output: *const ValidatedOutput,
        imported: ?model_settlement_domain.ImportedItem,
        faults: Faults,
        reservation: ?action_domain.BashReservation,
    ) !?ActionAttemptAdmission {
        const result = try settleModelSuccessHeld(lane, binding, output, imported, faults, reservation);
        return actionWatchedFrom(lane, result);
    }

    fn settleModelSuccessHeld(
        lane: *Lane,
        binding: AttemptBinding,
        output: *const ValidatedOutput,
        imported: ?model_settlement_domain.ImportedItem,
        faults: Faults,
        reservation: ?action_domain.BashReservation,
    ) !?ActionAttemptAdmission {
        var settlement_scratch: model_settlement_domain.SettlementScratch = undefined;
        return transition.apply(lane, if (reservation == null) .settleModelSuccess else .settleModelSuccessForBash, model_settlement_domain.SettleSuccess, .{
            .io = lane.host.io,
            .binding = binding,
            .output = output,
            .faults = faults,
            .scratch = &settlement_scratch,
            .imported = if (imported) |*item| item else null,
            .bash = reservation,
        }, faults);
    }

    pub fn openContent(self: *Store, lane: *Lane, reference: ContentReference) !ContentLocation {
        std.debug.assert(lane.host == self);
        return content_domain.openContentIdentity(lane, reference, .host);
    }

    pub fn openSessionContent(self: *Store, lane: *Lane, reference: ContentReference) !ContentLocation {
        std.debug.assert(lane.host == self);
        return content_domain.openContentIdentity(lane, reference, .reply);
    }

    pub fn locate(self: *Store, lane: *Lane, stored: content_domain.StoredContent) ContentLocation {
        std.debug.assert(lane.host == self);
        return .{ .lane = lane, .content_id = @intCast(stored.content_id), .reference = stored.reference };
    }

    pub fn readCoreArguments(self: *Store, input: *const CoreActionInput, bytes: []u8) !void {
        return self.readArguments(input.session.slice(), input.arguments, bytes);
    }

    pub const AgentMessage = struct {
        id: Bounded(session_id.bytes),
        text: []const u8,

        pub fn parse(arena: std.mem.Allocator, bytes: []const u8) !AgentMessage {
            const tools = @import("../core_tools.zig");
            var source: tools.SliceSource = .{ .bytes = bytes };
            var text: std.Io.Writer.Allocating = .init(arena);
            const check = tools.checkMessageAgent(&source, &text.writer) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => return err,
            };
            if (check != .accepted) return error.CorruptStore;
            return .{ .id = check.accepted.id, .text = text.written() };
        }
    };

    pub fn decodeAgentMessage(self: *Store, arena: std.mem.Allocator, session: []const u8, arguments: content_domain.StoredContent) !AgentMessage {
        const bytes = try arena.alloc(u8, std.math.cast(usize, arguments.reference.length) orelse return error.CorruptStore);
        try self.readArguments(session, arguments, bytes);
        return .parse(arena, bytes);
    }

    fn readArguments(self: *Store, session: []const u8, arguments: content_domain.StoredContent, bytes: []u8) !void {
        var reader: content_domain.ContentReader = undefined;
        reader.open(self.locate(self.bindToRef(session), arguments));
        defer reader.close();
        var offset: usize = 0;
        while (offset < bytes.len) {
            const end = @min(bytes.len, offset + content_domain.ContentReader.content_window_bytes);
            const count = try reader.read(offset, bytes[offset..end]);
            if (count == 0) return error.ShortCanonicalRead;
            offset += count;
        }
    }
};

fn commandHome(key: []const u8, session: []const u8, count: u8) u8 {
    if (session.len == 0) return store_slice.homeOfKey(key, count);
    if (session.len != change_ring.id_bytes) return 0;
    return store_slice.home(session[0..change_ring.id_bytes], count);
}

fn foldTicketState(acc: TicketState, next: TicketState) TicketState {
    const rank = struct {
        fn of(state: TicketState) u2 {
            return switch (state) {
                .durable => 0,
                .pending => 1,
                .redone => 2,
                .lost => 3,
            };
        }
    };
    return if (rank.of(next) > rank.of(acc)) next else acc;
}

fn ticketStateIn(syncers: []const *Syncer, ticket: Ticket, fenced: bool, publication: ?*?TicketTiming) TicketState {
    return switch (syncers[ticket.lane].stateWithTiming(ticket.serial, publication)) {
        .given_up => .redone,
        .durable => .durable,
        .pending => if (fenced) .lost else .pending,
    };
}

pub const Faults = struct {
    content_read: bool = false,
    content_import: bool = false,
    before_commit: bool = false,
    attempt_before_commit: bool = false,
    output_read: bool = false,
    output_import: bool = false,
    output_commit: bool = false,
    rollback_failure: bool = false,
    control_trace: ?ControlTrace = null,
    settlement_trace: ?SettlementTrace = null,
    admission_timing: ?*AdmissionTiming = null,

    pub const AdmissionTiming = struct {
        requested_ns: u64,
        acquired_ns: u64,
        released_ns: u64,

        pub fn now(io: std.Io) u64 {
            return @intCast(std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds);
        }
    };
};

pub const ControlTracePhase = enum { lock_requested, lock_acquired, durable_acceptance, store_complete };

pub const ControlTrace = struct {
    context: *anyopaque,
    mark_fn: *const fn (*anyopaque, ControlTracePhase) void,

    pub fn mark(self: ControlTrace, phase: ControlTracePhase) void {
        self.mark_fn(self.context, phase);
    }
};

pub const SettlementTracePhase = enum {
    lock_requested,
    lock_acquired,
    transaction_active,
    settlement_complete,
};

pub const SettlementTrace = struct {
    context: *anyopaque,
    mark_fn: *const fn (*anyopaque, SettlementTracePhase) void,

    pub fn mark(self: SettlementTrace, phase: SettlementTracePhase) void {
        self.mark_fn(self.context, phase);
    }
};

pub const AttemptBinding = attempt.AttemptBinding;

pub const TestingOracle = struct {
    lock: *const fn () void,
    unlock: *const fn () void,
    connection: *const fn () anyerror!*mysql_connection.Connection,
    plan: *const fn (std.mem.Allocator, []const u8) anyerror!@import("loop_plans.zig").TableRows,
};

pub const OpenOptions = struct {
    pub const Acquisition = enum { engine, lane, syncer, served, rollback, identities };
    testing_fail_after: if (@import("builtin").is_test) ?Acquisition else void = if (@import("builtin").is_test) null else {},

    served: provider_route.Served = provider_route.builtIns(.endpoint),
    lanes: u8 = 1,
    instance: ?[16]u8 = null,
    cache_spill: bool = true,
    cache_kib: u32 = 1024,
    found_schema_version: ?*u32 = null,
    identity_mismatch: ?*store_schema.IdentityMismatch = null,
    migration_notice: ?store_schema.MigrationNotice = null,
    host_tool_set: ?*const tool_record.HostToolSet = &tool_record.built_in_tool_set,
    testing_oracle: if (@import("builtin").is_test) ?TestingOracle else void = if (@import("builtin").is_test) null else {},
    testing_oracles: if (@import("builtin").is_test) bool else void = if (@import("builtin").is_test) true else {},

    fn acquired(options: OpenOptions, stage: Acquisition) !void {
        if (@import("builtin").is_test and options.testing_fail_after == stage) return error.InjectedOpenFailure;
    }
};

pub const Target = union(Kind) {
    sqlite: []const u8,
    mysql: mysql_connection.Options,
};

pub const AdmissionDiagnostic = struct { doublewrite: ?[]const u8 };
pub const Diagnostic = union(Kind) { sqlite: SqliteDiagnostic, mysql: Mysql.Diagnostic };

pub const SqliteDiagnostic = struct {
    process_memory_current_bytes: ?u64 = null,
    process_memory_highwater_bytes: ?u64 = null,
    cache_used_bytes: ?u64 = null,
    cache_spills: ?u64 = null,
    hard_heap_limit_bytes: ?u64 = null,
    page_size_bytes: ?u64 = null,
    cache_size_setting: ?i64 = null,
    cache_spill_threshold: ?i64 = null,
    mmap_size_bytes: ?u64 = null,
    synchronous: ?i64 = null,
    temp_store: ?i64 = null,
    busy_timeout_ms: ?u64 = null,
    journal_mode: ?Bounded(16) = null,
};

const TestingContentWork = struct {
    read: std.atomic.Value(u64) = .init(0),
    blob: std.atomic.Value(u64) = .init(0),
    closes: std.atomic.Value(u32) = .init(0),
    rounds: u16 = 0,
    content_rounds: u16 = 0,
};

comptime {
    if (@sizeOf(TestingContentWork) != 24) @compileError("TestingContentWork grew past 24 bytes; the test-build Store has no room");
    if (@sizeOf(Store) > 712) @compileError(std.fmt.comptimePrint("Store is {d} bytes; keep large state out of line", .{@sizeOf(Store)}));
    if (@sizeOf(Lane) > 128 * 1024) @compileError(std.fmt.comptimePrint("Lane is {d} bytes; Lanes are set by struct literals, which write every undefined byte in safe builds, so keep big buffers in OutOfLine", .{@sizeOf(Lane)}));
}

pub const CommitSubscriber = struct {
    context: *anyopaque,
    notify: *const fn (context: *anyopaque) void,
    has_lines: ?*const fn (context: *anyopaque) bool = null,
};

const Proof = struct {
    written: u64 = 0,
    covered: u64 = 0,
};

const Recorded = struct { generation: u64, previous: u64 };

fn provenPrefix(newest: u64, proofs: []const Proof) u64 {
    var prefix = newest;
    for (proofs) |candidate| {
        if (candidate.written > candidate.covered) prefix = @min(prefix, candidate.covered);
    }
    return prefix;
}

fn advanceRecorded(stamps: []u64, origin: usize, touched: anytype, generation: u64) void {
    if (touched.everything) {
        @memset(stamps, generation);
        return;
    }
    stamps[origin] = generation;
    for (touched.listed()) |*entry| stamps[store_slice.home(&entry.session, @intCast(stamps.len))] = generation;
}

fn mergeReloaded(current: std.EnumArray(Identity, u64), read: std.EnumArray(Identity, u64), lanes_active: usize) std.EnumArray(Identity, u64) {
    if (lanes_active <= 1) return read;
    var merged = read;
    for (std.enums.values(Identity)) |column| merged.set(column, @max(current.get(column), read.get(column)));
    return merged;
}

pub const LaneMessage = Mutation(command_domain.SubmitMessage);

pub const LaneRead = struct {
    pub const SavedContent = @import("domain/saved_content.zig");
    pub fn deinit(job: *LaneRead) void {
        switch (job.query) {
            .skills => |*skills| skills.reading.deinit(),
            .catalog => |read| read.deinit(),
            .list => |*read| read.deinit(),
            else => {},
        }
    }

    pub const AgentsMdQuery = struct {
        workspace: Bounded(workspace_path.max_bytes) = .{ .len = 0 },
        directories: []const [32]u8 = &.{},
        captured: []agents_md_domain.captured.Result = &.{},

        pub fn isCaptured(query: *const AgentsMdQuery, index: usize) bool {
            return query.captured[index] != null;
        }
    };

    pub const SkillsState = struct {
        workspace: Bounded(workspace_path.max_bytes) = .{ .len = 0 },
        catalog: @import("../skills.zig").Catalog = .{ .entries = &.{} },
    };

    loan: LaneLoan = .{ .kind = .read },
    query: union(enum) {
        action_page: action_read_domain.Page,
        saved_content: *SavedContent,
        publication: action_value.Publication,
        held_call: app_call_steps.Held,
        import_home: history_import_domain.SealFacts,
        hint: struct { key: []const u8, parent: []const u8, row: configuration_domain.creation_hint.Row, found: store_access.Found = .missing },
        exists: struct { key: []const u8, saved: command_domain.saved_command.Result = undefined },
        permission: struct { command: *const command_input.PermissionDecisionCommand, target: command_domain.PermissionTarget = null },
        inspect: *reads_domain.Inspection,
        list: session_list_read.Reading,
        observe: struct { read: *command_domain.Observe, elsewhere: ?change_ring.Id = null },
        diagnostics: *DiagnosticReading,
        catalog: *model_facts_domain.Reading,
        catalog_source: ?model_facts_domain.Source,
        fact: struct { key: model_catalog.Key, result: ?model_facts_domain.Fact = null },
        choice: struct { session: []const u8, model: []const u8, answer: command_domain.model_connection_choice.Result = null },
        birth: struct { target: []const u8, answer: command_domain.session_birth.Result = null },
        latest: struct { session: []const u8, list: agents_md_domain.LatestList },
        skills: struct { reading: skills_domain.Reading, out: *SkillsState },
        agents: struct {
            session: []const u8,
            query: *AgentsMdQuery,
            row: agents_md_domain.workspace.Row = undefined,
            found: store_access.Found = .missing,
            next: usize = 0,
        },
        activity: *reads_domain.ActivityRead,
        parts: *@import("domain/public_parts.zig").Reading,
        corpus: struct { request: *const @import("../session_search.zig").Request, out: *@import("../session_search.zig").Page },
        activity_page: struct { request: *const activity_read.ActivityPage, out: *activity_facts.Page, generation: u64 = undefined },
        raw: struct { id: u64, start: u64, into: []u8, point: EntryPoint },
        tool_head: struct { digest: [32]u8, head: tool_set_domain.SavedHostToolSet = null },
        records: struct { set: u64, ordinal: usize, batch: tool_set_domain.RecordBatch },
        prefixes: struct { prefixes: *tool_set_domain.ToolPrefixes, rows: []const tool_set_domain.host_tool_records.Row },
    },

    pub fn point(job: *const LaneRead) EntryPoint {
        return switch (job.query) {
            .action_page => .readAction,
            .saved_content => |read| switch (read.source) {
                .result => .commandResult,
                .action => .actionContent,
            },
            .publication => .publishActionValue,
            .held_call => .heldAppCall,
            .import_home => .sealHistoryImport,
            .hint, .exists => .commandExists,
            .permission => .permissionTarget,
            .inspect => .inspectSession,
            .list => |*read| listPoint(read.request),
            .observe => .observeCommand,
            .diagnostics => .readDiagnostics,
            .catalog => .readModelCatalog,
            .catalog_source => .readModelCatalogSource,
            .fact => .modelFact,
            .choice => .modelConnectionChoice,
            .birth => .targetBirth,
            .latest => .readAgentsMdLatest,
            .skills => .readSkills,
            .agents => .readAgentsMd,
            .activity => |read| switch (read.input) {
                .search => .searchActivity,
                .body => .openActivityBody,
            },
            .parts => |read| switch (read.target) {
                .list => .readPublicParts,
                .part => .openPublicPart,
            },
            .raw => |read| read.point,
            .tool_head => .readToolSetHead,
            .records => .readHostToolSetRecords,
            .prefixes => .readToolPrefixes,
            .corpus, .activity_page => unreachable,
        };
    }

    fn listPoint(request: *const session_list.ListSessions) EntryPoint {
        return if (request.window != null) .readArchivedWindow else if (request.since != null) .readChangedSessionList else .readSessionList;
    }

    pub fn restart(job: *LaneRead) void {
        switch (job.query) {
            .action_page => |*action_page| action_page.restart(),
            .parts => |read| read.restart(),
            .activity => |read| read.restart(),
            .observe => |*observe| {
                observe.read.* = .{ .key = observe.read.key, .observation = observe.read.observation };
                observe.elsewhere = null;
            },
            .list => |*read| {
                read.deinit();
                read.* = .{ .request = read.request, .scratch = read.scratch };
            },
            .catalog => |read| {
                read.deinit();
                read.* = .init(read.selection.arena, read.need);
            },
            else => {},
        }
    }

    const PublicErrors = Ordinary.page || Ordinary.public_part || Ordinary.activity_content;

    pub const Query = struct {
        const count = .{ .branch, error.CorruptStore, report_domain.session_count_failures ++ report_domain.work_failures };
        pub const path: transition.Path = .edge;
        pub const rounds = transition.rounds(.{
            .facts = .{.branch},
            .saved_result = .{ .branch, error.ResultReadFailed },
            .saved_facts = .{.paged},
            .counts = count,
            .pending = count,
            .directories = .{.paged},
            .activity = .{ .paged, error.CorruptStore, reads_domain.activity_failures },
            .parts = .{ .paged, error.CorruptStore },
            .observe = .{ .paged, error.StatementFailed, report_domain.pending_failures ++ report_domain.work_failures },
            .diagnostic_session = .{ .branch, error.SessionReadFailed },
            .diagnostic_operations = .{ .branch, error.OperationReadFailed },
            .catalog = .{.paged},
            .listing = .{ .paged, error.CorruptStore, session_list_read.list_failures },
            .window = .{.raw},
        });
        pub const round_budget = 0;
        pub const begin: ?rounds.At = null;
        pub const commit: transition.Commit = .none;
        pub const Result = void;
        pub const Ordinary = PublicErrors || error{ SessionNotFound, OutOfMemory, ContentIsParts, InvalidCursor } || @import("Store.zig").Ordinary.result || @import("Store.zig").Ordinary.action_content || action_read_domain.Query.Ordinary || @import("Store.zig").Ordinary.public_part;
        job: *LaneRead,
        lane: *Lane,
        db: *Store,
        action_step: ?action_read_domain.Steps.At = null,
        listing: ?session_list_read.Reading.Stage = null,
        more: bool = false,

        pub fn continues(t: *const Query, result: anyerror!void) bool {
            result catch return false;
            return t.more;
        }

        pub fn storeWideDamage(t: *const Query) bool {
            return switch (t.job.query) {
                .list, .tool_head, .records, .prefixes => true,
                else => false,
            };
        }

        pub fn step(t: *Query, r: *transition.Round(Query), ran: ?rounds.At) !transition.Next(Query) {
            switch (t.job.query) {
                .action_page => |*action_page| {
                    t.action_step = try action_page.advance(r, t.action_step);
                    if (t.action_step) |at| return .{ .round = if (at == .facts) .facts else .window };
                },
                .saved_content => |read| switch (try read.advance(r, ran != null)) {
                    .facts => return .{ .round = .saved_facts },
                    .result => return .{ .round = .saved_result },
                    .window => return .{ .round = .window },
                    .done => {},
                },
                .diagnostics => |read| {
                    const stage: ?DiagnosticReading.Stage = if (ran) |at| switch (at) {
                        .diagnostic_session => .session,
                        .diagnostic_operations => .operations,
                        else => unreachable,
                    } else null;
                    if (try read.step(r, stage)) |next| return .{ .round = switch (next) {
                        .session => .diagnostic_session,
                        .operations => .diagnostic_operations,
                    } };
                },
                .activity => |read| if (ran == .window) {
                    t.more = true;
                } else switch (try read.step(t.lane.reportScratch(reads_domain.ActivityItemReads), r)) {
                    .rows => return .{ .round = .activity },
                    .raw => return .{ .round = .window },
                    .done => {},
                },
                .parts => |read| switch (try read.step(r, ran == null)) {
                    .rows => return .{ .round = .parts },
                    .raw => return .{ .round = .window },
                    .done => {},
                },
                .corpus, .activity_page => unreachable,
                .raw => |job| if (ran == null) {
                    try r.readRaw(job.id, job.start, job.into);
                    return .{ .round = .window };
                },
                .tool_head, .records, .prefixes, .publication, .held_call, .catalog_source, .fact, .choice, .birth, .exists, .import_home => if (ran == null) {
                    switch (t.job.query) {
                        inline .publication, .held_call, .import_home => |*lookup| lookup.queue(r),
                        .tool_head => |*job| r.read(tool_set_domain.tool_set_by_digest, .{ .digest = job.digest }, &job.head),
                        .records => |*job| job.batch.queue(r, job.set, job.ordinal),
                        .prefixes => |job| job.prefixes.queue(r, job.rows),
                        .catalog_source => |*result| r.read(model_facts_domain.source, .{}, result),
                        .fact => |*job| r.read(model_facts_domain.fact, job.key, &job.result),
                        .choice => |*job| r.read(command_domain.model_connection_choice, .{ .session = job.session, .model = job.model }, &job.answer),
                        .birth => |*job| r.read(command_domain.session_birth, .{ .session = job.target }, &job.answer),
                        .exists => |*job| command_domain.lookupCommand(r, job.key, &job.saved),
                        else => unreachable,
                    }
                    return .{ .round = .facts };
                } else switch (t.job.query) {
                    .tool_head => |*job| _ = try tool_set_domain.checkedHead(job.head),
                    .held_call => |*lookup| _ = try lookup.result(),
                    .publication => |*lookup| _ = try lookup.forHome(),
                    else => {},
                },
                .catalog => |read| if (try read.next(r)) return .{ .round = .catalog },
                .observe => |*observe| {
                    if (t.job.loan.order == .root) if (observe.read.savedTarget()) |target| if (!t.lane.readsSession(target)) {
                        observe.elsewhere = target;
                        return .{ .done = {} };
                    };
                    if (try observe.read.step(t.db.io, r)) return .{ .round = .observe };
                },
                .list => |*read| {
                    t.listing = try read.step(r, t.db, t.listing);
                    if (t.listing != null) return .{ .round = .listing };
                },
                .hint => |*job| {
                    if (ran == null) {
                        r.readInto(configuration_domain.creation_hint, .{ .key = job.key, .parent = job.parent }, &job.row, &job.found);
                        return .{ .round = .facts };
                    }
                    if (!job.found.get()) return error.CorruptStore;
                },
                .permission => |*job| if (ran == null and command_domain.queuePermissionTarget(r, job.command, &job.target)) return .{ .round = .facts },
                .inspect => |read| switch (ran orelse {
                    read.start(r);
                    return .{ .round = .facts };
                }) {
                    .facts => if (try read.settings(r)) return .{ .round = .counts },
                    .counts => {
                        read.pending(r);
                        return .{ .round = .pending };
                    },
                    .pending => try read.finish(),
                    else => unreachable,
                },
                .latest => |*job| if (ran == null) {
                    job.list.queue(r, job.session);
                    return .{ .round = .facts };
                } else {
                    _ = try job.list.result();
                },
                .agents => |*job| {
                    const query = job.query;
                    if (ran == null) {
                        job.next = 0;
                        job.row = .{ .workspace = &query.workspace };
                        r.readInto(agents_md_domain.workspace, .{ .session = job.session }, &job.row, &job.found);
                    } else if (!job.found.get()) return error.SessionNotFound;
                    const end = @min(job.next + @import("pass_plan.zig").capacity(.read) - @as(usize, @intFromBool(ran == null)), query.directories.len);
                    if (ran == null or job.next < end) {
                        for (job.next..end) |i| r.read(agents_md_domain.captured, .{ .session = job.session, .directory_digest = query.directories[i] }, &query.captured[i]);
                        job.next = end;
                        return .{ .round = .directories };
                    }
                },
                .skills => |*job| {
                    if (ran == .facts) {
                        if (!job.reading.found.get()) return error.SessionNotFound;
                        job.out.workspace = job.reading.row.workspace.*;
                    }
                    switch (try job.reading.step(r, if (ran) |at| if (at == .facts) .latest else .window else null)) {
                        .round => |at| return .{ .round = if (at == .latest) .facts else .window },
                        .read => |catalog| job.out.catalog = catalog,
                    }
                },
            }
            return .{ .done = {} };
        }
    };
};

const CommandClaim = struct {
    key: []const u8,
    contended: bool = false,
};

pub fn Mutation(comptime T: type) type {
    return struct {
        loan: LaneLoan = .{ .kind = T.client_operation, .command_key = switch (@as(LaneLoan.Operation, T.client_operation)) {
            .stop, .configure, .message, .archive, .interrupt, .permission, .session_pin, .session_retry, .action_background, .action_stop, .import_begin => commandKey,
            else => null,
        } },
        input: T.Input,
        faults: Faults,
        reply: T.Result = undefined,

        fn commandKey(client: *const LaneLoan) []const u8 {
            const job: *const @This() = @fieldParentPtr("loan", client);
            return switch (@as(LaneLoan.Operation, T.client_operation)) {
                .stop => job.input.key,
                .import_begin => "rui.core/import/begin",
                .action_background, .action_stop => job.input.source.command.key.slice(),
                else => job.input.command.key.slice(),
            };
        }
    };
}

pub const LaneLoan = struct {
    pub const Read = struct {
        caller: *LaneLoan,
        entry: Entry,
        reader: EdgeAccess(.read, error{}),

        full: ?report_domain.FullPages = null,
        raw: ?struct { id: u64, offset: u64, bytes: []u8 } = null,

        pub fn read(pre: *Read, comptime S: type, args: S.Args, destination: *S.Result) void {
            pre.reader.read(S, args, destination);
        }

        pub fn readRaw(pre: *Read, id: u64, offset: u64, bytes: []u8) error{}!void {
            pre.raw = .{ .id = id, .offset = offset, .bytes = bytes };
        }

        pub fn answered(pre: *Read) bool {
            return if (pre.raw != null) pre.reader.rawAnswered() else pre.reader.answered();
        }

        pub fn awaitAnswer(pre: *Read) void {
            if (pre.raw != null) pre.reader.awaitRaw() else pre.reader.awaitAnswer();
        }

        pub fn receiveAnswer(pre: *Read) !void {
            const raw = pre.raw orelse return pre.reader.receiveRound();
            pre.raw = null;
            try pre.reader.receiveRaw(raw.id, raw.offset, raw.bytes);
        }

        pub fn beginLoanRead(pre: *Read, lane: *Lane, caller: *LaneLoan) !void {
            pre.raw = null;
            pre.full = null;
            pre.caller = caller;
            pre.entry = try enter(lane, switch (caller.kind) {
                .permission => .permissionTarget,
                .report => .readSessionReport,
                .preflight => .messagePreflight,
                else => unreachable,
            }, .none);
            pre.reader.initResumable(&pre.entry);
            if (caller.kind == .permission) {
                const decision: *Mutation(command_domain.DecidePermission) = @fieldParentPtr("loan", caller);
                _ = command_domain.queuePermissionTarget(&pre.reader, decision.input.command, &decision.input.target);
            } else if (caller.kind == .report) {
                const report: *session_report_read.CurrentPage = @fieldParentPtr("loan", caller);
                if (report.full) |reply| pre.full = .{ .session = report.session, .reply = reply };
                _ = report.advance(&pre.reader, pre, .start) catch |err| {
                    pre.entry.answering();
                    return pre.finish(.{ .done = err }).done;
                };
            } else {
                const query: *Store.PreflightRead = @fieldParentPtr("loan", caller);
                std.debug.assert(lane.host.bindToRef(query.session) == lane);
                query.queue(&pre.reader);
            }
            pre.reader.sendRound();
        }

        const Result = union(enum) { permission, done: anyerror!void };

        pub fn advance(pre: *Read) ?Result {
            if (!pre.answered()) return null;
            const done = pre.receive() catch |err| return pre.finish(.{ .done = err });
            if (!done) {
                if (pre.raw) |raw| pre.reader.sendRaw(raw.id, raw.offset, raw.bytes.len) else pre.reader.sendRound();
                return null;
            }
            if (pre.caller.kind == .permission) {
                const decision: *Mutation(command_domain.DecidePermission) = @fieldParentPtr("loan", pre.caller);
                if (!std.mem.eql(u8, decision.input.ownerRef(), decision.input.command.session.slice())) return pre.finish(.{ .done = error.PermissionRedirect });
                return pre.finish(.permission);
            }
            return pre.finish(.{ .done = {} });
        }

        fn receive(pre: *Read) !bool {
            if (pre.caller.kind == .report) {
                const report: *session_report_read.CurrentPage = @fieldParentPtr("loan", pre.caller);
                const result = report.advance(&pre.reader, pre, .reply);
                if (report.visitorFailed()) {
                    pre.entry.answering();
                    return result;
                }
                return pre.entry.finishSessionRead(error{ OutOfMemory, ReportScratchExhausted }, "report read", result);
            }
            try pre.entry.finishSessionRead(error{}, "client read", pre.reader.receiveRound());
            return true;
        }

        fn finish(pre: *Read, result: Result) Result {
            pre.reader.deinit();
            if (pre.full) |*full| {
                full.deinit();
                pre.full = null;
            }
            pre.entry.release();
            return result;
        }
    };

    pub const Operation = enum {
        message,
        configure,
        stop,
        archive,
        interrupt,
        action_publish,
        app_claim,
        app_cutoff,
        app_settle,

        session_pin,
        session_retry,
        action_background,
        action_stop,
        permission,
        preflight,
        report,
        catalog,
        import_begin,
        import_seal,
        import_tools,
        import_open,
        import_settle,
        import_resolve,

        read,
        transcript,
        marker,
        snapshot,
        mail,
        proof,

        fn mutates(kind: Operation) bool {
            return switch (kind) {
                .preflight, .report, .read, .transcript, .marker, .snapshot, .proof => false,
                else => true,
            };
        }
    };
    pub const Wake = struct {
        context: *anyopaque,
        notify: *const fn (*anyopaque) void,
    };
    node: std.DoublyLinkedList.Node = .{},
    wake: ?Wake = null,
    kind: Operation,
    order: Order = undefined,
    sequence: u64 = 0,
    done: std.Io.Event = .unset,
    result: anyerror!void = error.StoreFenced,
    leaves_process: bool = true,
    unproven: Serial = 0,
    command_key: ?*const fn (*const LaneLoan) []const u8 = null,

    const Order = union(enum) {
        session: change_ring.Id,
        root: []const u8,
        discovery,
        snapshot,

        fn of(client: *const LaneLoan, session: []const u8) !Order {
            if (session.len == change_ring.id_bytes) return .{ .session = session[0..change_ring.id_bytes].* };
            if (client.command_key) |key| return .{ .root = key(client) };
            if (session.len != 0) return error.MultiLaneRequiresExistingSession;
            if (client.kind == .marker or client.kind == .snapshot) return .snapshot;
            if (client.kind == .mail or client.kind == .app_claim or client.kind == .app_cutoff or client.kind == .import_tools) return .discovery;
            if (client.kind == .catalog) return .{ .root = catalog_key };
            if (client.kind != .read) return error.MultiLaneRequiresExistingSession;
            const read: *const LaneRead = @fieldParentPtr("loan", client);
            return switch (read.query) {
                .exists => |lookup| .{ .root = lookup.key },
                .observe => |observation| .{ .root = observation.read.key },
                .catalog, .catalog_source, .fact => .{ .root = catalog_key },
                .raw, .records, .prefixes, .tool_head, .parts, .corpus, .saved_content, .publication, .held_call, .import_home => .discovery,
                else => error.SessionNotFound,
            };
        }

        fn same(a: Order, b: Order) bool {
            return switch (a) {
                .session => |id| b == .session and std.meta.eql(id, b.session),
                .discovery => b == .discovery,
                .snapshot => b == .snapshot,
                .root => |key| b == .root and std.mem.eql(u8, key, b.root),
            };
        }
    };

    fn precedes(client: *const LaneLoan, session: change_ring.Id, through: ?u64) bool {
        return (if (through) |cut| client.sequence <= cut else client.kind.mutates()) and client.order.same(.{ .session = session });
    }

    fn followsEarlier(client: *const LaneLoan) bool {
        var previous = client.node.prev;
        while (previous) |node| : (previous = node.prev) {
            const other: *const LaneLoan = @fieldParentPtr("node", node);
            if (client.order == .snapshot or other.order == .snapshot or client.order.same(other.order)) return true;
        }
        return false;
    }

    pub fn waking(client: *LaneLoan, wake: Wake) *LaneLoan {
        client.wake = wake;
        return client;
    }

    pub fn wait(client: *LaneLoan, io: std.Io) !void {
        client.done.waitUncancelable(io);
        return client.result;
    }

    pub fn returned(client: *const LaneLoan) bool {
        return client.done.isSet();
    }

    pub fn finish(client: *LaneLoan, io: std.Io, result: anyerror!void) void {
        std.debug.assert(!client.returned());
        const wake = client.wake;
        client.result = result;
        client.done.set(io);
        if (wake) |w| w.notify(w.context);
    }
};

pub const Launch = struct {
    binding: attempt.LaunchBinding,
    watch: attempt.Watch,
    ticket: Ticket,
    recheck: bool = false,
    state: enum { pending, opened, writing, live } = .pending,

    const Event = enum { submit, open, write };

    fn accepts(launch: Launch, event: Event) bool {
        return switch (launch.state) {
            .pending => event == .submit or event == .open,
            .opened, .writing => event == .write,
            .live => false,
        };
    }

    pub fn cutoff(launch: Launch) u64 {
        return launch.watch.cutoff;
    }

    pub fn started(launch: Launch) bool {
        return launch.state == .live or launch.state == .writing;
    }
};

const Authority = union(enum) {
    session: change_ring.Id,
    live_action: u64,
};

const Inbox = struct {
    mutex: std.Io.Mutex = .init,
    owner: ?std.Thread.Id = null,
    wake: ?DispatchWake.Sender = null,
    stopping: bool = false,
    jobs: std.DoublyLinkedList = .{},
    sequence: u64 = 0,
    recovery: ready_set.RecoveryOrder = .{},
    active: ?*LaneLoan = null,
    births: std.DoublyLinkedList = .{},
    unproven: std.DoublyLinkedList = .{},
    cut: struct { generation: u64 = 0, staged: u64 = 0 } = .{},
    scan: bool = false,
    protected: std.AutoArrayHashMapUnmanaged(Authority, ?Launch) = .empty,
    marked: std.atomic.Value(bool) = .init(false),

    fn eligible(inbox: *const Inbox, client: *const LaneLoan) bool {
        if (client.followsEarlier()) return false;
        if (client.order != .session) return true;
        const cut = inbox.recovery.through(client.order.session) orelse return true;
        return !client.kind.mutates() or client.sequence <= cut;
    }

    fn pendingHeld(inbox: *const Inbox, session: change_ring.Id, through: ?u64) bool {
        var next = inbox.jobs.first;
        while (next) |node| : (next = node.next) {
            const client: *const LaneLoan = @fieldParentPtr("node", node);
            if (client.precedes(session, through)) return true;
        }
        if (inbox.active) |job| return job.precedes(session, through);
        return false;
    }
};

pub const Lane = struct {
    pub fn noticeMail(lane: *Lane) void {
        lane.mail_notice.store(true, .release);
    }

    pub fn takeMailNotice(lane: *Lane) bool {
        return lane.mail_notice.swap(false, .acquire);
    }

    pub fn notifyMail(context: *anyopaque) void {
        const lane: *Lane = @ptrCast(@alignCast(context));
        const inbox = &lane.inbox;
        inbox.mutex.lockUncancelable(lane.host.io);
        defer inbox.mutex.unlock(lane.host.io);
        if (inbox.wake) |wake| wake.signal();
    }

    pub fn queueBirth(lane: *Lane, node: *std.DoublyLinkedList.Node) !bool {
        const inbox = &lane.inbox;
        inbox.mutex.lockUncancelable(lane.host.io);
        defer inbox.mutex.unlock(lane.host.io);
        if (inbox.stopping or lane.host.isFenced()) return error.StoreFenced;
        const wake = inbox.wake orelse return false;
        inbox.births.append(node);
        wake.signal();
        return true;
    }

    pub fn nextBirth(lane: *Lane) ?*std.DoublyLinkedList.Node {
        const inbox = &lane.inbox;
        inbox.mutex.lockUncancelable(lane.host.io);
        defer inbox.mutex.unlock(lane.host.io);
        return inbox.births.popFirst();
    }

    pub fn ownsCurrentThread(lane: *Lane) bool {
        lane.inbox.mutex.lockUncancelable(lane.host.io);
        defer lane.inbox.mutex.unlock(lane.host.io);
        return lane.inbox.owner == std.Thread.getCurrentId();
    }

    pub const Phase = enum { idle, survey, preflight, arguments, running, held, closing, landing, reclaiming };
    pub fn acceptsClients(lane: *Lane) bool {
        const inbox = &lane.inbox;
        inbox.mutex.lockUncancelable(lane.host.io);
        defer inbox.mutex.unlock(lane.host.io);
        return inbox.wake != null and !inbox.stopping and !lane.host.isFenced();
    }

    pub fn stopInbox(lane: *Lane) void {
        lane.inbox.mutex.lockUncancelable(lane.host.io);
        lane.inbox.stopping = true;
        var waiting = lane.inbox.jobs;
        lane.inbox.jobs = .{};
        lane.inbox.mutex.unlock(lane.host.io);
        while (waiting.popFirst()) |node| {
            const client: *LaneLoan = @fieldParentPtr("node", node);
            client.finish(lane.host.io, error.MultiLaneDispatchUnavailable);
        }
    }

    pub fn nextLoan(lane: *Lane) union(enum) { none, mutation: change_ring.Id, observer } {
        lane.inbox.mutex.lockUncancelable(lane.host.io);
        defer lane.inbox.mutex.unlock(lane.host.io);
        const head: *LaneLoan = @fieldParentPtr("node", lane.inbox.jobs.first orelse return .none);
        if (!lane.inbox.eligible(head)) return .observer;
        return switch (head.kind) {
            .message => if (head.order == .session) .{ .mutation = head.order.session } else .observer,
            else => .observer,
        };
    }

    fn claimCommand(lane: *Lane, key: []const u8) bool {
        const keys = lane.host.commandKeys();
        const claims = keys.lock(lane.host.io);
        defer keys.unlock(lane.host.io);
        for (claims) |*slot| if (slot.*) |*other| {
            if (std.mem.eql(u8, other.key, key)) {
                other.contended = true;
                return false;
            }
        };
        claims[lane.index] = .{ .key = key };
        return true;
    }

    pub fn snapshotHeld(lane: *const Lane) bool {
        return lane.inbox.marked.load(.acquire);
    }

    fn releaseMarker(lane: *Lane) void {
        const inbox = &lane.inbox;
        inbox.mutex.lockUncancelable(lane.host.io);
        defer inbox.mutex.unlock(lane.host.io);
        std.debug.assert(lane.snapshotHeld());
        inbox.marked.store(false, .release);
        if (inbox.wake) |wake| wake.signal();
    }

    pub fn takeLoan(lane: *Lane) ?*LaneLoan {
        lane.inbox.mutex.lockUncancelable(lane.host.io);
        defer lane.inbox.mutex.unlock(lane.host.io);
        if (lane.snapshotHeld()) return null;
        std.debug.assert(lane.inbox.active == null);
        var next = lane.inbox.jobs.first;
        while (next) |node| : (next = node.next) {
            const client: *LaneLoan = @fieldParentPtr("node", node);
            if (!lane.inbox.eligible(client) or (if (client.command_key) |key| !lane.claimCommand(key(client)) else false)) {
                if (lane.unit.?.* == .held) return null;
                continue;
            }
            lane.inbox.jobs.remove(node);
            if (client.kind == .marker) lane.inbox.marked.store(true, .release);
            lane.inbox.active = client;
            return client;
        }
        return null;
    }

    pub fn finishLoan(lane: *Lane, client: *LaneLoan, result: anyerror!void) void {
        lane.inbox.mutex.lockUncancelable(lane.host.io);
        std.debug.assert(lane.inbox.active == client);
        var wake = false;
        if (client.command_key != null) {
            const keys = lane.host.commandKeys();
            const claims = keys.lock(lane.host.io);
            wake = claims[lane.index].?.contended;
            claims[lane.index] = null;
            keys.unlock(lane.host.io);
        }
        lane.inbox.active = null;
        lane.inbox.mutex.unlock(lane.host.io);
        if (wake) lane.host.notifyDispatch(null);
        lane.answerLoan(client, result);
    }

    pub fn answerLoan(lane: *Lane, client: *LaneLoan, result: anyerror!void) void {
        if (client.leaves_process and !lane.engine.batches()) if (result) |_| {
            client.unproven = lane.syncer.asked();
            lane.inbox.mutex.lockUncancelable(lane.host.io);
            defer lane.inbox.mutex.unlock(lane.host.io);
            lane.inbox.unproven.append(&client.node);
            return lane.answerProvenHeld();
        } else |_| {};
        client.finish(lane.host.io, result);
    }

    pub fn landing(lane: *const Lane, ticket: Ticket) TicketState {
        return lane.host.ticketState(ticket);
    }

    pub fn awaitAnswers(lane: *Lane) void {
        if (!lane.engine.batches()) _ = lane.syncer.wait(lane.syncer.asked());
        lane.answerProven();
    }

    fn answerProven(lane: *Lane) void {
        lane.inbox.mutex.lockUncancelable(lane.host.io);
        defer lane.inbox.mutex.unlock(lane.host.io);
        lane.answerProvenHeld();
    }

    fn answerProvenHeld(lane: *Lane) void {
        while (lane.inbox.unproven.first) |node| {
            const client: *LaneLoan = @fieldParentPtr("node", node);
            const durable = lane.syncer.durable(client.unproven);
            if (!durable and !lane.host.isFenced()) return;
            lane.inbox.unproven.remove(node);
            client.finish(lane.host.io, if (durable) {} else error.StoreFenced);
        }
    }

    pub fn pendingMutationHeld(lane: *const Lane, session: change_ring.Id) bool {
        return lane.inbox.pendingHeld(session, null);
    }

    fn readsSession(lane: *Lane, session: change_ring.Id) bool {
        if (!lane.homes(&session)) return false;
        lane.inbox.mutex.lockUncancelable(lane.host.io);
        defer lane.inbox.mutex.unlock(lane.host.io);
        return !lane.pendingMutationHeld(session);
    }

    pub fn rollbackHides(lane: *const Lane, cause: anyerror) void {
        if (lane.engine == .mysql and lane.engine.mysql.rolledBackGroup()) return;
        if (cause == error.CanonicalRollbackFailed) return;
        stderr.print("rui: Store work before the failed rollback ended with: {s}\n", .{@errorName(cause)});
    }

    pub fn orderRecovery(lane: *Lane, session: change_ring.Id) !void {
        lane.inbox.mutex.lockUncancelable(lane.host.io);
        defer lane.inbox.mutex.unlock(lane.host.io);
        try lane.inbox.recovery.order(std.heap.page_allocator, session, lane.inbox.sequence);
    }

    pub fn recovered(lane: *Lane, session: change_ring.Id) void {
        lane.inbox.recovery.recovered(std.heap.page_allocator, session);
    }

    pub fn recoveryTurn(lane: *Lane, session: change_ring.Id) bool {
        lane.inbox.mutex.lockUncancelable(lane.host.io);
        defer lane.inbox.mutex.unlock(lane.host.io);
        return !lane.inbox.pendingHeld(session, lane.inbox.recovery.through(session).?);
    }

    pub fn beginAdmission(lane: *Lane, width: usize) !bool {
        lane.inbox.mutex.lockUncancelable(lane.host.io);
        if (lane.inbox.stopping) {
            lane.inbox.mutex.unlock(lane.host.io);
            return false;
        }
        errdefer lane.inbox.mutex.unlock(lane.host.io);
        try lane.inbox.protected.ensureUnusedCapacity(std.heap.page_allocator, @intCast(width));
        return true;
    }

    pub fn rejectRetry(lane: *Lane, session: change_ring.Id) void {
        lane.releaseSession(session);
        lane.ready.distrust();
    }

    pub fn reserved(lane: *const Lane, session: change_ring.Id) bool {
        return lane.inbox.protected.contains(.{ .session = session });
    }

    pub fn publishCrossings(lane: *Lane, crossings: *const session_list_read.RetryCrossings) !void {
        if (crossings.touchedSessions()) |touched| _ = Store.recordCommit(lane, &touched, null);
    }

    pub fn nextAdmittedRetry(lane: *Lane, now_ms: u64) ?u64 {
        return lane.ready.set.nextRetryDue(now_ms, readiness_domain.admitted(lane.admissionGate()));
    }

    pub fn retryDue(lane: *Lane, now_ms: u64) bool {
        return lane.ready.set.retryDue(now_ms, readiness_domain.admitted(lane.admissionGate()));
    }

    pub fn attemptsRunning(lane: *Lane) bool {
        return lane.ready.set.attemptsRunning(readiness_domain.admitted(lane.admissionGate()));
    }

    pub fn retryPaused(lane: *Lane) bool {
        return lane.ready.set.retryHeld(readiness_domain.heldProviders(lane.admissionGate()));
    }

    const RetrySelection = struct {
        inbox: *Inbox,
        active: ActiveOperationFilter,

        pub fn excludes(selection: RetrySelection, id: *const change_ring.Id, operation: u64) bool {
            const inbox = selection.inbox;
            return selection.active.contains(operation) or inbox.protected.contains(.{ .session = id.* }) or
                inbox.recovery.through(id.*) != null or inbox.pendingHeld(id.*, null);
        }
    };

    pub fn reserveRetry(lane: *Lane, now_ms: u64, reach: ready_set.RetryReach, active: ActiveOperationFilter) !?ready_set.DueRetry {
        if (!try lane.beginAdmission(1)) return null;
        defer lane.endAdmission();
        const selection = RetrySelection{ .inbox = &lane.inbox, .active = active };
        var picks: [1]ready_set.DueRetry = undefined;
        const providers = readiness_domain.admitted(lane.admissionGate());
        if (lane.ready.set.pickDueRetries(now_ms, providers, reach, selection, &picks).len == 0) return null;
        lane.selectSession(picks[0].session);
        return picks[0];
    }

    pub fn searchCorpus(lane: *Lane, request: *const @import("../session_search.zig").Request, out: *@import("../session_search.zig").Page) !void {
        return Store.searchSessionsHeld(lane, request, out);
    }

    pub fn activityQuery(lane: *Lane, job: *LaneRead, scratch_space: *reads_domain.ActivityQuery.Scratch) ?reads_domain.ActivityQuery {
        const input = &job.query.activity_page;
        const db = lane.host;
        input.generation = db.commitGeneration();
        if (db.unchangedSessionHeld(Store.activitySince(input.request), input.generation)) |token| {
            input.out.not_modified = true;
            input.out.token = token;
            return null;
        }
        return .{ .io = db.io, .item_reads = lane.reportScratch(reads_domain.ActivityItemReads), .request = input.request, .page = input.out, .scratch = scratch_space };
    }

    pub fn finishPage(lane: *Lane, job: *LaneRead, result: anyerror!void) void {
        const input = job.query.activity_page;
        if (result) |_| lane.host.completeActivity(input.request, input.out, input.generation) else |_| {}
        lane.finishLoan(&job.loan, result);
    }

    pub fn readRaw(lane: *Lane, id: u64, start: u64, into: []u8) !void {
        var job: LaneRead = .{ .query = .{ .raw = .{ .id = id, .start = start, .into = into, .point = .readOwnedContent } } };
        _ = try lane.post(&job.loan, "", .host);
    }

    pub fn readContentWindow(lane: *Lane, window: *content_domain.ContentWindow, start: u64, into: []u8, witness: ?content_domain.DigestWitness) !void {
        window.readHeld(lane, start, into) catch |err| return switch (window.consumer) {
            .host => if (err == error.CorruptStore or err == error.SessionDamaged) fence(lane.host, error.CorruptStore) else err,
            .reply => if (sessionDamaged(Ordinary.none, err)) error.SessionDamaged else err,
        };
        if (witness) |check| check.verify(start, into) catch |err| return fence(lane.host, err);
    }

    pub fn noteContentRead(lane: *Lane, bytes: usize) void {
        if (@import("builtin").is_test) _ = lane.host.testing_content_work.read.fetchAdd(bytes, .monotonic);
    }

    pub fn pendingTicketForTesting(lane: *Lane) Ticket {
        if (!@import("builtin").is_test) @compileError("test-only Store fixture");
        return Store.ticketOf(lane, lane.syncer.askHeld());
    }

    pub fn selectSession(lane: *Lane, session: change_ring.Id) void {
        lane.inbox.protected.putAssumeCapacityNoClobber(.{ .session = session }, null);
    }

    pub fn endAdmission(lane: *Lane) void {
        lane.inbox.mutex.unlock(lane.host.io);
    }

    fn provenLaunch(saved: anytype, ticket: Ticket) Launch {
        const binding = saved.permit.binding;
        const watch = saved.watch.?;
        std.debug.assert(std.mem.eql(u8, &watch.session, &binding.session));
        return .{ .binding = .of(binding), .watch = watch, .ticket = ticket };
    }

    pub fn authorize(lane: *Lane, saved: anytype) void {
        const ticket = Store.requestTicket(lane, true) orelse {
            _ = @errorName(fence(lane.host, error.StoreFenced));
            return;
        };
        var launch = Lane.provenLaunch(saved, ticket);
        lane.inbox.mutex.lockUncancelable(lane.host.io);
        defer lane.inbox.mutex.unlock(lane.host.io);
        const entry = lane.inbox.protected.getPtr(.{ .session = launch.binding.session() }).?;
        std.debug.assert(entry.* == null);
        lane.recheckStanding(&launch);
        entry.* = launch;
    }

    fn handedOff(lane: *Lane, launch: *Launch, event: Launch.Event) void {
        std.debug.assert(launch.accepts(event));
        const move = launch.binding == .action and !launch.started() and event != .open;
        launch.state = switch (event) {
            .submit => .live,
            .open => .opened,
            .write => .writing,
        };
        if (move) {
            const saved = launch.*;
            const protected = &lane.inbox.protected;
            const removed = protected.swapRemove(.{ .session = saved.binding.session() });
            std.debug.assert(removed);
            protected.putAssumeCapacityNoClobber(.{ .live_action = saved.binding.action.action_id }, saved);
        }
    }

    fn sessionLaunch(lane: *Lane, session: change_ring.Id) ?Launch {
        return lane.inbox.protected.get(.{ .session = session }) orelse null;
    }

    fn authority(lane: *Lane, binding: attempt.LaunchBinding) ?Authority {
        if (binding == .action) {
            const live = Authority{ .live_action = binding.action.action_id };
            if (lane.inbox.protected.get(live)) |saved| if (std.meta.eql(saved.?.binding, binding)) return live;
        }
        const saved = lane.sessionLaunch(binding.session()) orelse return null;
        return if (std.meta.eql(saved.binding, binding)) .{ .session = binding.session() } else null;
    }

    pub fn authorized(lane: *Lane, binding: anytype) bool {
        return lane.authority(.of(binding)) != null;
    }

    pub fn pendingLaunch(lane: *Lane, session: []const u8) ?attempt.LaunchBinding {
        if (lane.unit == null or session.len != change_ring.id_bytes) return null;
        const saved = lane.sessionLaunch(session[0..change_ring.id_bytes].*) orelse return null;
        return if (saved.started()) null else saved.binding;
    }

    pub fn finishAttempt(lane: *Lane, binding: attempt.LaunchBinding, successor: ?Launch) void {
        lane.inbox.mutex.lockUncancelable(lane.host.io);
        defer lane.inbox.mutex.unlock(lane.host.io);
        const key = lane.authority(binding) orelse return;
        const removed = lane.inbox.protected.swapRemove(key);
        std.debug.assert(removed);
        if (successor) |launch| {
            std.debug.assert(std.meta.eql(binding.session(), launch.binding.session()));
            var next = launch;
            lane.recheckStanding(&next);
            lane.inbox.protected.putAssumeCapacityNoClobber(.{ .session = binding.session() }, next);
        }
    }

    pub fn releaseSession(lane: *Lane, session: change_ring.Id) void {
        lane.inbox.mutex.lockUncancelable(lane.host.io);
        defer lane.inbox.mutex.unlock(lane.host.io);
        const key = Authority{ .session = session };
        std.debug.assert(lane.inbox.protected.get(key).? == null);
        _ = lane.inbox.protected.swapRemove(key);
    }

    pub fn post(lane: *Lane, client: *LaneLoan, session: []const u8, dispatch: Store.MessageDispatch) !bool {
        if (!try lane.enqueue(client, session, .{ .client = dispatch })) return false;
        try client.wait(lane.host.io);
        return true;
    }

    pub fn enqueue(lane: *Lane, client: *LaneLoan, session: []const u8, origin: union(enum) { client: Store.MessageDispatch, fixture, internal }) !bool {
        const inbox = &lane.inbox;
        const io = lane.host.io;
        inbox.mutex.lockUncancelable(io);
        defer inbox.mutex.unlock(io);
        if (inbox.stopping and origin == .client and origin.client == .direct) return error.StoreFenced;
        const wake = inbox.wake orelse {
            if (origin == .client and origin.client == .host) return error.MultiLaneDispatchUnavailable;
            return false;
        };
        if (inbox.stopping or lane.host.isFenced()) return error.MultiLaneDispatchUnavailable;
        if (origin == .fixture) std.debug.assert(@import("builtin").is_test) else if (origin == .client and inbox.owner == std.Thread.getCurrentId()) return error.RecursiveLaneRequest;
        client.leaves_process = origin != .internal;
        client.order = try LaneLoan.Order.of(client, session);
        if (client.order == .session) std.debug.assert(lane.homes(&client.order.session));
        inbox.sequence += 1;
        client.sequence = inbox.sequence;
        inbox.jobs.append(&client.node);
        wake.signal();
        return true;
    }

    pub fn lend(lane: *Lane, client: *LaneLoan, session: []const u8, wake: LaneLoan.Wake) !*const LaneLoan {
        if (!try lane.enqueue(client.waking(wake), session, .internal)) return error.MultiLaneDispatchUnavailable;
        return client;
    }

    pub fn attach(lane: *Lane, phase: *const Phase, wake: DispatchWake.Sender) void {
        const inbox = &lane.inbox;
        const queue = lane.host.queue();
        queue.hold();
        defer queue.release();
        inbox.mutex.lockUncancelable(lane.host.io);
        defer inbox.mutex.unlock(lane.host.io);
        std.debug.assert(lane.unit == null and phase.* == .idle);
        if (lane.engine == .mysql) lane.engine.mysql.state.independent = lane.host.launchGate();
        lane.unit = phase;
        lane.ready.orderAdmissions(&inbox.recovery);
        lane.noticeMail();
        inbox.owner = std.Thread.getCurrentId();
        inbox.wake = wake;
        inbox.stopping = false;
    }

    pub fn detach(lane: *Lane) void {
        const inbox = &lane.inbox;
        lane.awaitAnswers();
        const queue = lane.host.queue();
        queue.hold();
        defer queue.release();
        inbox.mutex.lockUncancelable(lane.host.io);
        defer inbox.mutex.unlock(lane.host.io);
        std.debug.assert(inbox.stopping and lane.available() and inbox.active == null and inbox.jobs.first == null);
        inbox.owner = null;
        inbox.wake = null;
        inbox.stopping = false;
        inbox.protected.deinit(std.heap.page_allocator);
        inbox.protected = .empty;
        inbox.cut = .{};
        inbox.scan = false;
        lane.ready.orderAdmissions(null);
        inbox.recovery.deinit(std.heap.page_allocator);
        if (lane.engine == .mysql) lane.engine.mysql.state.independent = null;
        lane.unit = null;
    }

    host: *Store,
    index: u8,
    count: u8 = 1,
    engine: Engine,
    syncer: Syncer,
    shard: Shard = .{},
    ready: readiness_domain.Ready = .{},
    reading: readiness_domain.Reading = .{},
    hand_edits: readiness_domain.HandEdits = .{},
    entry_owes: if (@import("builtin").is_test) enum { nothing, answer, answered } else void = if (@import("builtin").is_test) .nothing else {},
    entered: if (@import("builtin").is_test) std.EnumSet(EntryPoint) else void = if (@import("builtin").is_test) .empty else {},
    proof: Proof = .{},
    recorded: u64 = 0,
    loss: LaneLoss = .{},
    outbox: change_ring.Outbox = .{},
    survey: Survey = .{},
    staged: u64 = 0,
    idle_picks: std.EnumArray(PickKind, ?IdlePick) = .initFill(null),
    unit: ?*const Phase = null,
    last_member: bool = false,
    inbox: Inbox = .{},
    mail_notice: std.atomic.Value(bool) = .init(true),

    pub fn openWrite(lane: *Lane, last: bool) void {
        armRerun(lane, true);
        lane.last_member = last;
    }

    pub fn endWrite(lane: *Lane) void {
        armRerun(lane, false);
        lane.last_member = false;
    }

    fn offline(context: *anyopaque) bool {
        return fromContext(context).unit == null;
    }

    fn allowed(context: *anyopaque) bool {
        const lane = fromContext(context);
        const owner = lane.inbox.owner orelse return true;
        return owner == std.Thread.getCurrentId() and lane.available();
    }

    pub fn available(lane: *const Lane) bool {
        return if (lane.unit) |phase| phase.* == .idle and !lane.snapshotHeld() else true;
    }

    const batch: Queue.Batch = .{ .offline = offline, .start = startBatch, .finish = finishBatch, .arm = armRerun, .recover = recoverRerun, .request = requestBatch, .wait = waitBatch };

    pub fn beginSurvey(lane: *Lane, reader: anytype, paused: bool, capacity: action_domain.Capacity) readiness_domain.Ready.Queued {
        lane.survey = .{ .asked = if (paused) .paused else .running, .capacity = capacity };
        return Store.catchUpReady(lane, reader, false, null);
    }

    pub fn finishSurvey(lane: *Lane, reader: anytype, queued: *readiness_domain.Ready.Queued) !void {
        defer queued.discard();
        errdefer lane.ready.distrust();
        try reader.receiveRound();
        lane.destination().settle(queued, lane.host.servedSet());
        lane.ready.arrive();
        if (!lane.ready.trusted()) return error.OutOfMemory;
    }

    pub fn parkTranscript(lane: *Lane, entry: *ready_set.Parked, caller: *const action_domain.CoreActionInput) void {
        std.debug.assert(lane.available() and lane.homes(&caller.binding.session));
        lane.ready.park(entry, caller.binding.session);
    }

    pub fn returnedTranscript(lane: *Lane, comptime returned: fn (*ready_set.Parked) bool) ?*ready_set.Parked {
        std.debug.assert(lane.available());
        return lane.ready.takeReady(returned);
    }

    pub fn current(lane: *const Lane) bool {
        _ = lane.host.lockChanges();
        defer lane.host.unlockChanges();
        return lane.ready.current(lane.recorded);
    }

    pub fn resolveBash(lane: *Lane, input: action_domain.AdmitNextBash.Input, answer: transition.Plan(action_domain.AdmitNextBash).Answer, out: *ActionExecutionInput, result: *Store.BashAdmissions.Answer) !enum { current, gone, left } {
        switch (answer.verdict) {
            .deferred => unreachable,
            .committed => |launch| result.* = launch.admit(input, out) catch |err| {
                result.* = err;
                return err;
            },
            .declined => {},
            .gone => {
                if (lane.unit != null) lane.readAgainOrLeaveOut(.bash, input.session, "AdmitBash");
                return .gone;
            },
            .failed => |err| {
                return if (lane.leaveOutFailed(input.session, err, "AdmitBash")) .left else err;
            },
        }
        return .current;
    }

    pub fn canStartBash(lane: *const Lane, capacity: action_domain.Capacity) bool {
        return lane.ready.canStartBash(lane.current(), capacity);
    }

    pub fn resolveLoss(lane: *Lane) void {
        if (lane.host.loss().redo.resolve(lane.index)) lane.host.notifyDispatch(null);
    }

    pub fn inheritedGroup(lane: *const Lane) bool {
        return write_batch.outlived(lane.shard.batch);
    }

    pub fn needsRecovery(lane: *const Lane) bool {
        return lane.unit != null and lane.engine == .mysql and lane.engine.mysql.needsRecovery();
    }

    pub fn reclaim(lane: *Lane) !?Mysql.Proof {
        const proof = try lane.engine.mysql.stepRecovery(lane, lane.stopping()) orelse return null;
        if (proof == .saved) {
            lane.survey.kept = .none;
            if (@import("builtin").is_test) lane.hand_edits.left(lane.engine.totalChanges());
        }
        return proof;
    }

    pub fn stopping(lane: *const Lane) bool {
        return lane.inbox.stopping;
    }

    pub fn discardLost(lane: *Lane) void {
        var executor: BatchExecutor = .{ .lane = lane };
        executor.apply(.none);
        executor.endTransaction();
        Store.invalidateReadiness(lane);
        lane.outbox.discard();
        lane.syncer.giveUpAsked() catch |err| Store.syncFailed(lane.host, err);
    }

    pub fn bindReload(lane: *Lane) !void {
        try BatchExecutor.bindIdentities(lane, .full);
    }

    pub fn receiveReload(lane: *Lane) !void {
        try BatchExecutor.receiveIdentities(lane, .full);
    }

    pub fn redoPending(lane: *const Lane) bool {
        return lane.host.lossOf().redo.stateFor(RecoveryGate.bit(lane.index)) == .recovering;
    }

    pub fn eligible(lane: *const Lane, request: Store.TurnRequest) bool {
        if (!lane.ready.trusted() or !lane.current()) return true;
        return switch (request) {
            .model => lane.ready.modelsReady() != 0,
            .bash => lane.ready.actionsReady(.bash) != 0,
            .core, .action => lane.ready.coreWorkReady(),
            .retry => true,
        };
    }

    pub fn requestStarting(lane: *Lane, start: ?historical_domain.RequestStart) ?model_admission_domain.AdmitModel.Starting {
        const chosen = start orelse return null;
        return if (lane.engine.batches()) .{ .start = chosen, .selector = lane.host.storedSelector() } else null;
    }

    pub fn dropDamaged(lane: *Lane, session: change_ring.Id, cause: anyerror, operation: []const u8) void {
        readiness_domain.reportLeftOut(operation, &session, cause);
        lane.leaveOut(session);
    }

    pub fn leaveOutDamaged(lane: *Lane, session: change_ring.Id, cause: anyerror, operation: []const u8) bool {
        if (!sessionDamaged(Ordinary.none, cause)) return false;
        lane.dropDamaged(session, cause, operation);
        return lane.ready.leftOut().contains(session);
    }

    pub const PickKind = enum {
        message,
        open_turn_message,
        tool_continuation,
        retry,
        bash,
        core,

        fn of(kind: ModelAdmissionKind) PickKind {
            return switch (kind) {
                inline else => |known| @field(PickKind, @tagName(known)),
            };
        }
    };
    const IdlePick = struct { session: change_ring.Id, recorded: u64, staged: u64 };

    pub fn leaveOutRepeated(lane: *Lane, kind: PickKind, session: change_ring.Id, operation: []const u8) bool {
        const idle: IdlePick = .{ .session = session, .recorded = lane.recorded, .staged = lane.staged };
        const last = lane.idle_picks.getPtr(kind);
        const again = last.* != null and std.meta.eql(last.*.?, idle);
        last.* = if (again) null else idle;
        if (again) lane.dropDamaged(session, error.CorruptStore, operation);
        return again;
    }

    fn readAgainOrLeaveOut(lane: *Lane, kind: PickKind, session: change_ring.Id, operation: []const u8) void {
        if (!lane.leaveOutRepeated(kind, session, operation)) lane.ready.distrust();
    }

    pub fn leaveOutFailed(lane: *Lane, session: change_ring.Id, failure: anyerror, operation: []const u8) bool {
        switch (failure) {
            error.StatementFailed, error.TooManyLookupKeys => return false,
            else => lane.dropDamaged(session, failure, operation),
        }
        return true;
    }

    pub fn orLeftOut(lane: *Lane, session: change_ring.Id, operation: []const u8, answer: anytype) anyerror!?@typeInfo(@TypeOf(answer)).error_union.payload {
        return answer catch |err| if (lane.leaveOutDamaged(session, err, operation)) null else err;
    }

    pub fn selectedAnswer(lane: *Lane, session: change_ring.Id, answer: anyerror!?ActionAttemptAdmission) !?ActionAttemptAdmission {
        return try lane.orLeftOut(session, "AdmitSelected", answer) orelse null;
    }

    pub fn leaveOut(lane: *Lane, session: change_ring.Id) void {
        lane.survey.kept = .none;
        lane.ready.leaveOut(session);
    }

    pub const RetryAnswer = union(enum) { admitted: AttemptAdmission, none, left };

    pub fn retryAnswer(lane: *Lane, session: change_ring.Id, verdict: anytype) !RetryAnswer {
        switch (verdict) {
            .committed => |admission| return .{ .admitted = admission },
            .declined => return if (lane.leaveOutRepeated(.retry, session, "AdmitRetry")) .left else .none,
            .gone => {
                lane.leaveOut(session);
                return .left;
            },
            .deferred => unreachable,
            .failed => |err| {
                if (!lane.leaveOutFailed(session, err, "AdmitRetry")) return err;
                return .left;
            },
        }
    }

    pub fn oldestAdmissionPicks(lane: *Lane, kind: ModelAdmissionKind, skip: ?change_ring.Id, picks: []ready_set.Pick) []ready_set.Pick {
        const run = lane.ready.oldestModels(lane.admissionGate(), kind, picks);
        var count: usize = 0;
        for (run) |pick| {
            if (skip) |owner| if (std.mem.eql(u8, &pick.session, &owner)) continue;
            picks[count] = pick;
            count += 1;
        }
        return picks[0..count];
    }

    pub fn homes(lane: *const Lane, ref: *const change_ring.Id) bool {
        return store_slice.home(ref, lane.count) == lane.index;
    }

    pub fn sliceHome(lane: *const Lane) store_slice.Home {
        return .{ .index = lane.index, .count = lane.count };
    }

    pub fn home(lane: *const Lane) readiness_domain.Ready.Home {
        return .{ .index = lane.index, .count = lane.count };
    }

    pub fn destination(lane: *Lane) readiness_domain.Ready.Homes {
        return .local(&lane.ready, lane.home());
    }

    pub fn noteAppCallWaits(lane: *Lane) void {
        lane.outbox.noteAppWaits();
    }

    pub fn publish(lane: *Lane) void {
        const touched = lane.outbox.pending() orelse {
            lane.outbox.discard();
            return;
        };
        var at: [change_ring.outbox_max]u64 = undefined;
        const marked = Store.recordCommit(lane, touched, lane.outbox.stamps(lane.index, lane.count, store_slice.home, &at));
        if (lane.outbox.wakesAppCalls()) lane.host.noteAppCallWaits();
        lane.outbox.discard();
        lane.ready.published(marked.previous, marked.generation);
    }

    fn fromContext(context: *anyopaque) *Lane {
        return @ptrCast(@alignCast(context));
    }

    pub fn startBatch(context: *anyopaque) void {
        const lane = fromContext(context);
        Store.rewindLost(lane);
        var executor: BatchExecutor = .{ .lane = lane };
        switch (write_batch.startDecision(lane.shard.batch)) {
            .continue_open => {},
            .start => write_batch.executeStart(&executor, lane.shard.batch) catch unreachable,
            .assertion => unreachable,
        }
    }

    fn finishBatch(context: *anyopaque, may_hold: bool) bool {
        const lane = fromContext(context);
        var executor: BatchExecutor = .{ .lane = lane };
        return executor.finishGroup(if (may_hold) lane.groupFacts() else null, .retry);
    }

    pub fn armRerun(context: *anyopaque, on: bool) void {
        const lane = fromContext(context);
        if (lane.engine == .mysql) lane.engine.mysql.state.armed = on and !write_batch.outlived(lane.shard.batch);
    }

    fn recoverRerun(context: *anyopaque) bool {
        const lane = fromContext(context);
        if (lane.engine != .mysql) return false;
        const mysql = &lane.engine.mysql;
        if (mysql.recover()) {
            var executor: BatchExecutor = .{ .lane = lane };
            executor.resetSecond();
            BatchExecutor.loadIdentities(lane) catch |err| {
                _ = @errorName(lane.classify(err));
                return false;
            };
            return true;
        }
        if (mysql.state.failure) |err| if (pass_plan.fences(err)) {
            _ = @errorName(lane.classify(err));
        };
        Store.rewindLost(lane);
        return false;
    }

    fn requestBatch(context: *anyopaque, follow: ?*anyopaque) Queue.Proof {
        const lane = fromContext(context);
        return Store.requestObservation(lane, .observation, @ptrCast(@alignCast(follow)));
    }

    fn waitBatch(context: *anyopaque, serial: u64) Queue.Settlement {
        return Store.waitObservation(fromContext(context), serial);
    }

    pub fn forgetEmptyMail(lane: *Lane) void {
        lane.shard.forgetEmptyMail();
        lane.host.peerCommitted();
    }

    pub fn emptyMail(lane: *Lane) ?*std.EnumSet(Shard.MailIndex) {
        const self = lane.host;
        const shard = &lane.shard;
        if (lane.count != 1 or shard.batch != .none or self.isFenced() or self.redoPending()) return null;
        return &shard.empty_mail;
    }

    pub fn engineOf(lane: *Lane) *Engine {
        comptime std.debug.assert(@import("builtin").is_test);
        return &lane.engine;
    }

    pub fn touchedForTesting(lane: *Lane) *change_ring.Touched {
        comptime std.debug.assert(@import("builtin").is_test);
        return &lane.shard.touched;
    }

    pub fn releaseOpeningMemory(lane: *Lane) !void {
        lane.engine.releaseUnusedMemory(.{});
    }

    pub fn admissionGate(lane: *Lane) connection_pause.Gate {
        return .of(lane.host.servedSet(), lane.host.connectionPauses());
    }

    pub fn admissionHeads(lane: *Lane) *const rsql.HeadsRead {
        return &lane.shard.heads_read;
    }

    fn close(lane: *Lane) !void {
        defer lane.ready.deinit();
        try lane.engine.close();
    }

    pub fn settlementBatch(lane: *Lane) *model_settlement_domain.Batch {
        return @ptrCast(lane.scratch(.settlement));
    }

    pub fn configuring(lane: *Lane) *command_domain.Configuring {
        return @ptrCast(lane.scratch(.configuration));
    }

    pub fn groupTicket(lane: *Lane) ?Ticket {
        if (lane.unit == null or !lane.engine.batches()) return null;
        return switch (lane.shard.batch) {
            .open, .saved => Store.ticketOf(lane, lane.syncer.askHeld()),
            else => null,
        };
    }

    pub fn requestWalSync(lane: *Lane) ?Ticket {
        return Store.requestTicket(lane, true);
    }

    pub fn groupFacts(lane: *Lane) write_batch.Group {
        return .{
            .batches = lane.engine.batches(),
            .observed = if (lane.unit == null) lane.host.queue().observed else lane.last_member,
            .fenced = lane.host.isFenced(),
            .bytes = lane.engine.groupBytes(),
            .announcements = lane.shard.transaction.admitted_len + @as(u8, @intFromBool(lane.shard.transaction.announce_peer)) + @as(u8, @intFromBool(lane.shard.transaction.announce_control)),
            .alone = lane.runsAlone(),
        };
    }

    fn runsAlone(lane: *const Lane) bool {
        return lane.loss.redo_alone;
    }

    pub fn metricSample(lane: *const Lane) mysql_metrics.Sample {
        return if (lane.engine == .mysql) lane.engine.mysql.metricSample() else .{};
    }

    pub fn noteTransition(lane: *Lane, name: []const u8, before: mysql_metrics.Sample) void {
        if (lane.engine == .mysql) lane.engine.mysql.noteTransition(name, before);
    }

    pub fn noteCohort(lane: *Lane, name: []const u8, members: usize, before: mysql_metrics.Sample) void {
        if (lane.engine == .mysql) lane.engine.mysql.noteCohort(name, members, before);
    }

    fn landGroupTickets(lane: *Lane, cut: Syncer.Cut) void {
        const confirmed = confirmed: {
            _ = lane.host.lockChanges();
            defer lane.host.unlockChanges();
            break :confirmed lane.recorded;
        };
        lane.syncer.landGroup(.{ .serial = cut.serial, .generation = confirmed }, if (lane.engine == .mysql) lane.engine.mysql.ticketGroup() else null);
        lane.host.notifyDispatch(lane);
    }

    pub fn releaseBulkMemory(lane: *Lane, at: enum { saved, batch_finished }) void {
        if (at == .batch_finished and !lane.shard.release_bulk_memory) return;
        lane.shard.release_bulk_memory = at == .saved and lane.shard.batch != .none;
        if (!lane.shard.release_bulk_memory) lane.engine.releaseUnusedMemory(model_facts_domain.save_statements);
    }

    fn releaseScratch(lane: *Lane) void {
        lane.shard.useScratch(.none);
    }

    fn scratch(lane: *Lane, use: ScratchUse) *align(scratch_align) [scratch_bytes]u8 {
        if (@import("builtin").is_test and use == .report) lane.host.testing_report_uses +%= 1;
        lane.shard.useScratch(use);
        return &lane.shard.scratch;
    }

    pub fn registerCorpusPublication(lane: *Lane, session: []const u8, position: u64, search_kind: @import("../session_search.zig").Kind) !void {
        if (lane.engine != .sqlite) return;
        try lane.engine.sqlite.registerCorpusPublication(session, position, search_kind);
    }

    fn standingCurrent(lane: *Lane, launch: *const Launch) bool {
        if (@import("builtin").is_test) lane.host.testing_standing_checks += 1;
        if (launch.recheck) return false;
        var watch = launch.watch;
        watch.generation = @max(watch.generation, lane.inbox.cut.generation);
        watch.staged = @max(watch.staged, lane.inbox.cut.staged);
        return lane.watchHolds(watch, &.{ .control, .message });
    }

    fn recheckStanding(lane: *Lane, admitted: ?*Launch) void {
        if (admitted) |launch| {
            if (lane.watchHolds(launch.watch, &.{ .control, .message })) return;
            launch.recheck = true;
        } else {
            for (lane.inbox.protected.values()) |*entry| if (entry.*) |*launch| {
                launch.recheck = true;
            };
        }
        lane.inbox.scan = true;
    }

    fn addressedSinceCut(lane: *Lane) change_ring.Named {
        const cut = lane.inbox.cut;
        const changes = lane.host.lockChanges();
        defer lane.host.unlockChanges();
        var named: change_ring.Named = .{};
        lane.outbox.addressed(cut.staged, &named);
        changes.addressed(cut.generation, if (lane.unit == null) &lane.shard.touched else null, cut.staged, &named);
        return named;
    }

    pub fn canPrepareBash(lane: *Lane, binding: ActionAttemptBinding) bool {
        if (!lane.available()) return false;
        const launch = lane.sessionLaunch(binding.session) orelse return false;
        return !launch.started() and std.meta.eql(launch.binding, attempt.LaunchBinding.of(binding)) and lane.standingCurrent(&launch);
    }

    fn lockLaunch(lane: *Lane, binding: anytype, proof: ?Ticket, event: Launch.Event) !*Launch {
        const db = lane.host;
        if (!lane.inbox.mutex.tryLock()) return error.LaunchDeferred;
        errdefer lane.inbox.mutex.unlock(db.io);
        if (lane.inbox.stopping or db.isFenced()) return error.StoreFenced;
        if (!allowed(lane) or db.redoPending()) return error.LaunchDeferred;
        const key = lane.authority(.of(binding)) orelse return error.MissingLaunchAuthority;
        const launch = &lane.inbox.protected.getPtr(key).?.*.?;
        if (!launch.accepts(event)) return error.MissingLaunchAuthority;
        const ticket = proof orelse launch.ticket;
        if (ticket.lane != lane.index or ticket.serial < launch.ticket.serial) return error.StoreFenced;
        for ([_]Ticket{ launch.ticket, ticket }) |needed| switch (db.ticketState(needed)) {
            .durable => {},
            .pending => return error.LaunchDeferred,
            .lost, .redone => return error.StoreFenced,
        };
        if (lane.pendingMutationHeld(binding.session)) return error.LaunchDeferred;
        if (!lane.standingCurrent(launch)) return error.LaunchDeferred;
        return launch;
    }

    pub fn changedLaunch(lane: *Lane) ?Launch {
        std.debug.assert(lane.available());
        const inbox = &lane.inbox;
        const generation = lane.host.recordedGeneration();
        if (!inbox.scan and inbox.cut.generation == generation and inbox.cut.staged == lane.staged) return null;
        const addressed = lane.addressedSinceCut();
        if (inbox.scan or !addressed.none()) {
            for (inbox.protected.values()) |*entry| {
                const launch = if (entry.*) |*saved| saved else continue;
                if (!launch.recheck and !addressed.reaches(&launch.binding.session())) continue;
                if (lane.standingCurrent(launch)) continue;
                var check = launch.*;
                check.watch.generation = generation;
                check.watch.staged = lane.staged;
                return check;
            }
        }
        inbox.cut = .{ .generation = generation, .staged = lane.staged };
        inbox.scan = false;
        return null;
    }

    pub fn checkedLaunch(lane: *Lane, check: Launch) void {
        const launch = &lane.inbox.protected.getPtr(lane.authority(check.binding).?).?.*.?;
        launch.watch.generation = check.watch.generation;
        launch.watch.staged = check.watch.staged;
        launch.recheck = false;
    }

    fn watchHolds(lane: *Lane, watch: attempt.Watch, hints: []const change_ring.Hint) bool {
        const changes = lane.host.lockChanges();
        defer lane.host.unlockChanges();
        for (hints) |hint| {
            if (lane.outbox.mayHave(&watch.session, hint, watch.staged)) return false;
            if (changes.mayHave(&watch.session, watch.generation, changes.newest, hint, if (lane.unit == null) &lane.shard.touched else null, watch.staged)) return false;
        }
        return true;
    }

    fn classify(lane: *Lane, err: anytype) @TypeOf(err) {
        if (lane.unit != null) {
            if (lane.needsRecovery()) return err;
            return fence(lane.host, err);
        }
        if (lane.engine == .mysql and lane.engine.mysql.defersFence()) return err;
        if (lane.engine == .mysql and lane.engine.mysql.rewinds()) {
            if (lane.engine.mysql.rolledBackGroup()) lane.loss.redo_alone = true;
            if (write_batch.outlived(lane.shard.batch)) lane.loss.lost_group = true;
            lane.loss.rewind_pending = true;
            lane.host.loss().redo.block(lane.host.io, lane.index);
            return err;
        }
        return fence(lane.host, err);
    }

    pub fn reportScratch(lane: *Lane, comptime T: type) *T {
        comptime std.debug.assert(@sizeOf(T) <= scratch_bytes and @alignOf(T) <= scratch_align);
        return @ptrCast(@alignCast(lane.scratch(.report)));
    }

    pub fn declarationArena(lane: *Lane) std.mem.Allocator {
        return lane.shard.declarations.allocator();
    }

    pub fn resetDeclarations(lane: *Lane) void {
        const owned: *OutOfLine = @fieldParentPtr("ring", lane.host.changes);
        lane.shard.declarations = .init(&owned.declaration_bytes[lane.index]);
    }
};

const OutOfLine = struct {
    pump: MailState,
    lanes: [K]Lane,
    active: u8 = 1,
    declaration_bytes: [K][@import("../tool_record.zig").app_tools.arena_bytes]u8,
    model_timings: @import("../model_timing.zig").Source,
    ring: Guarded(change_ring.Ring),
    queue: Queue,
    ids: HostValues,
    tools: HostTools,
    control_generation: std.atomic.Value(u64),
    staged_writes: std.atomic.Value(u64) = .init(0),
    command_keys: Guarded([K]?CommandClaim),
    commit_wakes: Guarded(?*Store.DispatchRegistration),
    commit_subscriber: std.atomic.Value(?*const CommitSubscriber),
    settled_generation: std.atomic.Value(u64),
    loss: HostLoss,
    testing_access_passes: if (@import("builtin").is_test) u64 else void,
    served: provider_route.Served,
    pauses: connection_pause.Pauses,
    gate: connection_pause.Gate,
    turns: lane_turns.Cursor = .{},
};

const HostLoss = struct {
    redo: RecoveryGate = .{},
};

const LaneLoss = struct {
    redo_alone: bool = false,
    rewind_pending: bool = false,
    lost_group: bool = false,
};

pub const Shard = struct {
    const MailIndex = enum { pairs, results };

    empty_mail: std.EnumSet(MailIndex) = .empty,
    batch: write_batch.State = .none,
    transaction: Transaction = .{},
    touched: change_ring.Touched = .{},
    heads_read: rsql.HeadsRead = .{},
    release_bulk_memory: bool = false,
    scratch_use: ScratchUse = .none,
    scratch: Scratch align(scratch_align) = undefined,

    declarations: std.heap.FixedBufferAllocator = undefined,

    const Transaction = struct {
        taken: std.EnumSet(Identity) = .empty,
        second: u32 = 0,
        admitted: [65]Admitted = undefined,
        admitted_len: u8 = 0,
        announce_peer: bool = false,
        announce_control: bool = false,

        fn clearTaken(transaction: *Transaction) void {
            transaction.taken = .empty;
        }
    };

    pub fn forgetEmptyMail(shard: *Shard) void {
        shard.empty_mail = .empty;
    }

    fn useScratch(shard: *Shard, use: ScratchUse) void {
        std.debug.assert(use == .none or shard.scratch_use == .none or shard.scratch_use == use);
        shard.scratch_use = use;
    }
};

const ScratchUse = enum(u8) { none, configuration, settlement, action, report };

const Scratch = [scratch_bytes]u8;
const scratch_bytes = @max(@sizeOf(command_domain.Configuring), @sizeOf(model_settlement_domain.Batch));
const scratch_align = @max(@alignOf(command_domain.Configuring), @alignOf(model_settlement_domain.Batch));

const accepted_settlement_growth = 20184;

comptime {
    if (scratch_bytes > 28384)
        @compileError(std.fmt.comptimePrint("the Store's scratch is {d} bytes, the configuring scratch {d} and the settlement batch {d}; restate them here", .{ scratch_bytes, @sizeOf(command_domain.Configuring), @sizeOf(model_settlement_domain.Batch) }));
    if (@sizeOf(model_settlement_domain.Batch) - 4888 > accepted_settlement_growth) @compileError("the settlement batch outgrew what the owner accepted");
}

fn createRing(count: u8) error{OutOfMemory}!*Guarded(change_ring.Ring) {
    const bytes = std.heap.page_allocator.rawAlloc(@sizeOf(OutOfLine), .of(OutOfLine), @returnAddress()) orelse return error.OutOfMemory;
    const owned: *OutOfLine = @ptrCast(@alignCast(bytes));
    owned.active = count;
    owned.pump = .{ .pairs = .init(count) };
    owned.model_timings = .{};
    owned.control_generation = .init(0);
    owned.staged_writes = .init(0);
    owned.command_keys = .init(@splat(null));
    owned.commit_wakes = .init(null);
    owned.commit_subscriber = .init(null);
    owned.settled_generation = .init(0);
    owned.loss = .{};
    owned.served = .{};
    owned.turns = .{};
    if (@import("builtin").is_test) owned.testing_access_passes = 0;
    owned.ring.mutex = .init;
    const ring: *change_ring.Ring = &owned.ring.under_lock;
    const info = @typeInfo(change_ring.Ring).@"struct";
    inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
        if (@typeInfo(Field) == .array) continue;
        @field(ring, name) = attrs.defaultValue(Field) orelse @compileError("Ring." ++ name ++ " needs a default");
    }
    return &owned.ring;
}

fn destroyRing(ring: *Guarded(change_ring.Ring)) void {
    const owned: *OutOfLine = @fieldParentPtr("ring", ring);
    owned.pump.pairs.deinit(std.heap.c_allocator);
    owned.pump.left.deinit();
    std.heap.page_allocator.rawFree(@as([*]u8, @ptrCast(owned))[0..@sizeOf(OutOfLine)], .of(OutOfLine), @returnAddress());
}

pub const Ordinary = struct {
    pub const none = error{};
    const page = error{ SessionNotFound, InvalidCursor };
    const corpus_search = error{ InvalidQuery, InvalidCursor };
    pub const content = error{ContentNotFound};
    const activity_content = content || error{ContentIsParts};
    const public_parts = error{ ContentNotFound, ContentIsText };
    const public_part = public_parts || error{RangeOutOfBounds};
    pub const action = error{ActionNotFound};
    pub const action_read = action || error{InvalidCursor};
    const action_content = action || content;
    const result = error{ ResultNotFound, ResultNotReady, ResultFailed, ResultDeleted };
    pub const attempt_binding = error{ StaleAttemptBinding, SupersededByControl };
    pub const historical_entry = error{};
    pub const model_success = attempt_binding || error{ InvalidProviderEnvelope, SummaryCalledTool };
    pub const action_attempt = error{StaleActionAttemptBinding};
    const action_dispatch = action_attempt || error{SupersededByControl};
    pub const agent_start = action_attempt || error{SessionUpdateFailed};

    fn produced(comptime Set: type, comptime Result: type) void {
        const returned = @typeInfo(@typeInfo(Result).error_union.error_set).error_set.error_names orelse return;
        outer: inline for (@typeInfo(Set).error_set.error_names.?) |name| {
            inline for (returned) |candidate| {
                if (comptime std.mem.eql(u8, name, candidate)) continue :outer;
            }
            @compileError("ordinary error " ++ name ++ " is not returned by " ++ @typeName(Result));
        }
    }

    pub fn contains(comptime Set: type, err: anyerror) bool {
        inline for (@typeInfo(Set).error_set.error_names.?) |name| {
            if (err == @field(anyerror, name)) return true;
        }
        return false;
    }
};

const EntryTrace = union(enum) {
    none,
    control: ControlTrace,
    settlement: SettlementTrace,

    pub fn fromControl(trace: ?ControlTrace) EntryTrace {
        return if (trace) |value| .{ .control = value } else .none;
    }

    pub fn of(faults: Faults) EntryTrace {
        std.debug.assert(faults.control_trace == null or faults.settlement_trace == null);
        return if (faults.settlement_trace) |trace| .{ .settlement = trace } else fromControl(faults.control_trace);
    }

    fn fromSettlement(trace: ?SettlementTrace) EntryTrace {
        return if (trace) |value| .{ .settlement = value } else .none;
    }

    fn mark(self: EntryTrace, phase: enum { requested, acquired, complete }) void {
        switch (self) {
            .none => {},
            .control => |trace| trace.mark(switch (phase) {
                .requested => .lock_requested,
                .acquired => .lock_acquired,
                .complete => .store_complete,
            }),
            .settlement => |trace| trace.mark(switch (phase) {
                .requested => .lock_requested,
                .acquired => .lock_acquired,
                .complete => .settlement_complete,
            }),
        }
    }
};

pub const CorpusVisit = enum {
    visited,
    damaged,
    unfinished,
    foreign_progress,

    fn of(result: anyerror!void, failure: ?anyerror) !CorpusVisit {
        if (result) |_| return .visited else |reported| {
            const err = failure orelse reported;
            return switch (err) {
                error.CorpusWitnessRead => .visited,
                error.CorpusQuantum => .unfinished,
                error.CorruptStore, error.ContentNotFound, error.RangeOutOfBounds, error.ValueRefused => .damaged,
                error.InvalidCorpusProgress => .foreign_progress,
                else => if (Ordinary.contains(EngineFailure, err)) err else .damaged,
            };
        }
    }
};

pub fn unsavedFailure(err: anyerror) anyerror {
    return if (err == error.StaleAttemptBinding) error.SessionDamaged else err;
}

pub fn sessionDamaged(comptime Expected: type, err: anyerror) bool {
    return switch (err) {
        error.CorruptStore, error.SessionDamaged, error.ValueRefused => true,
        error.ContentNotFound, error.RangeOutOfBounds, error.ContentIsParts, error.IntegerOutOfRange, error.SelectionChanged, error.StopSelectionChanged, error.ProjectionFailed, error.ColumnRuleRefused, error.SessionPositionExhausted => !Ordinary.contains(Expected, err),
        else => false,
    };
}

pub const Entry = struct {
    const max_result_bytes = 1024;

    lane: *Lane,
    trace: EntryTrace,
    changes: i64,

    pub fn runsAlone(entry: *const Entry) bool {
        return entry.lane.runsAlone();
    }

    pub fn lookup(self: *const Entry, comptime Query: type, input: Query.Input) !Query.Result {
        const Read = struct {
            pub const path: transition.Path = Query.path;
            pub const rounds = transition.rounds(.{ .lookup = .{.always} });
            pub const round_budget = 1;
            pub const commit: transition.Commit = .none;
            pub const begin: ?rounds.At = null;
            pub const Result = Query.Result;

            query: Query,

            pub fn step(t: *@This(), r: *transition.Round(@This()), ran: ?rounds.At) !transition.Next(@This()) {
                if (ran != null) return .{ .done = try t.query.result() };
                t.query.queue(r);
                return .{ .round = .lookup };
            }
        };
        var read: Read = .{ .query = .{ .input = input } };
        return transition.run(self, Read, &read, .{});
    }

    pub fn reading(self: Entry) void {
        if (@import("builtin").is_test and self.lane.entry_owes != .nothing) self.lane.entry_owes = .answer;
    }

    pub fn answering(self: Entry) void {
        if (@import("builtin").is_test and self.lane.entry_owes != .nothing) self.lane.entry_owes = .answered;
    }

    pub fn finish(self: Entry, comptime Expected: type, result: anytype) @TypeOf(result) {
        self.answering();
        comptime Ordinary.produced(Expected, @TypeOf(result));
        comptime assertSmallResult(@TypeOf(result));
        return result catch |err| {
            if (Ordinary.contains(Expected, err)) return err;
            return self.lane.classify(err);
        };
    }

    pub fn finishTransaction(self: Entry, comptime Expected: type, faults: Faults, result: anytype) Transaction(@TypeOf(result)) {
        self.answering();
        comptime Ordinary.produced(Expected, @TypeOf(result));
        comptime assertSmallResult(@TypeOf(result));
        return result catch |err| {
            rollbackAfterError(self.lane, faults) catch |rollback_err| {
                self.lane.rollbackHides(err);
                return self.lane.classify(rollback_err);
            };
            if (Ordinary.contains(Expected, err)) return err;
            return self.lane.classify(err);
        };
    }

    pub fn finishRequest(self: Entry, comptime Expected: type, faults: Faults, request: []const u8, result: anytype) Transaction(@TypeOf(result)) {
        self.answering();
        const Result = @TypeOf(result);
        return result catch |err| {
            rollbackAfterError(self.lane, faults) catch |rollback_err| {
                self.lane.rollbackHides(err);
                return self.lane.classify(rollback_err);
            };
            return self.finishSessionRead(Expected, request, @as(Result, err));
        };
    }

    pub fn finishRead(self: Entry, comptime T: type, query: *const T, result: anytype) SessionRead(@TypeOf(result)) {
        comptime std.debug.assert(T.commit == .none);
        if (@hasDecl(T, "storeWideDamage") and query.storeWideDamage()) return self.finish(T.Ordinary, result);
        return self.finishSessionRead(T.Ordinary, @typeName(T), result);
    }

    pub fn finishSessionRead(self: Entry, comptime Expected: type, request: []const u8, result: anytype) SessionRead(@TypeOf(result)) {
        self.answering();
        const Result = @TypeOf(result);
        if (result) |value| return value else |err| {
            if (sessionDamaged(Expected, err)) {
                stderr.print("rui: {s} answered SessionDamaged: {s}\n", .{ request, @errorName(err) });
                return error.SessionDamaged;
            }
            return self.finish(Expected, @as(Result, err));
        }
    }

    pub fn visitCorpus(self: *const Entry, session: []const u8, position: u64, kind: @import("../session_search.zig").Kind, visitor: anytype) !CorpusVisit {
        var access: ReadAccess = .open(self);
        defer access.deinit();
        const result = reads_domain.visitCorpus(&access, session, position, kind, visitor);
        return CorpusVisit.of(result, access.failure);
    }

    fn SessionRead(comptime Result: type) type {
        const info = @typeInfo(Result).error_union;
        return (info.error_set || error{SessionDamaged})!info.payload;
    }

    fn finishCapture(self: Entry, ordinary: bool, result: anytype) @TypeOf(result) {
        self.answering();
        comptime assertSmallResult(@TypeOf(result));
        return result catch |err| {
            if (ordinary) return err;
            return self.lane.classify(err);
        };
    }

    pub fn release(self: Entry) void {
        if (@import("builtin").is_test and self.lane.entry_owes == .answer) @panic("an entry read the Store and was released without finishing or leaving");
        const store = self.lane.host;
        self.lane.engine.releaseEntry();
        self.lane.releaseScratch();
        const reruns = self.lane.unit == null and self.lane.engine == .mysql and self.lane.engine.mysql.defersFence();
        const rolled_back = self.lane.unit != null and self.lane.shard.batch == .ready;
        if (rolled_back) Store.invalidateReadiness(self.lane);
        if (self.lane.engine.totalChanges() != self.changes and !reruns and !rolled_back) {
            if (@import("builtin").is_test) if (untouchedForTesting(self.lane)) |id|
                std.debug.panic("rows of Session {s} changed, but the entry point that changed them did not touch it", .{&id});
            self.lane.staged += 1;
            _ = @as(*OutOfLine, @fieldParentPtr("ring", store.changes)).staged_writes.fetchAdd(1, .release);
            self.lane.outbox.stage(&self.lane.shard.touched, self.lane.staged);
            if (metrics_enabled and self.lane.engine == .mysql) self.lane.engine.mysql.noteHomes(&self.lane.shard.touched);
            self.lane.survey.kept = if (self.lane.survey.kept == .fresh) .ready else .none;
            if (!self.lane.ready.acceptLocal(&self.lane.shard.touched)) self.lane.ready.hold();
            if (write_batch.confirmed(self.lane.shard.batch) and (self.lane.unit == null or self.lane.shard.batch != .saved)) self.lane.publish();
        }
        self.trace.mark(.complete);
        if (@import("builtin").is_test) self.lane.hand_edits.left(self.lane.engine.totalChanges());
    }

    fn assertSmallResult(comptime Result: type) void {
        const Payload = @typeInfo(Result).error_union.payload;
        const Value = switch (@typeInfo(Payload)) {
            .optional => |optional| optional.child,
            else => Payload,
        };
        if (@sizeOf(Value) > max_result_bytes) @compileError(std.fmt.comptimePrint(
            "{s} is {d} bytes, over the {d}-byte result bound; fill it through out: *T",
            .{ @typeName(Value), @sizeOf(Value), max_result_bytes },
        ));
    }

    fn Transaction(comptime Result: type) type {
        const info = @typeInfo(Result).error_union;
        return (info.error_set || error{ CanonicalRollbackFailed, SessionDamaged })!info.payload;
    }
};

pub fn enter(lane: *Lane, point: EntryPoint, trace: EntryTrace) error{StoreFenced}!Entry {
    return enterAs(lane, point, trace);
}

pub fn enterFixture(lane: *Lane, trace: EntryTrace) error{StoreFenced}!Entry {
    if (!@import("builtin").is_test) @compileError("test-only Store fixture");
    return enterAs(lane, null, trace);
}

fn enterAs(lane: *Lane, point: ?EntryPoint, trace: EntryTrace) error{StoreFenced}!Entry {
    const self = lane.host;
    if (self.isFenced() or !write_batch.admits(lane.shard.batch) or lane.loss.rewind_pending or (self.queue().groupedForTesting() and lane.redoPending())) return error.StoreFenced;
    if (!lane.available()) return error.StoreFenced;
    lane.shard.touched = .{};
    lane.ready.entering();
    if (@import("builtin").is_test) {
        lane.hand_edits.entering(lane.engine.totalChanges(), &lane.ready);
        clearTouchOracleForTesting(lane);
    }
    const entry: Entry = .{ .lane = lane, .trace = trace, .changes = lane.engine.totalChanges() };
    trace.mark(.acquired);
    if (self.isFenced()) {
        entry.release();
        return error.StoreFenced;
    }
    if (@import("builtin").is_test) {
        lane.entry_owes = if (point == null) .nothing else .answer;
        if (point) |named| lane.entered.insert(named);
    }
    return entry;
}

pub fn PickWork(comptime runner: tool_record.Runner) type {
    const Ready = readiness_domain.Ready;
    const Gate = connection_pause.Gate;
    return struct {
        const Self = @This();
        pub const rounds = transition.rounds(.{
            .pick = .{.always},
            .refresh = .{ .paged, error.TurnReadFailed },
            .retry = .{.branch},
            .fallback = .{.branch},
        });
        pub const round_budget = 1;
        pub const commit: transition.Commit = .none;
        pub const begin: ?rounds.At = null;
        pub const Ordinary = error{};
        pub const Result = if (runner == .core) ?CoreWork else ?ReadyAction;
        pub const Scratch = struct {
            selection: action_domain.CoreSelection = .{},
            answers: Ready.Answers = undefined,
            refresh: Ready.Queued = .none,
        };

        lane: *Lane,
        capacity: action_domain.Capacity,
        scratch: *Self.Scratch,
        picks: ?action_domain.Picks = null,
        missed: action_domain.Picks.Miss = .{},
        reread: [2]?change_ring.Id = @splat(null),

        pub fn orLeftOut(t: *const Self, answer: anyerror!Self.Result) !?Self.Result {
            return answer catch |err| if (t.leaveOutDamaged(err)) null else err;
        }

        fn leaveOutDamaged(t: *const Self, cause: anyerror) bool {
            const picks = t.picks orelse return false;
            const session = t.missedSession() orelse if (picks.call != null)
                t.scratch.answers.call.?.session
            else if (picks.declined != null)
                t.scratch.answers.declined.?.session
            else
                return false;
            return t.lane.leaveOutDamaged(session, cause, "dispatch pick");
        }

        fn missedSession(t: *const Self) ?change_ring.Id {
            if (t.missed.declined) return t.scratch.answers.declined.?.session;
            return if (t.missed.call) t.scratch.answers.call.?.session else null;
        }

        fn wasReread(t: *const Self, session: change_ring.Id) bool {
            for (t.reread) |known| if (known) |id| if (std.mem.eql(u8, &id, &session)) return true;
            return false;
        }

        pub fn failed(t: *Self) void {
            if (t.scratch.refresh != .none) {
                t.scratch.refresh.discard();
                t.lane.ready.distrust();
            }
        }

        pub fn step(t: *Self, r: *transition.Round(Self), ran: ?rounds.At) !transition.Next(Self) {
            const ready = &t.lane.ready;
            const scratch = t.scratch;
            const selection = &scratch.selection;
            switch (ran orelse return t.pick(r, .pick)) {
                .refresh => t.lane.destination().settle(&scratch.refresh, t.lane.host.servedSet()),
                .pick, .retry, .fallback => {
                    if (t.picks) |chosen| t.missed = chosen.missed(selection.ready, selection.declined);
                    if (!t.missed.any()) return .{ .done = try selection.selected(runner) };
                    if (ran == .retry) {
                        if (t.wasReread(t.missedSession().?)) return error.CorruptStore;
                        ready.distrust();
                        return t.pick(r, .fallback);
                    }
                },
            }
            const session = t.missedSession() orelse return t.pick(r, .retry);
            if (t.missed.declined) {
                t.missed.declined = false;
                t.reread[0] = session;
            } else {
                t.missed.call = false;
                t.reread[1] = session;
            }
            scratch.refresh = t.lane.destination().queueStale(&t.lane.reading, r, session);
            return .{ .round = .refresh };
        }

        fn pick(t: *Self, r: *transition.Round(Self), at: rounds.At) transition.Next(Self) {
            const store = t.lane.host;
            const ready = &t.lane.ready;
            const answers = ready.answers(Gate.of(store.servedSet(), store.connectionPauses()), false, t.capacity);
            t.scratch.answers = answers;
            t.missed = .{};
            t.picks = if (t.lane.current()) .{
                .call = if (answers.call) |pick_key| pick_key.key else null,
                .declined = if (runner == .core and answers.declined != null) answers.declined.?.key else null,
            } else null;
            if (t.picks == null and t.lane.unit != null) return .{ .done = null };
            const chosen = if (t.picks) |*keys| keys else null;
            const selection = &t.scratch.selection;
            if (runner == .core) selection.queue(r, t.capacity, chosen) else selection.queueRunner(r, t.capacity, chosen);
            return .{ .round = at };
        }
    };
}

pub const BatchExecutor = struct {
    lane: *Lane,
    follow: ?*Store.PreflightRead = null,
    failure: ?EngineFailure = null,

    pub fn apply(executor: *BatchExecutor, state: write_batch.State) void {
        executor.lane.shard.batch = state;
    }

    pub fn verifyIdentities(executor: *BatchExecutor) void {
        const values = &executor.lane.shard.transaction;
        std.debug.assert(values.taken.count() == 0 and values.second == 0);
    }

    pub fn resetIdentities(executor: *BatchExecutor) void {
        executor.lane.shard.transaction.clearTaken();
        executor.resetSecond();
    }

    pub fn control(executor: *BatchExecutor, which: write_batch.Control) !void {
        switch (which) {
            inline else => |control_kind| try executor.lane.engine.control(control_kind),
        }
    }

    pub fn inTransaction(executor: *BatchExecutor) bool {
        return executor.lane.engine.inTransaction();
    }

    pub fn resetSecond(executor: *BatchExecutor) void {
        executor.lane.shard.transaction.second = 0;
    }

    pub fn rollbackFailed(executor: *BatchExecutor, err: anyerror) void {
        const lane = executor.lane;
        if (lane.engine == .mysql and lane.engine.mysql.rolledBackGroup()) return;
        lane.engine.lastError().printRollbackFailure(err);
    }

    pub fn sendRollback(executor: *BatchExecutor, which: write_batch.Control) !bool {
        if (executor.lane.engine == .mysql) return executor.lane.engine.mysql.sendRollback(which);
        try executor.control(which);
        return false;
    }

    pub fn receiveRollback(executor: *BatchExecutor, which: write_batch.Control) !void {
        if (executor.failure) |err| return err;
        try executor.lane.engine.mysql.receiveRollback(which);
    }

    fn loadIdentities(lane: *Lane) !void {
        const columns: std.EnumSet(Identity) = .full;
        if (try sendIdentities(lane, columns)) try lane.engine.awaitAnswer();
        try receiveIdentities(lane, columns);
    }

    fn bindIdentities(lane: *Lane, columns: std.EnumSet(Identity)) !void {
        inline for (comptime std.enums.values(Identity)) |column| if (columns.contains(column)) {
            const Ceiling = IdentityCeiling(column);
            if (!try lane.engine.fits(Ceiling, &Ceiling.Args{}, 0, false)) return error.StatementFailed;
            try lane.engine.bind(null, Ceiling, &Ceiling.Args{}, 0);
        };
        lane.engine.noteIdentityPass();
    }

    fn sendIdentities(lane: *Lane, columns: std.EnumSet(Identity)) !bool {
        if (lane.engine.batches() and columns.count() != 0) {
            try bindIdentities(lane, columns);
            try lane.engine.sendPass();
            return true;
        }
        return false;
    }

    fn receiveIdentities(lane: *Lane, columns: std.EnumSet(Identity)) !void {
        if (columns.count() == 0) return;
        if (lane.engine.batches()) try lane.engine.receivePass();
        errdefer lane.engine.finishPass() catch {};
        var read: std.EnumArray(Identity, u64) = .initFill(0);
        inline for (comptime std.enums.values(Identity)) |column| if (columns.contains(column)) {
            const Ceiling = IdentityCeiling(column);
            const statement = try lane.engine.statementFor(Ceiling, false);
            defer lane.engine.endStatement(statement);
            if (@import("builtin").is_test) _ = @import("work_meter.zig").Inventory(Ceiling.text);
            const before = if (@import("builtin").is_test) try lane.engine.startMeter(statement) else 0;
            if (!(lane.engine.nextRow(statement) catch false)) return error.IdentityReadFailed;
            var row: Ceiling.Row = undefined;
            try lane.engine.decodeRow(Ceiling.Row, statement, &row, null);
            if (@import("builtin").is_test) try lane.engine.endMeter(Ceiling.text, statement, before);
            const reserved = if (column == .birth_id) row.reserved else 0;
            read.set(column, @max(row.mark orelse return error.IdentityReadFailed, row.ceiling, reserved) + 1);
        };
        try lane.engine.finishPass();
        const next = &lane.host.identities().next;
        if (lane.unit != null) {
            for (std.enums.values(Identity)) |column| _ = @atomicRmw(u64, next.getPtr(column), .Max, read.get(column), .monotonic);
        } else {
            for (std.enums.values(Identity)) |column| if (!columns.contains(column)) {
                read.set(column, next.get(column));
            };
            next.* = mergeReloaded(next.*, read, lane.host.lanes().len);
        }
        lane.shard.transaction.clearTaken();
        lane.engine.trackIssued(&lane.host.identities().next.values);
    }

    pub fn sendReload(executor: *BatchExecutor) !bool {
        const lane = executor.lane;
        return sendIdentities(lane, lane.shard.transaction.taken);
    }

    pub fn receiveReload(executor: *BatchExecutor) !void {
        if (executor.failure) |err| return err;
        const lane = executor.lane;
        try receiveIdentities(lane, lane.shard.transaction.taken);
    }

    pub fn startRollback(executor: *BatchExecutor, faults: Faults) write_batch.Undo {
        if (executor.lane.unit != null) executor.lane.recheckStanding(null);
        executor.lane.shard.touched.rolledBack();
        return .start(executor, executor.lane.shard.batch, faults.rollback_failure);
    }

    pub fn answered(executor: *BatchExecutor) bool {
        if (executor.failure != null) return true;
        return executor.lane.engine.answered() catch |err| {
            executor.failure = err;
            return true;
        };
    }

    pub fn awaitAnswer(executor: *BatchExecutor) void {
        executor.lane.engine.awaitAnswer() catch |err| {
            executor.failure = err;
        };
    }

    fn endTransaction(executor: *BatchExecutor) void {
        executor.lane.shard.transaction = .{};
    }

    pub const Begun = struct {
        plan: write_batch.FinishPlan,
        cut: ?Syncer.Cut,
        outcome: anyerror!void = {},
        started: bool = false,
    };

    pub fn beginGroup(executor: *BatchExecutor, offer: ?write_batch.Group, forced: CommitCause, closing: *GroupCommit) Begun {
        const lane = executor.lane;
        const plan: write_batch.FinishPlan = write_batch.finish(lane.shard.batch, offer);
        if (plan.result == .commit and lane.engine == .mysql) lane.engine.mysql.noteCommitCause(offer, forced);
        const cut: ?Syncer.Cut = if ((plan.result == .commit or (lane.unit != null and plan.before == .saved)) and lane.engine.batches()) lane.syncer.capture() else null;
        write_batch.beginFinish(executor, plan);
        var begun: Begun = .{ .plan = plan, .cut = cut };
        if (plan.result != .commit) return begun;
        if (lane.engine != .mysql) {
            begun.outcome = lane.engine.control(.commit);
            return begun;
        }
        closing.start(lane, executor.follow) catch |err| {
            begun.outcome = err;
            return begun;
        };
        begun.started = true;
        return begun;
    }

    pub fn endGroup(executor: *BatchExecutor, begun: Begun) bool {
        const lane = executor.lane;
        const finished = write_batch.endFinish(executor, begun.plan, begun.outcome);
        if (lane.unit != null and finished and (begun.plan.result == .commit or begun.plan.before == .saved)) lane.loss.redo_alone = false;
        if (finished) if (begun.cut) |cut| lane.landGroupTickets(cut);
        if (begun.plan.result != .hold) executor.endTransaction();
        lane.releaseBulkMemory(.batch_finished);
        return finished;
    }

    fn finishGroup(executor: *BatchExecutor, offer: ?write_batch.Group, forced: CommitCause) bool {
        var closing: GroupCommit = undefined;
        var begun: Begun = executor.beginGroup(offer, forced, &closing);
        if (begun.started) begun.outcome = transition.drive(EngineFailure!void, &closing);
        return executor.endGroup(begun);
    }

    pub fn finishFailure(executor: *BatchExecutor, err: anyerror) void {
        const lane = executor.lane;
        lane.forgetEmptyMail();
        const rolled_back = lane.engine == .mysql and lane.engine.mysql.rolledBackGroup();
        _ = @errorName(lane.classify(err));
        if (rolled_back) return;
        stderr.print("rui: Store batch commit failed: {s}{f}\n", .{ @errorName(err), lane.engine.lastError() });
    }

    pub fn announce(executor: *BatchExecutor) void {
        executor.lane.publish();
        const values = &executor.lane.shard.transaction;
        if (values.announce_control) executor.lane.host.controlCommitted();
        if (values.announce_peer) executor.lane.host.peerCommitted();
        for (values.admitted[0..values.admitted_len]) |*admission| admission.tell();
    }
};

pub const GroupCommit = struct {
    executor: BatchExecutor,
    survey: SurveyPass = undefined,
    delay: transition.Delay = .{},

    pub fn start(closing: *GroupCommit, lane: *Lane, follow: ?*Store.PreflightRead) !void {
        closing.* = .{ .executor = .{ .lane = lane, .follow = follow } };
        try lane.engine.mysql.queueCommit();
        closing.survey.prepare(lane, null, follow);
        lane.engine.sendPass() catch |err| {
            closing.executor.failure = err;
        };
        closing.delay.hold();
    }

    pub fn advance(closing: *GroupCommit) transition.Progress(EngineFailure!void) {
        if (closing.delay.pending() or !closing.answered()) return .pending;
        return .{ .done = closing.receive() };
    }

    pub fn answered(closing: *GroupCommit) bool {
        return closing.executor.answered();
    }

    pub fn awaitAnswer(closing: *GroupCommit) void {
        closing.executor.awaitAnswer();
    }

    fn receive(closing: *GroupCommit) EngineFailure!void {
        defer closing.survey.deinit();
        const lane = closing.executor.lane;
        if (closing.executor.failure == null) lane.engine.receivePass() catch |err| {
            closing.executor.failure = err;
        };
        if (closing.executor.failure == null) if (closing.survey.tail()) |reads| {
            _ = reads.step(reads.context);
        };
        lane.engine.finishPass() catch |err| {
            if (closing.executor.failure == null) closing.executor.failure = err;
        };
        closing.survey.complete(closing.executor.failure != null, closing.executor.follow);
        if (closing.executor.failure) |err| return err;
        if (@import("builtin").is_test and lane.unit != null) lane.hand_edits.left(lane.engine.totalChanges());
        if (lane.survey.kept == .fresh) lane.survey.kept = .ready;
    }
};

pub fn begin(lane: *Lane) !void {
    var executor: BatchExecutor = .{ .lane = lane };
    try write_batch.executeBegin(&executor, lane.shard.batch);
}

pub fn commit(lane: *Lane) !void {
    var executor: BatchExecutor = .{ .lane = lane };
    try write_batch.executeCommit(&executor, lane.shard.batch);
}

pub fn commitsWithWrites(lane: *Lane, comptime why: enum { asked, committing }) bool {
    const state = lane.shard.batch;
    const armed = lane.engine.commitArmed();
    if (!write_batch.maybeCommitsWithWrites(state, armed)) return false;
    const facts = lane.groupFacts();
    const inline_commit = write_batch.commitsWithWrites(state, armed, facts);
    if (why == .committing and inline_commit and lane.engine == .mysql) lane.engine.mysql.noteCommitCause(facts, .standalone);
    return inline_commit;
}

pub const SurveyPass = struct {
    lane: *Lane,
    carried: enum { none, dropped, carried },
    surveyed: bool,
    reads: store_access.Access(.survey, error{}),
    queued: readiness_domain.Ready.Queued,
    oracle_fits_tail: bool,
    oracle: readiness_domain.Oracle,

    pub fn prepare(pass: *SurveyPass, lane: *Lane, committed: ?*const rsql.HeadsRead, follow: anytype) void {
        const store = lane.host;
        const kept = &lane.survey;
        const surveyed = kept.asked != .never;
        pass.* = .{
            .lane = lane,
            .carried = .none,
            .surveyed = surveyed,
            .reads = .{ .lane = lane, .tail = true },
            .queued = .none,
            .oracle_fits_tail = false,
            .oracle = .{},
        };
        if (!surveyed and follow == null) return;
        pass.carried = .carried;
        kept.kept = .none;
        lane.engine.markTail();
        if (follow) |after| after.queue(&pass.reads);
        const ready = &lane.ready;
        if (surveyed and ready.trusted()) pass.queued = Store.catchUpReady(lane, &pass.reads, true, committed);
        pass.oracle_fits_tail = @import("builtin").is_test and surveyed and ready.trusted() and !lane.engine.batches() and lane.host.testing_oracles;
        if (@import("builtin").is_test) if (pass.oracle_fits_tail) {
            pass.oracle.queue(&pass.reads, store.servedSet(), kept.asked == .paused, kept.capacity, lane.home());
            pass.oracle.queueChecks(&pass.reads, &pass.queued);
        };
        if (pass.reads.failure != null) {
            lane.engine.dropTail();
            pass.carried = .dropped;
        }
    }

    pub fn tail(pass: *SurveyPass) ?store_access.Tail {
        return if (pass.carried == .carried) pass.reads.asTail() else null;
    }

    pub fn complete(pass: *SurveyPass, writer_failed: bool, follow: anytype) void {
        if (pass.carried != .carried) return;
        const self = pass.lane.host;
        const kept = &pass.lane.survey;
        const ready = &pass.lane.ready;
        if (writer_failed) return ready.distrust();
        if (pass.reads.failure) |err| {
            ready.distrust();
            if (pass.lane.engine.excusesFailure(err)) return;
            @as(anyerror!void, pass.lane.classify(err)) catch {};
            return;
        }
        if (follow) |after| after.followed();
        if (!pass.surveyed) return;
        if (@import("builtin").is_test) if (pass.oracle_fits_tail)
            pass.oracle.expectConsistent(&pass.queued) catch |err| std.debug.panic("the idle statements disagree with the ready set's facts: {s}", .{@errorName(err)});
        if (ready.trusted()) pass.lane.destination().settle(&pass.queued, self.servedSet());
        const answered = Store.readyKept(pass.lane, kept.asked == .paused, kept.capacity);
        if (pass.oracle_fits_tail and ready.trusted()) {
            if (@import("builtin").is_test)
                pass.oracle.expect(ready, answered, connection_pause.Gate.of(self.servedSet(), self.connectionPauses()), kept.capacity) catch |err| {
                    pass.oracle.report(ready, connection_pause.Gate.of(self.servedSet(), self.connectionPauses()), kept.capacity);
                    std.debug.panic("ready set disagrees with the survey: {s}", .{@errorName(err)});
                };
        }
        if (!ready.trusted()) return;
        const found = model_admission_domain.dispatchWork(answered);
        kept.core = found.core;
        kept.mcp = found.mcp;
        kept.bash = found.bash;
        kept.message = found.message;
        kept.tool_continuation = found.tool_continuation;
        kept.retry = found.retry;
        kept.retry_waiting = found.retry_waiting;
        kept.kept = .fresh;
    }

    pub fn deinit(pass: *SurveyPass) void {
        if (@import("builtin").is_test) pass.oracle.deinit();
        if (pass.carried != .none) pass.reads.deinit();
        pass.queued.discard();
    }
};

pub const Announcement = union(enum) {
    control,
    peer,
    message: struct { callback: Store.MessageCommitted, admission: Store.MessageAdmission },
    creation: struct { callback: Store.CreationCommitted, session: []const u8 },
};

pub fn announce(lane: *Lane, announcement: Announcement) void {
    const values = &lane.shard.transaction;
    const delayed = write_batch.defersAnnouncement(lane.shard.batch);
    const event: Admitted = switch (announcement) {
        .control => {
            if (delayed) values.announce_control = true else lane.host.controlCommitted();
            return;
        },
        .peer => {
            if (delayed) values.announce_peer = true else lane.host.peerCommitted();
            return;
        },
        .message => |message| .{
            .callback = .{ .message = message.callback },
            .session = message.admission.session[0..session_id.bytes].*,
            .admission_id = message.admission.admission_id,
            .from_peer = message.admission.from_peer,
        },
        .creation => |creation| .{
            .callback = .{ .creation = creation.callback },
            .session = creation.session[0..session_id.bytes].*,
            .admission_id = 0,
            .from_peer = false,
        },
    };
    if (!delayed) return event.tell();
    values.admitted[values.admitted_len] = event;
    values.admitted_len += 1;
}

pub fn transactionSecond(lane: *Lane) error{ClockReadFailed}!i64 {
    if (lane.shard.transaction.second != 0) return lane.shard.transaction.second;
    const second = std.math.cast(u32, @divFloor(try readUnixMilliseconds(lane.host.io), 1000)) orelse return error.ClockReadFailed;
    if (second == 0) return error.ClockReadFailed;
    if (lane.engine.inTransaction()) lane.shard.transaction.second = second;
    return second;
}

pub fn workspaceDigest(workspace: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(workspace, &digest, .{});
    return digest;
}

pub fn untouchedForTesting(lane: *Lane) ?change_ring.Id {
    if (!@import("builtin").is_test) @compileError("test-only check");
    var touched: change_ring.Touched = .{};
    for (lane.host.lanes()) |*other| touched.merge(&other.shard.touched);
    if (touched.everything) return null;
    return switch (lane.engine) {
        .sqlite => |*s| s.untouchedForTesting(&touched),
        .mysql => |*m| m.untouchedForTesting(&touched),
    };
}

fn clearTouchOracleForTesting(lane: *Lane) void {
    if (!@import("builtin").is_test) @compileError("test-only oracle");
    switch (lane.engine) {
        .sqlite => |*s| s.clearTouchOracleForTesting(),
        .mysql => |*m| m.clearTouchOracleForTesting(),
    }
}

pub fn fence(self: *Store, err: anytype) @TypeOf(err) {
    self.launchGate().fail();
    return err;
}

pub fn takeEnteredForTesting(self: *Store) std.EnumSet(EntryPoint) {
    var entered: std.EnumSet(EntryPoint) = .empty;
    for (self.lanes()) |*lane| {
        entered.setUnion(lane.entered);
        lane.entered = .empty;
    }
    return entered;
}

pub fn deriveHeadsForTesting(self: *Store, sessions: []const change_ring.Id, heads: []?@import("../session_state.zig").State) !void {
    const lane = self.testingLane();
    const entry = try enterFixture(lane, .none);
    defer entry.release();
    var a: ReadAccess = .open(&entry);
    defer a.deinit();
    const session_facts = @import("domain/session_facts.zig");
    var derived: session_facts.Derived(session_facts.batch) = undefined;
    derived.queue(&a, sessions);
    try entry.finish(Ordinary.none, a.run());
    for (heads[0..sessions.len], 0..) |*head, at| head.* = derived.head(at);
}

pub fn readSessionForTesting(self: *Store, session_ref: []const u8) !?CurrentConfiguration {
    const lane = self.testingLane();
    const entry = try enterFixture(lane, .none);
    defer entry.release();
    var a: ReadAccess = .open(&entry);
    defer a.deinit();
    var current: CurrentConfiguration = .{};
    var found: Found = undefined;
    configuration_domain.readSaved(&a, session_ref, &current, &found);
    try entry.finish(Ordinary.none, a.run());
    if (!found.get()) return null;
    try entry.finish(Ordinary.none, configuration_domain.checkSaved(&current));
    return current;
}

pub fn activityPageForTesting(self: *Store, request: activity_read.ActivityPage) !activity_facts.Page {
    var page: activity_facts.Page = undefined;
    try self.activityPage(&request, &page);
    return page;
}

pub const Identity = enum { turn_id, operation_id, action_id, content_id, birth_id, command_seq, admission_id, tool_record_id, tool_set_id, inbox_id, outbox_id };
comptime {
    const values = std.enums.values(Identity);
    if (values.len != store_schema.issued_identities.len) @compileError("Identity and the store row's marks differ: a new identity is a Store format step");
    for (values, store_schema.issued_identities) |column, issued| if (!std.mem.eql(u8, @tagName(column), issued.column))
        @compileError("Identity and the store row's marks differ: a new identity is a Store format step");
}

pub const SavedHostToolSet = struct {
    records: []tool_record.Record,
    digests: [][32]u8,
    unavailable: []Unavailable,
    texts: []u8,

    pub const Unavailable = packed struct { description: bool = false, input_schema: bool = false };

    pub fn toolSet(self: *const SavedHostToolSet) tool_record.HostToolSet {
        return .{ .records = self.records, .digests = self.digests };
    }

    pub fn deinit(self: *SavedHostToolSet, allocator: std.mem.Allocator) void {
        allocator.free(self.records);
        allocator.free(self.digests);
        allocator.free(self.unavailable);
        allocator.free(self.texts);
        self.* = undefined;
    }
};

pub const HostTools = struct {
    verified_builtins: bool,
    member_count: usize = tool_record.built_in_tool_set.records.len,
    unavailable: tool_record.UnavailableServers = .{},
    set_id: u64,
};

const HostValues = struct {
    next: std.EnumArray(Identity, u64),
    app_call_waits: std.atomic.Value(u64) = .init(1),
};

const Survey = packed struct(u16) {
    asked: enum(u2) { never, running, paused } = .never,
    kept: enum(u2) { none, fresh, ready } = .none,
    core: bool = false,
    mcp: bool = false,
    bash: bool = false,
    message: bool = false,
    tool_continuation: bool = false,
    retry: bool = false,
    retry_waiting: bool = false,
    capacity: action_domain.Capacity = .{ .free_credit = .none, .mcp_open = false },
    _: u1 = 0,

    fn answers(survey: Survey, asked: @FieldType(Survey, "asked"), capacity: action_domain.Capacity, fenced: bool) ?DispatchWork {
        if (survey.kept != .ready or survey.asked != asked or fenced) return null;
        if (!std.meta.eql(survey.capacity.workInput(), capacity.workInput())) return null;
        return .{ .core = survey.core, .mcp = survey.mcp, .bash = survey.bash, .message = survey.message, .tool_continuation = survey.tool_continuation, .retry = survey.retry, .retry_waiting = survey.retry_waiting };
    }
};

test "damaged content distinguishes missing stored bytes from engine failures" {
    const Case = struct { err: anyerror, resolved: bool, lookup: bool = false };
    for ([_]Case{
        .{ .err = error.CorruptStore, .resolved = true, .lookup = true },
        .{ .err = error.ContentNotFound, .resolved = true },
        .{ .err = error.ContentIsParts, .resolved = true, .lookup = true },
        .{ .err = error.StatementFailed, .resolved = false },
        .{ .err = error.ContentReadFailed, .resolved = false },
        .{ .err = error.StoreConnectionLost, .resolved = false },
        .{ .err = error.CanonicalStorageFull, .resolved = false },
    }) |case| {
        try std.testing.expectEqual(case.resolved, sessionDamaged(Ordinary.none, case.err));
        try std.testing.expectEqual(case.lookup, sessionDamaged(Ordinary.content, case.err));
    }
}

test "standing launches are walked only for a message or a control, and each one a held Session receives is found" {
    const fixtures = @import("testing.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try fixtures.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const lane = storage.bind();
    lane.shard.touched = .{};
    defer {
        lane.inbox.protected.deinit(std.heap.page_allocator);
        lane.inbox.protected = .empty;
    }
    const held = [_]change_ring.Id{ "held00".*, "held01".*, "held02".*, "held03".* };
    const unrelated: change_ring.Id = "other0".*;
    const Arrival = enum { staged, recorded, forgotten, before_authorize, before_successor };
    const Sent = enum { message, control };
    const arrive = struct {
        fn run(store: *Store, on: *Lane, session: *const change_ring.Id, kind: ?Sent, where: Arrival) void {
            var touched: change_ring.Touched = .{};
            touched.touch(session, 1);
            if (kind) |marked| touched.mark(session, .{ .messaged = marked == .message, .controlled = marked == .control });
            if (where == .staged) {
                on.staged += 1;
                on.outbox.stage(&touched, on.staged);
                return;
            }
            const changes = store.lockChanges();
            defer store.unlockChanges();
            changes.record(changes.newest + 1, &touched, null);
            if (where == .forgotten) changes.forget(changes.newest);
        }
    }.run;
    const bindingOf = struct {
        fn run(session: change_ring.Id) attempt.ActionAttemptBinding {
            return .{ .session = session, .turn_id = 1, .parent_operation_id = 1, .action_id = 1 };
        }
    }.run;
    const authorizeHeld = struct {
        fn run(on: *Lane, session: change_ring.Id, watch_generation: u64) !void {
            try on.inbox.protected.put(std.heap.page_allocator, .{ .session = session }, null);
            on.authorize(.{
                .permit = .{ .binding = bindingOf(session) },
                .watch = @as(?attempt.Watch, .{ .session = session, .generation = watch_generation, .staged = on.staged }),
            });
        }
    }.run;
    for (held) |session| try authorizeHeld(lane, session, lane.host.recordedGeneration());
    try std.testing.expect(lane.changedLaunch() == null);
    for (0..3) |_| {
        arrive(&storage, lane, &unrelated, null, .recorded);
        arrive(&storage, lane, &held[0], null, .staged);
        arrive(&storage, lane, &unrelated, .message, .recorded);
        arrive(&storage, lane, &unrelated, .control, .staged);
        const before = storage.testing_standing_checks;
        try std.testing.expect(lane.changedLaunch() == null);
        try std.testing.expectEqual(before, storage.testing_standing_checks);
        try std.testing.expectEqual(storage.recordedGeneration(), lane.inbox.cut.generation);
        try std.testing.expectEqual(lane.staged, lane.inbox.cut.staged);
        lane.outbox.discard();
    }
    for ([_]Arrival{ .staged, .recorded, .forgotten, .before_authorize, .before_successor }) |where| for ([_]Sent{ .message, .control }) |kind| {
        errdefer std.debug.print("{t} {t}\n", .{ kind, where });
        const session = held[2];
        const watched = storage.recordedGeneration();
        const late = where == .before_authorize or where == .before_successor;
        if (where == .before_authorize) lane.finishAttempt(.of(bindingOf(session)), null);
        arrive(&storage, lane, &session, kind, if (late) .recorded else where);
        if (where == .before_authorize) {
            try std.testing.expect(lane.changedLaunch() == null);
            try authorizeHeld(lane, session, watched);
        }
        if (where == .before_successor) {
            while (lane.changedLaunch()) |check| lane.checkedLaunch(check);
            lane.finishAttempt(.of(bindingOf(session)), .{ .binding = .of(bindingOf(session)), .watch = .{ .session = session, .generation = watched, .staged = lane.staged }, .ticket = Store.requestTicket(lane, true).? });
        }
        var found: usize = 0;
        while (lane.changedLaunch()) |check| : (found += 1) {
            try std.testing.expect(found < held.len);
            if (where != .forgotten) try std.testing.expectEqual(session, check.binding.session());
            if (where == .staged) lane.outbox.discard();
            lane.checkedLaunch(check);
        }
        try std.testing.expectEqual(@as(usize, if (where == .forgotten) held.len else 1), found);
        try std.testing.expect(!lane.inbox.scan);
    };
}

test "only the last recovered lane releases the launch veto" {
    var gate: RecoveryGate = .{};
    gate.block(std.testing.io, 0);
    gate.block(std.testing.io, 1);
    try std.testing.expect(!gate.resolve(0));
    try std.testing.expect(!gate.resolve(0));
    try std.testing.expectEqual(.recovering, gate.state());
    try std.testing.expect(gate.resolve(1));
    try std.testing.expect(!gate.resolve(1));
    try std.testing.expectEqual(.ready, gate.state());
    gate.block(std.testing.io, 0);
    gate.fail();
    gate.block(std.testing.io, 1);
    try std.testing.expect(!gate.resolve(0));
    try std.testing.expect(!gate.resolve(1));
    try std.testing.expectEqual(.fenced, gate.state());
}

test "corpus damage distinguishes unavailable Session rows, visitor stops and engine failures" {
    const Case = struct { result: anyerror!void, failure: ?anyerror = null, expected: anyerror!CorpusVisit };
    for ([_]Case{
        .{ .result = {}, .expected = .visited },
        .{ .result = error.CorpusWitnessRead, .expected = .visited },
        .{ .result = error.CorpusQuantum, .expected = .unfinished },
        .{ .result = error.ContentNotFound, .expected = .damaged },
        .{ .result = error.RangeOutOfBounds, .expected = .damaged },
        .{ .result = error.ContentIsParts, .expected = .damaged },
        .{ .result = error.OutOfMemory, .expected = error.OutOfMemory },
        .{ .result = error.CorruptStore, .expected = .damaged },
        .{ .result = error.CorruptStore, .failure = error.CorruptStore, .expected = .damaged },
        .{ .result = error.CorruptStore, .failure = error.StatementFailed, .expected = error.StatementFailed },
        .{ .result = error.StatementPrepareFailed, .expected = error.StatementPrepareFailed },
        .{ .result = error.ContentReadFailed, .expected = error.ContentReadFailed },
        .{ .result = error.CanonicalStorageFull, .expected = error.CanonicalStorageFull },
        .{ .result = error.InvalidCorpusProgress, .expected = .foreign_progress },
    }) |case| {
        try std.testing.expectEqual(case.expected, CorpusVisit.of(case.result, case.failure));
    }
}

test "only the failed lane's connection can defer fencing or request a rewind" {
    var storage: Store = undefined;
    try storage.initKindForTesting(std.testing.io, .sqlite);
    defer storage.deinitKindForTesting();
    const state = try std.testing.allocator.create(Mysql.State);
    defer std.testing.allocator.destroy(state);
    state.* = .{ .connection = undefined, .login = .{ .address = .unix_socket, .deadline_ms = 1 }, .armed = true, .rerunnable = true, .failure = error.StoreConnectionLost };
    const other = try std.testing.allocator.create(Lane);
    defer std.testing.allocator.destroy(other);
    other.* = .{ .host = &storage, .index = 0, .engine = .{ .mysql = .{ .state = state } }, .syncer = Store.laneSyncer(other, std.testing.io) };
    const entry: Entry = .{ .lane = other, .trace = .none, .changes = 0 };
    const lost: EngineFailure!void = error.StoreConnectionLost;
    try std.testing.expectError(error.StoreConnectionLost, entry.finish(Ordinary.none, lost));
    try std.testing.expect(!storage.isFenced() and !storage.redoPending());
    state.armed = false;
    try std.testing.expectError(error.StoreConnectionLost, entry.finish(Ordinary.none, lost));
    try std.testing.expect(!storage.isFenced() and storage.redoPending());
    const local: Entry = .{ .lane = storage.testingLane(), .trace = .none, .changes = 0 };
    try std.testing.expectError(error.StoreConnectionLost, local.finish(Ordinary.none, lost));
    try std.testing.expect(storage.isFenced() and !storage.redoPending());
}

test "the published prefix stops at the oldest unproven lane write" {
    const untouched = [_]Proof{.{ .written = 0, .covered = 0 }};
    const proven_one = [_]Proof{.{ .written = 5, .covered = 5 }};
    const behind_one = [_]Proof{.{ .written = 6, .covered = 5 }};
    const a3_0_b5_5 = [_]Proof{ .{ .written = 3, .covered = 0 }, .{ .written = 5, .covered = 5 } };
    const a3_3_b5_5 = [_]Proof{ .{ .written = 3, .covered = 3 }, .{ .written = 5, .covered = 5 } };
    const a3_3_b5_4 = [_]Proof{ .{ .written = 3, .covered = 3 }, .{ .written = 5, .covered = 4 } };
    const a0_b4_2 = [_]Proof{ .{ .written = 0, .covered = 0 }, .{ .written = 4, .covered = 2 } };
    const cases = [_]struct { newest: u64, proofs: []const Proof, want: u64 }{
        .{ .newest = 7, .proofs = &untouched, .want = 7 },
        .{ .newest = 5, .proofs = &proven_one, .want = 5 },
        .{ .newest = 6, .proofs = &behind_one, .want = 5 },
        .{ .newest = 5, .proofs = &a3_0_b5_5, .want = 0 },
        .{ .newest = 5, .proofs = &a3_3_b5_5, .want = 5 },
        .{ .newest = 5, .proofs = &a3_3_b5_4, .want = 4 },
        .{ .newest = 4, .proofs = &a0_b4_2, .want = 2 },
    };
    for (cases) |case| try std.testing.expectEqual(case.want, provenPrefix(case.newest, case.proofs));
}

test "L1 L06 identity reload takes the read mark on one lane and the max per column across lanes" {
    const Next = std.EnumArray(Identity, u64);
    var current: Next = .initFill(10);
    current.set(.turn_id, 3);
    current.set(.birth_id, 20);
    var read: Next = .initFill(7);
    read.set(.birth_id, 12);
    read.set(.operation_id, 15);
    var max_all: Next = .initFill(10);
    max_all.set(.turn_id, 7);
    max_all.set(.birth_id, 20);
    max_all.set(.operation_id, 15);
    const cases = [_]struct { lanes: usize, want: Next }{
        .{ .lanes = 1, .want = read },
        .{ .lanes = 2, .want = max_all },
        .{ .lanes = 3, .want = max_all },
    };
    for (cases) |case| {
        const got = mergeReloaded(current, read, case.lanes);
        try std.testing.expectEqualSlices(u64, &case.want.values, &got.values);
    }
}

test "a commit advances only the lanes whose chats it touched" {
    var stamps = [_]u64{ 0, 0, 0 };
    var empty: change_ring.Touched = .{};
    advanceRecorded(&stamps, 1, &empty, 5);
    try std.testing.expectEqualSlices(u64, &.{ 0, 5, 0 }, &stamps);
    var everything: change_ring.Touched = .{ .everything = true };
    advanceRecorded(&stamps, 1, &everything, 6);
    try std.testing.expectEqualSlices(u64, &.{ 6, 6, 6 }, &stamps);
    const id: change_ring.Id = "k7m2qx".*;
    const home = store_slice.home(&id, 3);
    var one: change_ring.Touched = .{};
    one.touch(&id, 1);
    advanceRecorded(&stamps, 0, &one, 7);
    for (stamps, 0..) |stamp, i| try std.testing.expectEqual(if (i == 0 or i == home) @as(u64, 7) else 6, stamp);
}

test "L1 L13b a Host opens every compiled lane on MySQL and one on SQLite" {
    try std.testing.expectEqual(K, hostLanes(true));
    try std.testing.expectEqual(@as(u8, 1), hostLanes(false));
}

test "dispatch wake registrations share commits, own lane completions and detach in either order" {
    for (0..2) |first| {
        var storage: Store = .{ .mail = undefined, .io = std.testing.io, .selector = .{}, .changes = try createRing(@min(K, 2)) };
        defer destroyRing(storage.changes);
        const active = storage.lanes();
        for (active, 0..) |*lane, index| {
            lane.* = .{ .host = &storage, .index = @intCast(index), .engine = .{ .sqlite = undefined }, .syncer = Store.laneSyncer(lane, storage.io) };
        }
        var wakes: [2]DispatchWake = .{ .{}, .{} };
        var registrations: [2]Store.DispatchRegistration = undefined;
        storage.attachDispatch(&registrations[0], active[0..1], wakes[0].sender());
        storage.attachDispatch(&registrations[1], active[1..], wakes[1].sender());
        for (active) |*lane| storage.launchGate().block(storage.io, lane.index);
        for (active, 1..) |*lane, count| {
            lane.resolveLoss();
            for (&wakes) |*wake| {
                try std.testing.expectEqual(count == active.len, wake.isSet());
                wake.reset();
            }
            lane.resolveLoss();
            try std.testing.expect(!wakes[0].isSet() and !wakes[1].isSet());
        }
        storage.peerCommitted();
        for (&wakes) |*wake| {
            try std.testing.expect(wake.isSet());
            wake.reset();
        }
        _ = Store.recordCommit(&active[0], &change_ring.Touched{ .everything = true }, null);
        for (&wakes) |*wake| {
            try std.testing.expect(wake.isSet());
            wake.reset();
        }
        for (active, 0..) |*lane, index| {
            Store.landedWoken(lane);
            try std.testing.expect(wakes[index].isSet() and !wakes[1 - index].isSet());
            wakes[index].reset();
            _ = lane.syncer.askHeld();
            lane.landGroupTickets(lane.syncer.capture());
            try std.testing.expect(wakes[index].isSet() and !wakes[1 - index].isSet());
            wakes[index].reset();
        }
        try std.testing.expectEqual(error.StoreFenced, fence(&storage, error.StoreFenced));
        Store.landedWoken(&active[0]);
        for (&wakes) |*wake| {
            try std.testing.expect(wake.isSet());
            wake.reset();
        }
        storage.detachDispatch(&registrations[first]);
        storage.peerCommitted();
        try std.testing.expect(!wakes[first].isSet() and wakes[1 - first].isSet());
        wakes[1 - first].reset();
        storage.detachDispatch(&registrations[1 - first]);
        storage.peerCommitted();
        try std.testing.expect(!wakes[0].isSet() and !wakes[1].isSet());
    }
}

test "L1 L14 lanes returns the active lanes only" {
    var storage: Store = undefined;
    try storage.initKindForTesting(std.testing.io, .sqlite);
    defer storage.deinitKindForTesting();
    try std.testing.expectEqual(1, storage.lanes().len);
    try std.testing.expectEqual(K, @typeInfo(@FieldType(OutOfLine, "lanes")).array.len);
}

test "a ticket is decided by its own lane's syncer, so equal serials on two lanes never answer for each other" {
    const Landed = @import("syncer.zig").Landed;
    const Quiet = struct {
        fn durable(_: *anyopaque, _: u64) void {}
        fn failed(_: *anyopaque, _: anyerror) void {}
        fn woken(_: *anyopaque) void {}
    };
    var context: u8 = 0;
    const landed: Landed = .{ .context = &context, .durable = Quiet.durable, .failed = Quiet.failed, .woken = Quiet.woken };
    const first_ticket: Ticket = .{ .lane = 0, .serial = 1 };
    const second_ticket: Ticket = .{ .lane = 1, .serial = 1 };

    {
        var first: Syncer = .init(std.testing.io, landed);
        var second: Syncer = .init(std.testing.io, landed);
        var syncers = [_]*Syncer{ &first, &second };
        try std.testing.expectEqual(@as(Serial, 1), first.askHeld());
        try std.testing.expectEqual(@as(Serial, 1), second.askHeld());
        first.landGroup(first.capture(), null);
        try std.testing.expectEqual(TicketState.durable, ticketStateIn(&syncers, first_ticket, false, null));
        try std.testing.expectEqual(TicketState.pending, ticketStateIn(&syncers, second_ticket, false, null));
        try std.testing.expectEqual(TicketState.lost, ticketStateIn(&syncers, second_ticket, true, null));
        try std.testing.expectEqual(TicketState.durable, ticketStateIn(&syncers, first_ticket, true, null));
    }
    {
        var first: Syncer = .init(std.testing.io, landed);
        var second: Syncer = .init(std.testing.io, landed);
        var syncers = [_]*Syncer{ &first, &second };
        try std.testing.expectEqual(@as(Serial, 1), first.askHeld());
        try std.testing.expectEqual(@as(Serial, 1), second.askHeld());
        second.landGroup(second.capture(), null);
        try std.testing.expectEqual(TicketState.pending, ticketStateIn(&syncers, first_ticket, false, null));
        try std.testing.expectEqual(TicketState.durable, ticketStateIn(&syncers, second_ticket, false, null));
    }
    {
        var first: Syncer = .init(std.testing.io, landed);
        var second: Syncer = .init(std.testing.io, landed);
        defer second.stop();
        var syncers = [_]*Syncer{ &first, &second };
        try std.testing.expectEqual(@as(Serial, 1), first.askHeld());
        try std.testing.expectEqual(@as(Serial, 1), second.askHeld());
        try second.giveUpAsked();
        try std.testing.expectEqual(TicketState.redone, ticketStateIn(&syncers, second_ticket, false, null));
        try std.testing.expectEqual(TicketState.redone, ticketStateIn(&syncers, second_ticket, true, null));
        try std.testing.expectEqual(TicketState.pending, ticketStateIn(&syncers, first_ticket, false, null));
        first.landGroup(first.capture(), null);
        try std.testing.expectEqual(TicketState.durable, ticketStateIn(&syncers, first_ticket, false, null));
        try std.testing.expectEqual(TicketState.redone, ticketStateIn(&syncers, second_ticket, false, null));
    }
}

const TurnWant = struct {
    model: bool,
    bash: bool,
    core: bool,
    action: bool,
    retry: bool,

    fn expect(want: TurnWant, lane: *const Lane) !void {
        try std.testing.expectEqual(want.model, lane.eligible(.model));
        try std.testing.expectEqual(want.bash, lane.eligible(.bash));
        try std.testing.expectEqual(want.core, lane.eligible(.core));
        try std.testing.expectEqual(want.action, lane.eligible(.action));
        try std.testing.expectEqual(want.retry, lane.eligible(.retry));
    }
};

fn turnRow(kind: ?ready_set.Lane) ready_set.Readiness {
    var actions: std.enums.EnumArray(ready_set.Lane, ?ready_set.Action) = .initFill(null);
    if (kind) |lane| actions.set(lane, .{ .key = 1, .gone = false });
    return .{ .provider = 0, .actions = actions };
}

test "L1 S7a a ticket set is lost over redone over pending over durable" {
    const order = [_]TicketState{ .durable, .pending, .redone, .lost };
    for (order, 0..) |acc, a| for (order, 0..) |next, b|
        try std.testing.expectEqual(order[@max(a, b)], foldTicketState(acc, next));
}

test "L1 S7f a command lookup goes to the lane that homes its creation: the key for a root, the target for an explicit Session" {
    const keys = [_][]const u8{ "root-a", "root-b", "k7", "" };
    const sessions = [_]change_ring.Id{ "s7f000".*, "s7f001".*, "s7f002".*, "s7f003".* };
    var routes_differ = false;
    for ([_]u8{ 1, 2, 4, 16 }) |count| {
        for (keys) |key| {
            const root_home = commandHome(key, "", count);
            try std.testing.expectEqual(store_slice.homeOfKey(key, count), root_home);
            try std.testing.expect(root_home < count);
            try std.testing.expectEqual(0, commandHome(key, "short", count));
            for (&sessions) |*session| {
                const session_home = store_slice.home(session, count);
                try std.testing.expectEqual(session_home, commandHome(key, session, count));
                try std.testing.expect(commandHome(key, session, count) < count);
                if (count == 1) try std.testing.expectEqual(0, commandHome(key, session, count));
                if (count == 4 and root_home != session_home) routes_differ = true;
            }
        }
    }
    try std.testing.expect(routes_differ);
}

test "L1 W2a eligible answers each request from a trusted and current lane's ready set" {
    var storage: Store = undefined;
    try storage.initKindForTesting(std.testing.io, .sqlite);
    defer storage.deinitKindForTesting();
    const lane = storage.bind();
    const session: change_ring.Id = "w2aone".*;
    const cases = [_]struct { row: ?ready_set.Readiness, want: TurnWant }{
        .{ .row = null, .want = .{ .model = false, .bash = false, .core = false, .action = false, .retry = true } },
        .{ .row = .{ .provider = 0, .message = 1 }, .want = .{ .model = true, .bash = false, .core = false, .action = false, .retry = true } },
        .{ .row = turnRow(.bash), .want = .{ .model = false, .bash = true, .core = false, .action = false, .retry = true } },
        .{ .row = turnRow(.core), .want = .{ .model = false, .bash = false, .core = true, .action = true, .retry = true } },
        .{ .row = turnRow(.local), .want = .{ .model = false, .bash = false, .core = true, .action = true, .retry = true } },
        .{ .row = turnRow(.mcp), .want = .{ .model = false, .bash = false, .core = true, .action = true, .retry = true } },
        .{ .row = .{ .provider = 0, .declined = 1 }, .want = .{ .model = false, .bash = false, .core = true, .action = true, .retry = true } },
    };
    for (cases) |case| {
        lane.ready.through = lane.recorded;
        defer lane.ready.deinit();
        if (case.row) |row| try lane.ready.set.apply(std.testing.allocator, session, row);
        try case.want.expect(lane);
    }
}

test "L1 W2a an untrusted or stale lane is eligible for every request" {
    var storage: Store = undefined;
    try storage.initKindForTesting(std.testing.io, .sqlite);
    defer storage.deinitKindForTesting();
    const lane = storage.bind();
    defer lane.ready.deinit();
    const session: change_ring.Id = "w2atwo".*;
    const all: TurnWant = .{ .model = true, .bash = true, .core = true, .action = true, .retry = true };
    try lane.ready.set.apply(std.testing.allocator, session, turnRow(.bash));
    try all.expect(lane);
    lane.ready.through = lane.recorded;
    lane.ready.held = true;
    try all.expect(lane);
    lane.ready.held = false;
    lane.ready.through = lane.recorded + 1;
    try all.expect(lane);
}

test "L1 W2a at one lane turnLane is always the bound lane whatever the ready sets hold" {
    var storage: Store = undefined;
    try storage.initKindForTesting(std.testing.io, .sqlite);
    defer storage.deinitKindForTesting();
    const lane = storage.bind();
    const session: change_ring.Id = "w2athr".*;
    const rows = [_]?ready_set.Readiness{ null, turnRow(.bash), turnRow(.core) };
    for (rows) |row| {
        lane.ready.through = lane.recorded;
        defer lane.ready.deinit();
        if (row) |ready| try lane.ready.set.apply(std.testing.allocator, session, ready);
        for (std.enums.values(Store.TurnRequest)) |request| {
            try std.testing.expectEqual(lane, storage.turnLane(request));
            storage.turnServed(lane);
        }
    }
}

test "L1 L13b a SQLite Store refuses more than one lane and creates no database file" {
    const opening = @import("opening.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_length];
    var database_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const database = try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite3", .{root});
    var storage: Store = undefined;
    try std.testing.expectError(error.UnsupportedStoreLanes, opening.openTarget(&storage, io, .{ .sqlite = database }, root, .{ .lanes = 2 }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "store.sqlite3", .{}));
}

test "L1 L13b zero lanes is refused before a SQLite Store opens or creates its database file" {
    const opening = @import("opening.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var root_buffer: [store_path.max_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_length];
    var database_buffer: [store_path.max_bytes + 32]u8 = undefined;
    const database = try std.fmt.bufPrint(&database_buffer, "{s}/store.sqlite3", .{root});
    var storage: Store = undefined;
    try std.testing.expectError(error.UnsupportedStoreLanes, opening.openTarget(&storage, io, .{ .sqlite = database }, root, .{ .lanes = 0 }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "store.sqlite3", .{}));
}

test "a savepoint rollback leaves another executor's second, identities, touched Sessions and announcements intact" {
    const Notice = struct {
        calls: usize = 0,
        fn receive(context: *anyopaque, session: []const u8) void {
            const notice: *@This() = @ptrCast(@alignCast(context));
            std.debug.assert(std.mem.eql(u8, session, "second"));
            notice.calls += 1;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try @import("testing.zig").testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const first = storage.testingLane();
    const second = try std.testing.allocator.create(Lane);
    defer std.testing.allocator.destroy(second);
    second.* = .{ .host = &storage, .index = 1, .count = 2, .engine = undefined, .syncer = Store.laneSyncer(second, std.testing.io) };
    var a: BatchExecutor = .{ .lane = first };
    var b: BatchExecutor = .{ .lane = second };
    try write_batch.executeStart(&a, .none);
    try begin(first);
    try commit(first);
    try begin(first);
    _ = try takeIdentity(first, .content_id);
    first.shard.touched.touch("firsta", 1);
    var undo = a.startRollback(.{});

    b.apply(.{ .open = .{ .savepoint = true, .outlived = false } });
    second.shard.transaction = .{ .second = 42, .taken = .initOne(.action_id) };
    second.shard.touched.touch("second", 2);
    var notice: Notice = .{};
    announce(second, .{ .creation = .{ .callback = .{ .context = &notice, .call = Notice.receive }, .session = "second" } });
    while (try undo.advance(&a)) a.awaitAnswer();
    try std.testing.expect(a.finishGroup(null, .explicit_close));
    try std.testing.expect(first.shard.touched.everything);
    try std.testing.expectEqual(0, notice.calls);
    try std.testing.expect(second.shard.batch.open.savepoint);
    try std.testing.expectEqual(42, try transactionSecond(second));
    try std.testing.expect(second.shard.transaction.taken.eql(.initOne(.action_id)));
    try std.testing.expectEqualStrings("second", &second.shard.touched.listed()[0].session);
    b.announce();
    try std.testing.expectEqual(1, notice.calls);
}

test "a kept survey answers dispatch again only when it is ready, was asked the same way with the same work capacity, and the Store is not fenced" {
    const one: action_domain.Capacity = .{ .free_credit = .one, .mcp_open = true };
    const kept: Survey = .{ .asked = .running, .kept = .ready, .core = true, .retry_waiting = true, .capacity = one };
    const work: DispatchWork = .{ .core = true, .mcp = false, .bash = false, .message = false, .tool_continuation = false, .retry = false, .retry_waiting = true };
    var fresh = kept;
    fresh.kept = .fresh;
    var unkept = kept;
    unkept.kept = .none;
    var never = kept;
    never.asked = .never;
    var broke = kept;
    broke.capacity = .{ .free_credit = .none, .mcp_open = true };
    const Row = struct { survey: Survey, asked: @FieldType(Survey, "asked") = .running, capacity: action_domain.Capacity = one, fenced: bool = false, want: ?DispatchWork };
    for ([_]Row{
        .{ .survey = kept, .want = work },
        .{ .survey = broke, .capacity = .{ .free_credit = .none, .mcp_open = false, .bash_open = false }, .want = work },
        .{ .survey = kept, .capacity = .{ .free_credit = .multiple, .mcp_open = true }, .want = null },
        .{ .survey = kept, .capacity = .{ .free_credit = .one, .mcp_open = false }, .want = null },
        .{ .survey = kept, .capacity = .{ .free_credit = .one, .mcp_open = true, .bash_open = false }, .want = null },
        .{ .survey = kept, .asked = .paused, .want = null },
        .{ .survey = kept, .fenced = true, .want = null },
        .{ .survey = fresh, .want = null },
        .{ .survey = unkept, .want = null },
        .{ .survey = never, .want = null },
    }) |row| try std.testing.expectEqual(row.want, row.survey.answers(row.asked, row.capacity, row.fenced));
}

const Admitted = struct {
    callback: union(enum) { message: Store.MessageCommitted, creation: Store.CreationCommitted },
    session: [session_id.bytes]u8,
    admission_id: u64,
    from_peer: bool,

    fn tell(self: *const Admitted) void {
        switch (self.callback) {
            .message => |callback| callback.call(callback.context, .{ .session = &self.session, .admission_id = self.admission_id, .from_peer = self.from_peer }),
            .creation => |callback| callback.call(callback.context, &self.session),
        }
    }
};

pub fn takeIdentity(lane: *Lane, comptime column: Identity) error{ IdentityExhausted, IdentityOutsideTransaction }!u64 {
    if (!lane.engine.inTransaction()) return error.IdentityOutsideTransaction;
    const counter = lane.host.identities().next.getPtr(column);
    const value = if (lane.unit != null) @atomicRmw(u64, counter, .Add, 1, .monotonic) else counter.*;
    if (value > std.math.maxInt(i64)) return error.IdentityExhausted;
    if (lane.unit == null) counter.* = value + 1;
    lane.shard.transaction.taken.insert(column);
    return value;
}

pub fn reloadIdentitiesForTesting(lane: *Lane) !void {
    try BatchExecutor.loadIdentities(lane);
}

fn IdentityCeiling(comptime column: Identity) type {
    @setEvalBranchQuota(400_000);
    const name = @tagName(column);
    const issued = store_schema.issued_identities[@backingInt(column)];
    const reservation = if (column == .birth_id) ",(SELECT coalesce(max(birth_id),0) FROM birth_reservation) AS reserved" else "";
    return rsql.Read(.{
        .sql = "SELECT coalesce(max(" ++ name ++ "),0) AS ceiling,(SELECT max(m." ++ issued.mark() ++ ") FROM store_lane m) AS mark" ++ reservation ++ " FROM " ++ issued.table,
        .Args = struct {},
        .Row = if (column == .birth_id) struct { ceiling: u64, mark: ?u64, reserved: u64 } else struct { ceiling: u64, mark: ?u64 },
        .cardinality = .one,
    });
}

pub const IdentityMarks = rsql.Write(.{
    .sql = blk: {
        var sql: []const u8 = "UPDATE store_lane SET ";
        for (store_schema.issued_identities, 1..) |issued, slot| sql = sql ++ (if (slot == 1) "" else ",") ++ issued.mark() ++ std.fmt.comptimePrint("=?{d}", .{slot});
        break :blk sql ++ " WHERE lane=0";
    },
    .Args = blk: {
        const names = std.meta.fieldNames(Identity);
        break :blk @Struct(.auto, null, names, &@splat(u64), &@splat(.{}));
    },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub fn rollbackAfterError(lane: *Lane, faults: Faults) !void {
    var executor: BatchExecutor = .{ .lane = lane };
    var undo = executor.startRollback(faults);
    while (try undo.advance(&executor)) executor.awaitAnswer();
}

pub fn readUnixMilliseconds(io: std.Io) !i64 {
    const value = std.Io.Clock.real.now(io).toMilliseconds();
    if (value <= 0) return error.ClockReadFailed;
    return value;
}
