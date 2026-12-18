const Evidence = @import("../../diagnostic.zig").Evidence;
const facts_writer = @import("diagnostic.zig");
const peer = @import("peer.zig");
const session_id = @import("../../session_id.zig");
const compaction_writer = @import("compaction_writer.zig");
const std = @import("std");
const change_ring = @import("../../change_ring.zig");
const history_totals = @import("../../history_totals.zig");
const session_state = @import("../../session_state.zig");
const model_attempt = @import("model_attempt.zig");
const tool_proposal = @import("../../tool_proposal.zig");
const FieldCertificate = @import("../../activity_read.zig").FieldCertificate;
const content_string = @import("../../content_string.zig");
const failure_report = @import("../../failure_report.zig");
const idempotency_key = @import("../../idempotency_key.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const tool_defs = @import("../../call_classification.zig");
const codec_abi = @import("../../codec_abi.zig");
const tool_record = @import("../../tool_record.zig");
const tool_name = @import("../../tool_name.zig");
const tool_presentation = @import("../../tool_presentation.zig");
const saved_label = @import("../../saved_label.zig");
const mcp_arguments = @import("../../mcp/arguments.zig");
const mcp_document = @import("../../codecs/json_document.zig");
const tool_set = @import("tool_set.zig");
const output_format = @import("../../output_format.zig");
const connection = @import("../../connection.zig");
const provider_name = @import("../../provider_name.zig");
const model_capability = @import("../../model_capability.zig");
const output_item = @import("../../output_item.zig");
const retry_policy = @import("../../retry_policy.zig");
const failure_settlement = @import("../../failure_settlement.zig");
const turn_policy = @import("../../turn_policy.zig");
const settlement_rule = @import("../../settlement_rule.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const rsql = @import("../rsql.zig");
const tool_fulfillment = @import("tool_fulfillment.zig");
const store_schema = @import("../schema.zig");
const rules = @import("../rules/rule.zig");
const action_domain = @import("action.zig");
const app_call_domain = @import("app_call.zig");
const command_domain = @import("command.zig");
const operation_effort = @import("operation_effort.zig");
const configuration_domain = @import("configuration.zig");
const content_domain = @import("content.zig");
const historical_domain = @import("historical.zig");
const history_floor_domain = @import("history_floor.zig");
const session_facts = @import("session_facts.zig");
const model_admission_domain = @import("model_admission.zig");
const StoredContext = model_admission_domain.StoredContext;
const replay_wire = @import("replay_wire.zig");
const store_access = @import("../access.zig");
const transition = @import("../transition.zig");
const turn_domain = @import("turn.zig");
const history_import = @import("history_import.zig");
const failure_class = @import("../../failure_class.zig");
const pages = @import("../../os/pages.zig");
const ActiveOperationFilter = action_domain.ActiveOperationFilter;
const AttemptBinding = store_core.AttemptBinding;
const Faults = store_core.Faults;
const ModelOperationKind = historical_domain.ModelOperationKind;
const Ordinary = store_core.Ordinary;
const SessionFacts = configuration_domain.SessionFacts;
const SupersedingControl = action_domain.SupersedingControl;
const TurnOutcome = turn_domain.TurnOutcome;
const import_window_bytes = content_domain.import_window_bytes;
const context_changed = model_admission_domain.context_changed;

pub const ModelTimings = @import("../../model_timing.zig").Values;

pub const ModelFailureClass = failure_settlement.Class;

pub const ModelFailure = union(enum) {
    uncorrelated: []const u8,
    unanswered: Unanswered,
    correlated: Correlated,
    rejected: Rejected,

    pub const Unanswered = struct {
        code: []const u8,
        report: failure_report.Report,
        evidence: Evidence = .{},
    };

    pub const Correlated = struct {
        code: []const u8,
        request_id: Bounded(256),
        report: failure_report.Report,
        evidence: Evidence = .{},
    };

    pub const Rejected = struct {
        code: []const u8,
        diagnostic: []const u8,
        request_id: Bounded(256),
        report: failure_report.Report,
        evidence: Evidence = .{},
    };

    pub fn withEvidence(self: ModelFailure, observation: Evidence) ModelFailure {
        var result = self;
        switch (result) {
            .uncorrelated => |value| return .{ .unanswered = .{ .code = value, .report = .empty, .evidence = observation } },
            inline else => |*payload| payload.evidence = observation,
        }
        return result;
    }

    pub fn evidence(self: *const ModelFailure) Evidence {
        return switch (self.*) {
            .uncorrelated => .{},
            inline else => |*payload| payload.evidence,
        };
    }

    pub fn code(self: *const ModelFailure) []const u8 {
        return switch (self.*) {
            .uncorrelated => |value| value,
            .unanswered => |value| value.code,
            .correlated => |value| value.code,
            .rejected => |value| value.code,
        };
    }

    pub fn diagnostic(self: *const ModelFailure) ?[]const u8 {
        return switch (self.*) {
            .rejected => |value| value.diagnostic,
            .uncorrelated, .unanswered, .correlated => null,
        };
    }

    pub fn report(self: *const ModelFailure) *const failure_report.Report {
        return switch (self.*) {
            .uncorrelated => &failure_report.Report.empty,
            .unanswered => |*value| &value.report,
            .correlated => |*value| &value.report,
            .rejected => |*value| &value.report,
        };
    }

    fn requestId(self: *const ModelFailure) []const u8 {
        return switch (self.*) {
            .uncorrelated, .unanswered => "",
            .correlated => |*value| value.request_id.slice(),
            .rejected => |*value| value.request_id.slice(),
        };
    }
};
const OutputRecordTag = output_format.OutputRecordTag;
const OutputMetadataRecord = output_format.OutputMetadataRecord;
const OutputMetadataReader = output_format.OutputMetadataReader;

pub const ValidatedOutput = struct {
    source: std.Io.File,
    source_length: u64,
    metadata: std.Io.File,
    item_count: u64,
    call_count: u64,
    answer_item_ordinal: ?u64 = null,
    answer_length: u64,
    answer_digest: [32]u8,
    response_id: Bounded(256),
    model_evidence: Bounded(775),
    request_id: Bounded(256),

    const Answer = enum { empty, text };

    fn answerAt(output: *const ValidatedOutput, item_ordinal: u64, text_length: u64, text_digest: *const [32]u8) error{OutputSourceChanged}!?Answer {
        if (output.answer_item_ordinal != item_ordinal) return null;
        const empty = &content_domain.empty_content;
        const answer: Answer = if (output.answer_length == 0) .empty else .text;
        const length, const digest = switch (answer) {
            .empty => .{ empty.length, &empty.digest },
            .text => .{ text_length, text_digest },
        };
        if (length != output.answer_length or !std.mem.eql(u8, digest, &output.answer_digest)) return error.OutputSourceChanged;
        return answer;
    }
};

pub fn checkAttempt(self: *Store, binding: AttemptBinding) !ModelOperationKind {
    return self.queue().run(checkAttemptHeld, .{ self, binding });
}

fn checkAttemptHeld(self: *Store, binding: AttemptBinding) !ModelOperationKind {
    const entry = try store_core.enter(self, .none);
    defer entry.release();
    return entry.finish(Ordinary.attempt_binding, readAttemptKind(&entry, binding));
}

pub noinline fn readAttemptKind(entry: *const store_core.Entry, binding: AttemptBinding) !ModelOperationKind {
    var a: store_access.Access(.read, error{}) = .open(entry);
    defer a.deinit();
    var found: attempt_standing.Result = undefined;
    queueAttemptKind(&a, binding, &found);
    try runOperationRead(&a);
    return attemptKindOf(found, binding);
}

pub const standing_columns = "o.turn_id,o.attempt_ordinal,o.resolution_code IS NOT NULL AS resolved,o.interrupted_by_command_key IS NOT NULL AS interrupted";

pub const attempt_standing = rsql.Read(.{
    .sql = "SELECT " ++ standing_columns ++ ",o.purpose AS compaction FROM model_call o WHERE o.operation_id=?1",
    .Args = struct { operation_id: u64 },
    .Row = struct { turn_id: i64, attempt_ordinal: i64, resolved: bool, interrupted: bool, compaction: bool },
    .cardinality = .optional,
});

pub fn attemptKind(a: anytype, binding: AttemptBinding) !ModelOperationKind {
    var found: attempt_standing.Result = undefined;
    queueAttemptKind(a, binding, &found);
    try runOperationRead(a);
    return attemptKindOf(found, binding);
}

pub fn queueAttemptKind(a: anytype, binding: AttemptBinding, found: *attempt_standing.Result) void {
    a.read(attempt_standing, .{ .operation_id = binding.operation_id }, found);
}

pub fn attemptKindOf(found: attempt_standing.Result, binding: AttemptBinding) error{ StaleAttemptBinding, SupersededByControl }!ModelOperationKind {
    const row = found orelse return error.StaleAttemptBinding;
    try attemptStanding(row, binding);
    return if (row.compaction) .compaction else .assistant_response;
}

fn namesAttempt(turn_id: i64, attempt_ordinal: i64, binding: AttemptBinding) bool {
    return turn_id == binding.turn_id and attempt_ordinal == binding.attempt_ordinal;
}

fn attemptStanding(facts: anytype, binding: AttemptBinding) error{ StaleAttemptBinding, SupersededByControl }!void {
    if (!namesAttempt(facts.turn_id, facts.attempt_ordinal, binding)) return error.StaleAttemptBinding;
    if (!facts.resolved) return;
    if (facts.interrupted) return error.SupersededByControl;
    return error.StaleAttemptBinding;
}

const open_call_sql = "(s_state.open_turn_id=o.turn_id AND s_state.open_call_id=o.operation_id)";

const attempt_facts = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ standing_columns ++ ",o.purpose AS compaction,o.admission_position," ++
        "coalesce(o.retry_due_at_ms,0)<>0 AS retry_waiting,o.auth_refresh_claimed AS refresh_claimed," ++
        rsql.session_head_columns ++ "," ++
        "CASE WHEN ?2 THEN " ++ open_call_sql ++ " ELSE 0 END AS turn_open," ++
        "s.created_seq,s.birth_id,CASE WHEN ?3 THEN " ++ peer.Children.countSql("s.session_ref", "s.birth_id") ++ " ELSE 0 END AS child_count," ++
        "CASE WHEN ?4 AND " ++ operation_effort.refusalEligibleSql("o") ++ " THEN o.effort_source_revision END AS refusable_revision " ++
        "FROM model_call o JOIN session s ON s.session_ref=o.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref WHERE o.operation_id=?1",
    .Args = struct { operation_id: u64, closes: bool, context_full: bool = false, refusal: bool = false },
    .Row = struct {
        turn_id: i64,
        attempt_ordinal: i64,
        resolved: bool,
        interrupted: bool,
        compaction: bool,
        admission_position: rsql.Positive,
        retry_waiting: bool,
        refresh_claimed: bool,
        session: rsql.SessionHead,
        turn_open: bool,
        created_seq: rsql.Positive,
        birth_id: rsql.Positive,
        child_count: u64,
        refusable_revision: ?rsql.Positive,
    },
    .cardinality = .optional,
});

fn currentAttempt(facts: *const attempt_facts.Result, binding: AttemptBinding) error{ StaleAttemptBinding, SupersededByControl }!*const attempt_facts.Row {
    const row = &(facts.* orelse return error.StaleAttemptBinding);
    try attemptStanding(row, binding);
    return row;
}

const attempt_session = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ standing_columns ++ "," ++ rsql.session_head_columns ++ " " ++
        "FROM model_call o JOIN session s ON s.session_ref=o.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref WHERE o.operation_id=?1",
    .Args = struct { operation_id: u64 },
    .Row = struct { turn_id: i64, attempt_ordinal: i64, resolved: bool, interrupted: bool, session: rsql.SessionHead },
    .cardinality = .optional,
});

pub const AttemptSession = struct {
    found: attempt_session.Result = undefined,

    pub fn queue(read: *AttemptSession, r: anytype, binding: AttemptBinding) void {
        r.read(attempt_session, .{ .operation_id = binding.operation_id }, &read.found);
    }

    pub fn session(read: *const AttemptSession, binding: AttemptBinding) !rsql.SessionHead {
        const row = read.found orelse return error.StaleAttemptBinding;
        try attemptStanding(row, binding);
        return row.session;
    }
};

pub const SupersedingControls = rsql.Read(.{
    .sql = "SELECT k.id,o.turn_id,o.attempt_ordinal,o.interrupted_by_command_key FROM @rows(?1) k JOIN model_call o ON o.operation_id=k.operation_id " ++
        "WHERE o.interrupted_by_command_key IS NOT NULL",
    .Args = rsql.RowListOf(struct { id: u64, operation_id: u64 }, @import("action.zig").superseded_keys),
    .Row = struct { id: u64, turn_id: i64, attempt_ordinal: i64, interrupted_by_command_key: Bounded(idempotency_key.max_bytes) },
    .cardinality = .each,
});

pub fn supersededAttempt(row: *const SupersedingControls.Row, binding: AttemptBinding) ?SupersedingControl {
    if (!namesAttempt(row.turn_id, row.attempt_ordinal, binding)) return null;
    return .{ .command_key = row.interrupted_by_command_key };
}

pub fn operationSupersededByControl(a: anytype, binding: AttemptBinding) !?SupersedingControl {
    var keys: SupersedingControls.Args.Buffer = .{};
    keys.add(.{ .id = 0, .operation_id = binding.operation_id });
    var model = [_]SupersededModel{.{ .binding = binding, .session = null }};
    var found: Found(SupersedingControls.Row, SupersededModel) = .{ .candidates = &model };
    a.readEach(SupersedingControls, keys.args(), 1, &found);
    try runOperationRead(a);
    return model[0].control;
}

const claim_auth_refresh = rsql.Write(.{
    .sql = "UPDATE model_call SET auth_refresh_claimed=1 WHERE operation_id=?1 AND session_ref=@session(?3) " ++
        "AND resolution_code IS NULL AND retry_due_at_ms=0 AND attempt_ordinal=?2 AND auth_refresh_claimed=0 AND " ++ rules.render(store_schema.retryAllowanceOpen("")),
    .Args = struct { operation_id: u64, attempt_ordinal: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.AuthRefreshUnclaimed } },
});

fn runOperationRead(a: anytype) !void {
    try store_access.runAs(a, error.OperationReadFailed);
}

pub const ClaimAuthRefresh = struct {
    pub const rounds = transition.rounds(.{ .facts = .{ .always, error.OperationReadFailed } });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(_: *const ClaimAuthRefresh) transition.Owner {
        return .chosen;
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { binding: AttemptBinding, evidence: Evidence };
    pub const Result = bool;
    pub const Ordinary = store_core.Ordinary.attempt_binding;
    pub const Guards = store_core.Ordinary.attempt_binding || Declined;
    pub const Declined = error{AuthRefreshUnclaimed};

    input: Input,
    facts: attempt_facts.Result = undefined,

    pub fn step(t: *ClaimAuthRefresh, r: *transition.Round(ClaimAuthRefresh), ran: ?rounds.At) !transition.Next(ClaimAuthRefresh) {
        const binding = t.input.binding;
        if (ran == null) {
            r.read(attempt_facts, .{ .operation_id = binding.operation_id, .closes = false }, &t.facts);
            return .{ .round = .facts };
        }
        const row = try currentAttempt(&t.facts, binding);
        r.own(&row.session.ref);
        if (row.retry_waiting or row.refresh_claimed or retry_policy.isFinal(binding.attempt_ordinal)) return .{ .done = false };
        r.write(claim_auth_refresh, .{ .operation_id = binding.operation_id, .attempt_ordinal = binding.attempt_ordinal, .session = row.session });
        facts_writer.queueModel(r, row.session, row.created_seq.get(), binding, .claim, t.input.evidence, null);
        return .commit;
    }

    pub fn committed(_: *const ClaimAuthRefresh) Result {
        return true;
    }

    pub fn declined(_: *const ClaimAuthRefresh, _: Declined) Result {
        return false;
    }
};

const resolve_failure = model_attempt.Write(.{
    .end = .resolution,
    .set = "retry_due_at_ms=NULL,resolution_code=?2,resolution_content_id=?3,request_id=?4," ++
        "last_failure_code=coalesce(?5,last_failure_code)",
    .where = "operation_id=?1 AND session_ref=@session(?7) AND resolution_code IS NULL AND attempt_ordinal=?6",
    .Args = struct { operation_id: u64, resolution: []const u8, content_id: ?u64, request_id: ?[]const u8, last_failure_code: ?[]const u8, attempt_ordinal: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.StaleAttemptBinding } },
    .effect = .resolves_as_argument,
});

const schedule_retry = model_attempt.Write(.{
    .end = .retry,
    .set = "retry_due_at_ms=?2,last_failure_code=?3",
    .where = "operation_id=?1 AND session_ref=@session(?5) AND resolution_code IS NULL AND attempt_ordinal=?4",
    .Args = struct { operation_id: u64, due_at_ms: u64, code: []const u8, attempt_ordinal: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.StaleAttemptBinding } },
    .effect = .schedules_retry,
});

const insert_effort_refusal = rsql.Write(.{
    .sql = "UPDATE session_revision SET refused_operation_id=?4,refused_position=?2,refused_at=@now WHERE session_ref=@session(?1) AND revision=?3 AND refused_operation_id IS NULL",
    .Args = struct { session: rsql.SessionHead, position: u64, revision: u64, operation: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.StaleAttemptBinding } },
});

const write_effort_refusal_report = rsql.Write(.{
    .sql = "UPDATE model_call SET refusal_report_code=?3,refusal_report_message=?4,refusal_report_code_cut=?5,refusal_report_message_cut=?6 " ++
        "WHERE operation_id=?2 AND session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead, operation: u64, report_code: ?[]const u8, report_message: ?[]const u8, report_code_cut: bool, report_message_cut: bool },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.StaleAttemptBinding } },
});

const invalidate_effort_prefix = rsql.Write(.{
    .sql = "UPDATE session_state SET prefix_seal=NULL WHERE session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.StaleAttemptBinding } },
});

fn queueEffortRefusal(a: anytype, session: rsql.SessionHead, revision: u64, operation: u64, report: *const failure_report.Report) !void {
    const positions = try a.positions(session);
    const position = try positions.take(1);
    positions.effort = .forget;
    a.write(insert_effort_refusal, .{ .session = session, .position = position, .revision = revision, .operation = operation });
    if (!report.isEmpty()) a.write(write_effort_refusal_report, .{
        .session = session,
        .operation = operation,
        .report_code = if (report.code.text.len == 0) null else report.code.text.slice(),
        .report_message = if (report.message.text.len == 0) null else report.message.text.slice(),
        .report_code_cut = report.code.cut,
        .report_message_cut = report.message.cut,
    });
    a.write(invalidate_effort_prefix, .{ .session = session });
}

const FailureContent = struct {
    diagnostic: ?content_domain.Import,

    fn of(failure: *const ModelFailure) FailureContent {
        return .{ .diagnostic = if (failure.diagnostic()) |detail| .ofBytes(detail, false) else null };
    }

    fn lookup(content: *FailureContent, a: anytype) void {
        if (content.diagnostic) |*value| content_domain.lookup(a, value);
    }

    fn importDiagnostic(content: *FailureContent, a: anytype, failure: *const ModelFailure) !?u64 {
        const value = if (content.diagnostic) |*value| value else return null;
        return try content_domain.importBytes(a, value, failure.diagnostic().?);
    }
};

pub const SettleFailure = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{
        .refusal = .{ .branch, error.OperationReadFailed },
        .facts = .{ .always, error.OperationReadFailed },
        .floor = .{ .branch, error.CorruptStore },
        .floor_page = .{ .paged, error.CorruptStore },
        .context = .{.branch},
    });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(_: *const SettleFailure) transition.Owner {
        return .chosen;
    }
    pub const begin: ?rounds.At = .refusal;
    pub const Input = struct {
        entry: *const store_core.Entry,
        floor: *history_floor_domain.FloorSearch,
        prepared: ?*const history_floor_domain.Prepared = null,
        io: std.Io,
        binding: AttemptBinding,
        failure: *const ModelFailure,
        disposition: *const ModelFailureClass,
    };
    pub const Result = void;
    pub const Ordinary = store_core.Ordinary.attempt_binding || error{FloorPreparationRequired};
    pub const Guards = store_core.Ordinary.attempt_binding;
    pub const Declined = error{};

    input: Input,
    refused_revision: ?u64 = null,
    retry_random: u64 = 0,
    facts: attempt_facts.Result = undefined,
    content: FailureContent = .{ .diagnostic = null },
    reads: union { floor: *history_floor_domain.FloorSearch, context: context_changed.Result } = undefined,
    fn settling(t: *const SettleFailure) failure_settlement.Settling {
        return .of(t.input.disposition.*, t.refused_revision, t.input.binding.attempt_ordinal);
    }

    pub fn step(t: *SettleFailure, r: *transition.Round(SettleFailure), ran: ?rounds.At) !transition.Next(SettleFailure) {
        const binding = t.input.binding;
        const at = ran orelse {
            if (t.input.disposition.* != .effort_change_refused) return t.queueFacts(r);
            r.read(attempt_facts, .{ .operation_id = binding.operation_id, .closes = false, .refusal = true }, &t.facts);
            return .{ .round = .refusal };
        };
        switch (at) {
            .refusal => {
                t.refused_revision = if (t.facts) |*row| if (row.refusable_revision) |revision| revision.get() else null else null;
                if (t.settling() == .effort_refused) return t.settle(r, false);
                return t.queueFacts(r);
            },
            .facts => {
                const row = try currentAttempt(&t.facts, binding);
                if (t.settling() != .context_overflow) return t.settle(r, false);
                if (row.compaction) {
                    t.input.floor.* = .{ .operation = binding.operation_id, .entry = t.input.entry, .prepared = t.input.prepared };
                    t.reads = .{ .floor = t.input.floor };
                    t.reads.floor.start(r);
                    return .{ .round = .floor };
                }
                t.reads = .{ .context = undefined };
                r.read(context_changed, .{ .session = &row.session.ref, .boundary = row.admission_position.get() }, &t.reads.context);
                return .{ .round = .context };
            },
            .floor, .floor_page => {
                if (try t.reads.floor.next(r)) return .{ .round = .floor_page };
                return t.settle(r, t.reads.floor.room() != null);
            },
            .context => return t.settle(r, turn_policy.recoversOverflow(.assistant_response, try model_admission_domain.contextChanged(&t.reads.context), configuration_domain.compactsWith(t.reads.context.codec, t.reads.context.host_compacts))),
        }
    }

    fn queueFacts(t: *SettleFailure, r: *transition.Round(SettleFailure)) transition.Next(SettleFailure) {
        const binding = t.input.binding;
        const reading = t.settling().reading(binding.attempt_ordinal, t.input.failure.code());
        if (reading.draws_random) t.input.io.random(std.mem.asBytes(&t.retry_random));
        if (reading.closes) t.content = .of(t.input.failure);
        r.read(attempt_facts, .{ .operation_id = binding.operation_id, .closes = reading.closes, .context_full = reading.counts_children }, &t.facts);
        t.content.lookup(r);
        return .{ .round = .facts };
    }

    fn settle(t: *SettleFailure, r: *transition.Round(SettleFailure), compact: bool) !transition.Next(SettleFailure) {
        const binding = t.input.binding;
        const failure = t.input.failure;
        const faults = r.faults();
        const code = failure.code();
        const row = try currentAttempt(&t.facts, binding);
        const session = row.session;
        r.own(&session.ref);
        if (row.retry_waiting) return error.StaleAttemptBinding;
        var retry_due_ms: ?u64 = null;
        switch (try t.settling().settle(code, .{
            .attempt_ordinal = binding.attempt_ordinal,
            .compact = compact,
            .turn_open = row.turn_open,
            .refresh_claimed = row.refresh_claimed,
            .random = t.retry_random,
        })) {
            .retries => |due| {
                retry_due_ms = try due.at(try store_core.readUnixMilliseconds(t.input.io));
                try schedule_retry.queue(r, .{
                    .operation_id = binding.operation_id,
                    .due_at_ms = retry_due_ms.?,
                    .code = code,
                    .attempt_ordinal = binding.attempt_ordinal,
                    .session = session,
                });
            },
            .resolves => |resolved| {
                if (t.content.diagnostic != null and faults.content_import) return error.InjectedContentImportFailure;
                const diagnostic_id = try t.content.importDiagnostic(r, failure);
                try resolve_failure.queue(r, .{
                    .operation_id = binding.operation_id,
                    .resolution = resolved.resolution,
                    .content_id = diagnostic_id,
                    .request_id = optionalText(failure.requestId()),
                    .last_failure_code = resolved.last_failure_code,
                    .attempt_ordinal = binding.attempt_ordinal,
                    .session = session,
                });
                switch (resolved.after) {
                    .continues => try turn_domain.queueContinuation(r, binding.turn_id, session),
                    .closes => |close| {
                        const outcome = closedOutcome(close);
                        const positions = try r.positions(session);
                        try turn_domain.queueCloseOr(r, positions, binding.turn_id, outcome, failure.report(), error.StaleAttemptBinding);
                        if (close.fillsContext()) try peer.propagate(r, &row.session.ref, row.birth_id.get(), positions.head.next_position.get() + positions.taken - 1, row.child_count, null, null);
                    },
                }
            },
        }
        facts_writer.queueModel(r, session, row.created_seq.get(), binding, .settle, failure.evidence(), retry_due_ms);
        if (t.refused_revision) |revision| try queueEffortRefusal(r, session, revision, binding.operation_id, failure.report());
        if (faults.before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    pub fn announced(t: *const SettleFailure) ?store_core.Announcement {
        return if (t.facts != null and t.facts.?.child_count != 0) .peer else null;
    }

    pub fn committed(_: *const SettleFailure) Result {}
};

fn closedOutcome(close: failure_settlement.Close) TurnOutcome {
    return switch (close) {
        inline else => |value, tag| @unionInit(TurnOutcome, @tagName(tag), value),
    };
}

fn optionalText(text: []const u8) ?[]const u8 {
    return if (text.len == 0) null else text;
}

const exhausted_attempts = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT o.turn_id,o.operation_id,s.created_seq," ++ rsql.session_head_columns ++ "," ++
        open_call_sql ++ " AS turn_open " ++
        "FROM model_call o @index(model_call_retry) JOIN session s ON s.session_ref=o.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "WHERE o." ++ rules.render(store_schema.retryExhausted("")) ++ " ORDER BY o.operation_id",
    .Args = struct {},
    .Row = struct { turn_id: rsql.Positive, operation_id: rsql.Positive, created_seq: rsql.Positive, session: rsql.SessionHead, turn_open: bool },
    .cardinality = .each,
});

const resolve_exhausted = model_attempt.Write(.{
    .end = .resolution,
    .set = "retry_due_at_ms=NULL,resolution_code='retry_exhausted'",
    .where = "operation_id=?1 AND session_ref=@session(?2) AND " ++ rules.render(store_schema.retryExhausted("")),
    .Args = struct { operation_id: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.SelectionChanged } },
    .effect = .{ .resolves = null },
});

const ExhaustedChoice = struct {
    active: ActiveOperationFilter,
    chosen: ?exhausted_attempts.Row = null,

    pub fn visit(choice: *ExhaustedChoice, row: *const exhausted_attempts.Row) bool {
        if (choice.active.contains(row.operation_id.get())) return true;
        choice.chosen = row.*;
        return false;
    }
};

pub const RecoverExhausted = struct {
    pub const rounds = transition.rounds(.{ .scan = .{ .always, error.RetryRecoveryFailed } });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(_: *const RecoverExhausted) transition.Owner {
        return .chosen;
    }
    pub const begin: ?rounds.At = null;
    pub const Input = struct { active: ActiveOperationFilter };
    pub const Result = bool;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{SelectionChanged};
    pub const Declined = error{};

    input: Input,
    choice: ExhaustedChoice = undefined,

    pub fn step(t: *RecoverExhausted, r: *transition.Round(RecoverExhausted), ran: ?rounds.At) !transition.Next(RecoverExhausted) {
        if (ran == null) {
            t.choice = .{ .active = t.input.active };
            r.readEach(exhausted_attempts, .{}, try std.math.add(u64, t.input.active.maximum_exclusions, 1), &t.choice);
            return .{ .round = .scan };
        }
        const chosen = t.choice.chosen orelse return .{ .done = false };
        r.own(&chosen.session.ref);
        if (!chosen.turn_open) return error.SelectionChanged;
        try resolve_exhausted.queue(r, .{ .operation_id = chosen.operation_id.get(), .session = chosen.session });
        facts_writer.queueModel(r, chosen.session, chosen.created_seq.get(), .{
            .turn_id = chosen.turn_id.get(),
            .operation_id = chosen.operation_id.get(),
            .attempt_ordinal = retry_policy.maximum_attempts,
        }, .settle, facts_writer.interrupted, null);
        try turn_domain.queueCloseOr(r, try r.positions(chosen.session), chosen.turn_id.get(), .retry_exhausted, &failure_report.Report.empty, error.SelectionChanged);
        return .commit;
    }

    pub fn committed(_: *const RecoverExhausted) Result {
        return true;
    }
};

const max_offered_detail_bytes = tool_record.namesDetailBytes(tool_name.max_offered_list_name_bytes, tool_name.max_offered_tools);

const OfferedNames = struct {
    rui: []const u8 = "",
    mcp: []const u8 = "",
    app: []const u8 = "",
    imported: []const u8 = "",
    invalid_owner: bool = false,
};

fn offeredNames(detail: []u8) error{CorruptStore}!OfferedNames {
    var stack: [256]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&stack);
    var scanner = std.json.Scanner.initCompleteInput(fixed.allocator(), detail);
    var seen: std.EnumSet(tool_record.Owner) = .empty;
    var names: OfferedNames = .{};
    var written: usize = 0;
    if (try nextToken(&scanner) != .object_begin) return error.CorruptStore;
    while (true) {
        const owner = switch (try nextToken(&scanner)) {
            .object_end => break,
            .string => |key| std.meta.stringToEnum(tool_record.Owner, key) orelse return error.CorruptStore,
            else => return error.CorruptStore,
        };
        if (seen.contains(owner)) return error.CorruptStore;
        seen.insert(owner);
        if (try nextToken(&scanner) != .array_begin) return error.CorruptStore;
        const start = written;
        while (true) {
            const name = switch (try nextToken(&scanner)) {
                .array_end => break,
                .string => |value| value,
                else => return error.CorruptStore,
            };
            switch (owner) {
                .rui => if (isRetired(name)) continue,
                .provider => {
                    if (std.meta.stringToEnum(tool_record.Tool, name) == null) names.invalid_owner = true;
                    continue;
                },
                .mcp, .app, .imported => {},
            }
            if (owner == .rui and std.meta.stringToEnum(tool_record.Tool, name) == null) names.invalid_owner = true;
            if (written != start) {
                detail[written] = ',';
                written += 1;
            }
            std.mem.copyForwards(u8, detail[written..][0..name.len], name);
            written += name.len;
        }
        const list = detail[start..written];
        switch (owner) {
            .rui => names.rui = list,
            .provider => {},
            .mcp => names.mcp = list,
            .app => names.app = list,
            .imported => names.imported = list,
        }
    }
    if (try nextToken(&scanner) != .end_of_document) return error.CorruptStore;
    return names;
}

fn nextToken(scanner: *std.json.Scanner) error{CorruptStore}!std.json.Token {
    return scanner.next() catch error.CorruptStore;
}

fn isRetired(name: []const u8) bool {
    for (tool_record.retired_names) |retired| if (std.mem.eql(u8, retired, name)) return true;
    return false;
}

test "offered names come from a tool set's detail as the settle facts read them" {
    const Case = struct { detail: []const u8, rui: []const u8 = "", mcp: []const u8 = "", app: []const u8 = "", imported: []const u8 = "", invalid: bool = false };
    const cases = [_]Case{
        .{ .detail = "{}" },
        .{ .detail = "{\"rui\":[\"bash\",\"read_action\",\"watch_github_pr\",\"find_tools\"],\"provider\":[],\"mcp\":[],\"app\":[],\"imported\":[]}", .rui = "bash,find_tools" },
        .{ .detail = "{\"rui\":[\"no_such_tool\"]}", .rui = "no_such_tool", .invalid = true },
        .{ .detail = "{\"provider\":[\"not_builtin\"]}", .invalid = true },
        .{ .detail = "{\"provider\":[\"bash\"],\"app\":[\"x\"]}", .app = "x" },
        .{ .detail = "{\"mcp\":[\"a\",\"b\"],\"imported\":[\"c\"]}", .mcp = "a,b", .imported = "c" },
        .{ .detail = "{\"imported\":[\"c\",\"d\"],\"rui\":[\"bash\"]}", .rui = "bash", .imported = "c,d" },
        .{ .detail = "{\"app\": [], \"mcp\": [\"a\", \"b\"], \"rui\": [\"bash\"]}", .rui = "bash", .mcp = "a,b" },
    };
    for (cases) |case| {
        var buffer: [256]u8 = undefined;
        const detail = buffer[0..case.detail.len];
        @memcpy(detail, case.detail);
        const names = try offeredNames(detail);
        try std.testing.expectEqualStrings(case.rui, names.rui);
        try std.testing.expectEqualStrings(case.mcp, names.mcp);
        try std.testing.expectEqualStrings(case.app, names.app);
        try std.testing.expectEqualStrings(case.imported, names.imported);
        try std.testing.expectEqual(case.invalid, names.invalid_owner);
    }
    for ([_][]const u8{ "", "[]", "{\"other\":[]}", "{\"rui\":[],\"rui\":[]}", "{\"rui\":[1]}", "{\"rui\":[\"a\\u0041\"]}", "{} x" }) |bad| {
        var buffer: [64]u8 = undefined;
        const detail = buffer[0..bad.len];
        @memcpy(detail, bad);
        try std.testing.expectError(error.CorruptStore, offeredNames(detail));
    }
}

fn SettleFacts(comptime offered: bool) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT " ++ standing_columns ++ ",o.purpose AS compaction,o.admission_position," ++
            "coalesce(o.retry_due_at_ms,0)<>0 AS retry_waiting,o.auth_refresh_claimed AS refresh_claimed," ++
            rsql.session_head_columns ++ ",s.birth_id," ++
            open_call_sql ++ " AS turn_open," ++
            "r.revision AS frozen_revision,coalesce(offered.detail,'{}') AS tool_detail," ++
            history_import.importOpenSql("s") ++ " AS importing," ++
            "s.permission_mode,s.revision," ++
            (if (offered) "(SELECT permission.workspace FROM session_revision permission WHERE permission.session_ref=s.session_ref AND permission.revision=s.revision) AS workspace," ++
                "coalesce((SELECT max(m.admission_id) FROM admission m WHERE m.session_ref=s.session_ref),0) AS message_cutoff," ++
                rules.render(action_domain.sessionStopped(rules.of("s.session_ref", .{}), rules.of("source_stop.selected_turn_id=o.turn_id", .{}))) ++ " AS stopped," else "'' AS workspace,0 AS message_cutoff,0 AS stopped,") ++
            "coalesce((SELECT max(e.entry_ordinal) FROM conversation_entry e WHERE e.session_ref=o.session_ref),0) AS entry_base," ++
            "o.import_ordinal IS NOT NULL AS imported_call,r.compaction_instructions_content_id IS NOT NULL AS compaction_instructions," ++
            "o.history_floor AS floor,r.provider AS call_provider,r.codec AS call_codec,coalesce(r.model,'') AS call_model,coalesce(s_state.context,'') AS context," ++
            "CASE WHEN o.purpose=1 THEN NOT " ++ session_facts.changedSinceStoredBaseSql("o.session_ref", "o.admission_position") ++ " ELSE 0 END AS unchanged," ++
            "s_state.history_entry_bytes,s_state.history_entry_parts,s_state.history_item_bytes,s_state.history_result_bytes,s_state.history_result_parts " ++
            "FROM model_call o LEFT JOIN session_revision r ON r.session_ref=o.session_ref AND r.revision=o.settings_revision " ++
            "LEFT JOIN tool_set offered ON offered.tool_set_id=o.tool_set_id " ++
            "JOIN session s ON s.session_ref=o.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref WHERE o.operation_id=?1",
        .Args = struct { operation_id: u64 },
        .Row = SettleFactsRow,
        .cardinality = .optional,
    });
}

const settle_facts = SettleFacts(false);
const settle_facts_offered = SettleFacts(true);

const SettleFactsRow = struct {
    turn_id: i64 = undefined,
    attempt_ordinal: i64 = undefined,
    resolved: bool = undefined,
    interrupted: bool = undefined,
    compaction: bool = undefined,
    admission_position: rsql.Positive = undefined,
    retry_waiting: bool = undefined,
    refresh_claimed: bool = undefined,
    session: rsql.SessionHead = undefined,
    birth_id: rsql.Positive = undefined,
    turn_open: bool = undefined,
    frozen_revision: ?rsql.Positive = null,
    tool_detail: *Bounded(max_offered_detail_bytes),
    importing: bool = false,
    permission_mode: bool = false,
    revision: rsql.Positive = undefined,
    workspace: *BashWorkspace,
    message_cutoff: u64 = 0,
    stopped: bool = false,
    entry_base: u64 = 0,
    imported_call: bool = false,
    compaction_instructions: bool = false,
    floor: ?rsql.Positive = null,
    call_provider: ?connection.Name = null,
    call_codec: ?provider_name.Codec = null,
    call_model: *Bounded(model_capability.max_model_bytes),
    context: *StoredContext.Text,
    unchanged: bool = false,
    history_entry_bytes: u64 = 0,
    history_entry_parts: u64 = 0,
    history_item_bytes: u64 = 0,
    history_result_bytes: u64 = 0,
    history_result_parts: u64 = 0,
};

fn parameters(comptime first: usize, comptime count: usize) []const u8 {
    comptime {
        @setEvalBranchQuota(20_000);
        var text: []const u8 = "";
        for (first..first + count) |number| text = text ++ (if (number == first) "" else ",") ++ std.fmt.comptimePrint("?{d}", .{number});
        return text;
    }
}

fn DigestArgs(comptime lead: []const [:0]const u8, comptime width: usize) type {
    @setEvalBranchQuota(20_000);
    const count = lead.len + width;
    var names: [count][:0]const u8 = undefined;
    var types: [count]type = undefined;
    for (lead, 0..) |name, index| {
        names[index] = name;
        types[index] = u64;
    }
    for (0..width) |index| {
        names[lead.len + index] = std.fmt.comptimePrint("d{d}", .{index + 1});
        types[lead.len + index] = [32]u8;
    }
    return @Struct(.@"extern", null, &names, &types, &@splat(.{}));
}

fn digestArgs(comptime S: type, comptime width: usize, digests: *[width][32]u8, count: usize) *const S.Args {
    comptime std.debug.assert(@sizeOf(S.Args) == width * 32 and @offsetOf(S.Args, "d1") == 0);
    std.debug.assert(count != 0 and count <= width);
    for (digests[count..]) |*slot| slot.* = digests[0];
    return @ptrCast(digests);
}

fn ContentBatch(comptime width: usize) type {
    return rsql.Read(.{
        .sql = content_domain.byDigestsSql(parameters(1, width)),
        .Args = DigestArgs(&.{}, width),
        .Row = LookupRow,
        .cardinality = .each,
    });
}

const LookupRow = struct { content_id: rsql.Positive, digest: [32]u8, byte_length: u64, private: bool, form: u8 };

fn DuplicateItems(comptime width: usize) type {
    return rsql.Read(.{
        .sql = "SELECT item_id_digest AS digest FROM model_output_item WHERE operation_id=?1 AND item_id_digest IN (" ++ parameters(2, width) ++ ")",
        .Args = DigestArgs(&.{"operation_id"}, width),
        .Row = DuplicateRow,
        .cardinality = .each,
    });
}

fn DuplicateCalls(comptime width: usize) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT c.digest FROM model_output_item t " ++ content_domain.Field.join("c", "t.call_id_content_id") ++
            "WHERE t.operation_id=?1 AND c.private=0 AND c.digest IN (" ++ parameters(2, width) ++ ")",
        .Args = DigestArgs(&.{"operation_id"}, width),
        .Row = DuplicateRow,
        .cardinality = .each,
    });
}

const content_batch = ContentBatch(narrow_width);
const content_batch_wide = ContentBatch(lookup_width);
const duplicate_items = DuplicateItems(narrow_width);
const duplicate_items_wide = DuplicateItems(batch_items);
const duplicate_calls = DuplicateCalls(narrow_width);
const duplicate_calls_wide = DuplicateCalls(batch_items);

comptime {
    std.debug.assert(duplicate_items.Args == duplicate_calls.Args and duplicate_items_wide.Args == duplicate_calls_wide.Args);
}

const DuplicateIds = extern struct {
    operation_id: u64,
    digests: [batch_items][32]u8,

    comptime {
        for (.{ duplicate_items.Args, duplicate_items_wide.Args }, .{ narrow_width, batch_items }) |Args, width| {
            std.debug.assert(@offsetOf(Args, "operation_id") == @offsetOf(DuplicateIds, "operation_id"));
            std.debug.assert(@offsetOf(Args, "d1") == @offsetOf(DuplicateIds, "digests"));
            std.debug.assert(@sizeOf(Args) == @offsetOf(DuplicateIds, "digests") + width * 32);
        }
    }

    fn args(ids: *DuplicateIds, comptime S: type, comptime width: usize, count: usize) *const S.Args {
        std.debug.assert(count != 0 and count <= width);
        for (ids.digests[count..width]) |*slot| slot.* = ids.digests[0];
        return @ptrCast(ids);
    }
};

const DuplicateRow = struct { digest: [32]u8 };

const packed_parts = @import("../../packed_parts.zig");
const EncodedPage = Bounded(packed_parts.max_bytes);
const insert_page = rsql.Write(.{
    .sql = "INSERT INTO model_output_page(operation_id,item_ordinal,first_ordinal,item_parts) VALUES(?1,?2,?3,?4)",
    .Args = struct { operation_id: u64, item_ordinal: u64, first_ordinal: u64, item_parts: EncodedPage },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const BashWorkspace = Bounded(@import("../../workspace_path.zig").max_bytes);
pub const SettlementScratch = union { workspace: BashWorkspace, output: OutputPages };

const OutputPages = struct {
    first: ?EncodedPage = null,
    pending: [packed_parts.capacity]packed_parts.Part = undefined,
    count: usize = 0,
    bytes: u64 = 0,

    fn append(self: *OutputPages, a: anytype, operation: u64, item: u64, part: packed_parts.Part) !void {
        self.pending[self.count] = part;
        self.count += 1;
        if (self.count == self.pending.len) try self.flush(a, operation, item);
    }

    fn flush(self: *OutputPages, a: anytype, operation: u64, item: u64) !void {
        if (self.count == 0) return;
        const start = self.pending[0].ordinal;
        var page: EncodedPage = .{};
        page.len = (try packed_parts.encode(packed_parts.pageIndex(start), self.pending[0..self.count], &page.bytes)).len;
        if (start == 0) {
            self.first = page;
        } else {
            a.write(insert_page, .{ .operation_id = operation, .item_ordinal = item, .first_ordinal = start, .item_parts = page });
        }
        self.count = 0;
    }
};

const insert_item = rsql.Write(.{
    .sql = "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,attempt_ordinal,item_id_digest," ++
        "replay_omits_reasoning_text,phase,extras_content_id,part_count,message_content_id,hosted_action,hosted_pattern_content_id,call_failed," ++
        "call_ordinal,name_content_id,call_id_content_id,arguments_content_id,rejection_code,rejection_content_id,acceptance_position,action_kind,call_label,call_subject,field_metadata) " ++
        "VALUES(?1,?2,@session(?3),?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18,?19,?20,?21,?22,?23,?24,?25,?26)",
    .Args = struct {
        operation_id: u64,
        item_ordinal: u64,
        session: rsql.SessionHead,
        position: u64,
        kind: u64,
        attempt_ordinal: u64,
        id_digest: [32]u8,
        omits_reasoning_text: bool,
        phase: u64,
        extras_content_id: u64,
        part_count: u64,
        message_content_id: ?u64,
        hosted_action: ?u64,
        hosted_pattern_content_id: ?u64,
        call_failed: bool,
        call_ordinal: ?u64,
        name_content_id: ?u64,
        call_id_content_id: ?u64,
        arguments_content_id: ?u64,
        rejection_code: ?tool_proposal.Rejection,
        rejection_content_id: ?u64,
        acceptance_position: ?u64,
        action_kind: ?u64,
        label: ?tool_record.Description,
        subject: ?tool_record.Description,
        field_metadata: ?FieldCertificate.Bytes,
    },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const insert_entry = rsql.Write(.{
    .sql = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_operation_id,source_item_ordinal,content_id,recorded_at," ++
        "item_kind,item_phase,item_omits_reasoning_text,item_attempt_ordinal,item_extras_content_id,item_part_count,call_name_content_id,call_id_content_id,call_arguments_content_id,item_parts,item_part_bytes) " ++
        "VALUES(@session(?1),?2,?3,?4,?5,?6,?7,?8,@now,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18,?19)",
    .Args = struct {
        session: rsql.SessionHead,
        ordinal: ?u64,
        position: u64,
        entry_kind: u64,
        turn_id: u64,
        operation_id: u64,
        item_ordinal: u64,
        content_id: ?u64,
        item_kind: u64,
        phase: u64,
        omits_reasoning_text: bool,
        attempt_ordinal: u64,
        extras_content_id: u64,
        part_count: u64,
        name_content_id: ?u64,
        call_id_content_id: ?u64,
        arguments_content_id: ?u64,
        item_parts: ?EncodedPage,
        item_part_bytes: u64,
    },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const insert_action = rsql.Write(.{
    .sql = "INSERT INTO action_operation(action_id,parent_operation_id,call_ordinal,session_ref,tool_kind,permission_revision,authorized,bash_timeout_override_ms,decided_at,approval_position,attempt_ordinal,attempt_at,attempt_timeout_ms,sender_handle) " ++
        "VALUES(?1,?2,?3,@session(?4),1,?5,?6,?7,CASE WHEN ?6=1 THEN @now END,?8,CASE WHEN ?9 IS NULL THEN 0 ELSE 1 END,CASE WHEN ?9 IS NOT NULL THEN @now END,?9,?10)",
    .Args = struct { action_id: u64, operation_id: u64, call_ordinal: u64, session: rsql.SessionHead, revision: u64, authorized: bool, timeout_ms: ?u64, approval_position: ?u64, attempt_timeout_ms: ?u64, sender_handle: ?[]const u8 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const resolve_success = model_attempt.Write(.{
    .end = .resolution,
    .set = "retry_due_at_ms=NULL,resolution_code=?2,resolution_content_id=?3,response_id=?4,model_evidence=?5,request_id=?6,output_item_count=?7," ++
        "usage_uncached_tokens=?8,usage_cache_read_tokens=?9,usage_cache_write_tokens=?10,usage_output_tokens=?11",
    .where = "operation_id=?1 AND session_ref=@session(?13) AND resolution_code IS NULL AND attempt_ordinal=?12",
    .Args = struct {
        operation_id: u64,
        resolution: []const u8,
        content_id: ?u64,
        response_id: ?[]const u8,
        model_evidence: rsql.Bytes,
        request_id: ?[]const u8,
        item_count: u64,
        uncached: ?u64,
        cache_read: ?u64,
        cache_write: ?u64,
        output: ?u64,
        attempt_ordinal: u64,
        session: rsql.SessionHead,
    },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.StaleAttemptBinding } },
    .effect = .resolves_as_argument,
});

const batch_items = 64;
const narrow_width = 16;
const lookup_width = batch_items;
const batch_identities = 4 * lookup_width + 1;
const wide_lookup_above = 3 * narrow_width;
fn lookupCount(n: usize) usize {
    var left = n;
    var count: usize = 0;
    while (left != 0) : (count += 1) left -= @min(if (left > wide_lookup_above) lookup_width else narrow_width, left);
    return count;
}
const max_lookups = blk: {
    @setEvalBranchQuota(100_000);
    var most: usize = 0;
    for (1..batch_identities + 1) |n| most = @max(most, lookupCount(n));
    break :blk most;
};

const Identity = struct {
    content_id: u64 = 0,
    length: u32,
    private: bool,
    form: u8,
};

const LookupVisitor = struct {
    batch: *Batch,
    limit: u8,
    rows: u8 = 0,
    overflow: bool = false,

    pub fn visit(visitor: *LookupVisitor, row: *const LookupRow) bool {
        if (visitor.rows == visitor.limit) {
            visitor.overflow = true;
            return false;
        }
        visitor.rows += 1;
        if (visitor.batch.find(&.{ .digest = row.digest, .length = row.byte_length, .private = row.private })) |identity| {
            identity.content_id = row.content_id.get();
            identity.form = row.form;
        }
        return true;
    }
};

const DuplicateVisitor = struct {
    ids: *const DuplicateIds,
    count: *const u8,
    rows: u8 = 0,
    overflow: bool = false,
    lowest: ?u8 = null,

    pub fn visit(visitor: *DuplicateVisitor, row: *const DuplicateRow) bool {
        if (visitor.rows == batch_items) {
            visitor.overflow = true;
            return false;
        }
        visitor.rows += 1;
        for (visitor.ids.digests[0..visitor.count.*], 0..) |*candidate, index| {
            if (!std.mem.eql(u8, candidate, &row.digest)) continue;
            if (visitor.lowest == null or index < visitor.lowest.?) visitor.lowest = @intCast(index);
            break;
        }
        return true;
    }
};

const Approval = @import("mail_activity.zig").Approval;

const historical_names = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT DISTINCT tool.name FROM model_call o JOIN tool_set_member member ON " ++
        "(member.tool_set_id IN (SELECT earlier.tool_set_id FROM model_call earlier WHERE earlier.session_ref=o.session_ref AND earlier.admission_position<o.admission_position) " ++
        "OR member.tool_set_id IN (SELECT " ++ tool_set.offeredSetSql("r") ++ " FROM session_revision r WHERE r.session_ref=o.session_ref AND r.revision<o.settings_revision)) " ++
        "JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE o.operation_id=?1 AND tool.name IN (" ++ parameters(2, batch_items) ++ ")",
    .Args = NameArgs(),
    .Row = struct { name: Bounded(tool_record.max_name_bytes) },
    .cardinality = .each,
});

fn NameArgs() type {
    var names: [batch_items + 1][:0]const u8 = undefined;
    var types: [batch_items + 1]type = undefined;
    names[0] = "operation_id";
    types[0] = u64;
    for (0..batch_items) |index| {
        names[index + 1] = std.fmt.comptimePrint("n{d}", .{index});
        types[index + 1] = Bounded(tool_record.max_name_bytes);
    }
    return @Struct(.auto, null, &names, &types, &@splat(.{}));
}

const HistoryVisitor = struct {
    batch: *Batch,
    pub fn visit(visitor: *HistoryVisitor, row: *const historical_names.Row) bool {
        const batch = visitor.batch;
        const digest = content_string.digest(row.name.slice());
        for (batch.identities[0..batch.identity_count], batch.identity_digests[0..batch.identity_count], 0..) |*identity, *candidate, index| {
            if (identity.private or identity.length != row.name.len or !std.mem.eql(u8, candidate, &digest)) continue;
            batch.withdrawn[index] = true;
        }
        return true;
    }
};

pub const Batch = struct {
    tool_detail: Bounded(max_offered_detail_bytes),
    offered_names: OfferedNames,
    call_model: Bounded(model_capability.max_model_bytes),
    context: StoredContext.Text,
    withdrawn: [batch_identities]bool,
    history_visitor: HistoryVisitor,
    history_needed: bool,
    inspected: bool,
    start: u64,
    end: u64,
    stopped: ?anyerror,
    last: bool,
    identity_digests: [batch_identities][32]u8,
    identities: [batch_identities]Identity,
    identity_count: u16,
    ids: DuplicateIds,
    digest_count: u8,
    call_ids: DuplicateIds,
    call_count: u8,
    lookups: [max_lookups]LookupVisitor,
    lookup_count: u8,
    duplicates: DuplicateVisitor,
    call_duplicates: DuplicateVisitor,

    noinline fn queueHistory(batch: *Batch, a: anytype, operation_id: u64, output: *const ValidatedOutput, io: std.Io) !void {
        @setEvalBranchQuota(20_000);
        const Name = Bounded(tool_record.max_name_bytes);
        comptime {
            std.debug.assert(@sizeOf(historical_names.Args) == @sizeOf(u64) + batch_items * @sizeOf(Name));
            for (0..batch_items) |index| {
                std.debug.assert(@offsetOf(historical_names.Args, std.fmt.comptimePrint("n{d}", .{index})) == @offsetOf(historical_names.Args, "n0") + index * @sizeOf(Name));
            }
        }
        const mapped = try pages.Mapped(historical_names.Args).map();
        defer mapped.unmap();
        const args = mapped.value;
        args.operation_id = operation_id;
        const names: *[batch_items]Name = @ptrCast(&args.n0);
        var reader = try OutputMetadataReader.init(io, output.metadata);
        reader.offset = batch.start;
        var index: usize = 0;
        while (index < batch.call_count) {
            const record = try reader.next() orelse return error.CorruptOutputMetadata;
            switch (record.tag) {
                .name => if (record.decoded_length <= tool_record.max_name_bytes) {
                    var buffer: [tool_record.max_name_bytes]u8 = undefined;
                    try names[index].set(try excerpt(io, output.source, record, &buffer));
                },
                .arguments => index += 1,
                else => {},
            }
        }
        batch.history_visitor = .{ .batch = batch };
        a.readEachFrom(historical_names, args, batch_items, &batch.history_visitor);
    }

    fn reset(batch: *Batch, start: u64) void {
        batch.withdrawn = @splat(false);
        batch.history_needed = false;
        batch.start = start;
        batch.end = start;
        batch.stopped = null;
        batch.last = false;
        batch.identity_count = 0;
        batch.digest_count = 0;
        batch.call_count = 0;
        batch.lookup_count = 0;
        batch.duplicates = .{ .ids = &batch.ids, .count = &batch.digest_count };
        batch.call_duplicates = .{ .ids = &batch.call_ids, .count = &batch.call_count };
    }

    fn stop(batch: *Batch, failure: ?anyerror, at: u64) void {
        batch.stopped = failure;
        batch.end = if (failure == null) std.math.maxInt(u64) else at;
        batch.last = true;
    }

    fn offered(batch: *const Batch) tool_record.Offered {
        const names = batch.offered_names;
        const imported = names.imported.len != 0;
        const listed = if (names.mcp.len != 0) names.mcp else names.imported;
        return .{
            .rui = names.rui,
            .mcp = if (imported) "" else listed,
            .apps = names.app,
            .imported = if (imported) listed else "",
            .historical_digests = &batch.identity_digests,
            .withdrawn = &batch.withdrawn,
        };
    }

    fn settleFacts(batch: *Batch, workspace: *BashWorkspace) SettleFactsRow {
        return .{ .workspace = workspace, .tool_detail = &batch.tool_detail, .call_model = &batch.call_model, .context = &batch.context };
    }

    fn find(batch: *Batch, value: *const content_domain.Import) ?*Identity {
        for (batch.identities[0..batch.identity_count], batch.identity_digests[0..batch.identity_count]) |*identity, *digest| {
            if (identity.length == value.length and identity.private == value.private and std.mem.eql(u8, digest, &value.digest)) return identity;
        }
        return null;
    }

    fn add(batch: *Batch, value: content_domain.Import) bool {
        if (batch.find(&value) != null) return true;
        if (batch.identity_count == batch_identities) return false;
        const length = std.math.cast(u32, value.length) orelse return false;
        batch.identity_digests[batch.identity_count] = value.digest;
        batch.identities[batch.identity_count] = .{ .length = length, .private = value.private, .form = @backingInt(value.form) };
        batch.identity_count += 1;
        return true;
    }

    noinline fn queueContentReads(batch: *Batch, a: anytype) void {
        var first: u16 = 0;
        while (first < batch.identity_count) {
            const left = batch.identity_count - first;
            const count = @min(@as(u16, if (left > wide_lookup_above) lookup_width else narrow_width), left);
            const chunk = batch.identity_digests[first..][0..count];
            var distinct: u8 = 0;
            for (chunk, 0..) |*digest, index| {
                const seen = for (chunk[0..index]) |*earlier| {
                    if (std.mem.eql(u8, earlier, digest)) break true;
                } else false;
                if (!seen) distinct += 1;
            }
            const visitor = &batch.lookups[batch.lookup_count];
            visitor.* = .{ .batch = batch, .limit = 2 * distinct };
            batch.lookup_count += 1;
            const limit = 2 * @as(u64, distinct) + 1;
            if (count <= narrow_width) {
                if (first + narrow_width <= batch_identities) {
                    a.readEachFrom(content_batch, digestArgs(content_batch, narrow_width, batch.identity_digests[first..][0..narrow_width], count), limit, visitor);
                } else {
                    var padded: [narrow_width][32]u8 = undefined;
                    @memcpy(padded[0..count], chunk);
                    a.readEachFrom(content_batch, digestArgs(content_batch, narrow_width, &padded, count), limit, visitor);
                }
            } else {
                a.readEachFrom(content_batch_wide, digestArgs(content_batch_wide, lookup_width, batch.identity_digests[first..][0..lookup_width], count), limit, visitor);
            }
            first += count;
        }
    }

    fn queueReads(batch: *Batch, a: anytype, operation_id: u64, output: *const ValidatedOutput, io: std.Io, written: bool) !void {
        batch.queueContentReads(a);
        if (batch.history_needed) try batch.queueHistory(a, operation_id, output, io);
        if (!written) return;
        queueDuplicates(a, &batch.ids, batch.digest_count, operation_id, .{ duplicate_items, duplicate_items_wide }, &batch.duplicates);
        queueDuplicates(a, &batch.call_ids, batch.call_count, operation_id, .{ duplicate_calls, duplicate_calls_wide }, &batch.call_duplicates);
    }

    fn queueDuplicates(a: anytype, ids: *DuplicateIds, count: u8, operation_id: u64, comptime reads: anytype, visitor: *DuplicateVisitor) void {
        @setEvalBranchQuota(20_000);
        if (count == 0) return;
        ids.operation_id = operation_id;
        if (count <= narrow_width) {
            a.readEachFrom(reads[0], ids.args(reads[0], narrow_width, count), batch_items + 1, visitor);
        } else a.readEachFrom(reads[1], ids.args(reads[1], batch_items, count), batch_items + 1, visitor);
    }

    fn checkReads(batch: *const Batch) error{CorruptStore}!void {
        for (batch.lookups[0..batch.lookup_count]) |visitor| if (visitor.overflow) return error.CorruptStore;
        if (batch.duplicates.overflow or batch.call_duplicates.overflow) return error.CorruptStore;
    }

    fn duplicate(visitor: *const DuplicateVisitor, index: u8) bool {
        if (visitor.lowest) |lowest| if (lowest == index) return true;
        const digests = &visitor.ids.digests;
        for (digests[0..index]) |*earlier| if (std.mem.eql(u8, earlier, &digests[index])) return true;
        return false;
    }
};

fn recordImport(record: *const OutputMetadataRecord) ?content_domain.Import {
    const length: u64, const private = switch (record.tag) {
        .part => switch (record.part_kind) {
            .summary_text, .reasoning_text => .{ record.decoded_length, false },
            .opaque_block, .output_text, .refusal => return null,
        },
        .extras => .{ record.decoded_length, true },
        .text => .{ record.decoded_length, false },
        .name, .call_id, .arguments, .target, .pattern => .{ record.decoded_length, false },
        .item, .action, .member, .usage => return null,
    };
    return .{ .digest = record.content_digest, .length = length, .private = private };
}

noinline fn collectItems(batch: *Batch, output: *const ValidatedOutput, io: std.Io, start: u64, resuming: bool, offered: ?*const tool_record.Offered, cut: *?u64) void {
    const empty_answer = if (output.answer_length == 0) output.answer_item_ordinal else null;
    var units: ItemUnits = .start(batch, start, resuming, empty_answer, if (offered) |tools| .{ .output = output, .io = io, .offered = tools } else null);
    defer cut.* = units.cut;
    var reader = OutputMetadataReader.init(io, output.metadata) catch |err| return batch.stop(err, start);
    reader.offset = start;
    while (true) {
        const record_start = reader.offset;
        const record = (reader.next() catch |err| return batch.stop(err, record_start)) orelse {
            batch.end = reader.offset;
            batch.last = true;
            return;
        };
        batch.end = units.take(&record, reader.offset) orelse continue;
        return;
    }
}

const ItemUnits = struct {
    batch: *Batch,
    inspection: ?Inspection,
    empty_answer: ?u64,
    resuming: bool,
    unit_start: u64,
    unit_identities: u16,
    unit_calls: u8,
    unit_history: bool,
    unfit: bool,
    boundary: ?PartBoundary,
    cut: ?u64,
    call: CallShape,

    const Inspection = struct { output: *const ValidatedOutput, io: std.Io, offered: *const tool_record.Offered };

    fn start(batch: *Batch, offset: u64, resuming: bool, empty_answer: ?u64, inspection: ?Inspection) ItemUnits {
        batch.reset(offset);
        batch.inspected = inspection != null;
        return .{
            .batch = batch,
            .inspection = inspection,
            .empty_answer = empty_answer,
            .resuming = resuming,
            .unit_start = offset,
            .unit_identities = batch.identity_count,
            .unit_calls = 0,
            .unit_history = false,
            .unfit = false,
            .boundary = null,
            .cut = null,
            .call = .{},
        };
    }

    fn take(units: *ItemUnits, record: *const OutputMetadataRecord, after: u64) ?u64 {
        const batch = units.batch;
        if (record.tag == .item or record.tag == .usage) {
            if (record.tag == .item and !units.unfit and units.empty_answer == record.ordinal and !batch.add(content_domain.empty_content)) units.markUnfit();
            if (units.unfit and batch.digest_count != 0) {
                batch.identity_count = units.unit_identities;
                batch.call_count = units.unit_calls;
                batch.history_needed = units.unit_history;
                return units.unit_start;
            }
            if (record.tag == .item and !units.resuming) {
                batch.ids.digests[batch.digest_count] = record.id_digest;
                batch.digest_count += 1;
            }
            units.unit_start = after;
            units.unit_identities = batch.identity_count;
            units.unit_calls = batch.call_count;
            units.unit_history = batch.history_needed;
            return if (units.unfit or units.resuming or batch.digest_count == batch_items) after else null;
        }
        if (record.tag == .name or record.tag == .call_id or record.tag == .arguments) {
            const fields = (units.call.accept(record.*) catch return null) orelse return null;
            if (!units.unfit) units.takeCall(&fields);
            return null;
        }
        const value = recordImport(record) orelse return null;
        if (units.unfit) return null;
        if (!batch.add(value)) {
            units.markUnfit();
            return null;
        }
        if (record.tag == .extras and record.scope == .part) units.boundary = .{ .offset = after, .identities = batch.identity_count };
        return null;
    }

    fn takeCall(units: *ItemUnits, fields: *const CallShape.Fields) void {
        const batch = units.batch;
        const name, const call_id, const arguments = fields.*;
        for (fields) |*field| if (!batch.add(recordImport(field).?)) return units.markUnfit();
        defer {
            batch.call_ids.digests[batch.call_count] = call_id.content_digest;
            batch.call_count += 1;
        }
        const inspection = units.inspection orelse return;
        if (inspectOutputCall(inspection.io, inspection.output.source, name, arguments, inspection.offered)) |facts| {
            if (facts.tool == null and !facts.removed) {
                batch.history_needed = true;
                if (!batch.add(.ofBytes(tool_defs.removed_tool_result, false))) return units.markUnfit();
            }
            if (tool_defs.classifyCall(&facts)) |code| {
                var buffer: [192]u8 = undefined;
                if (rejectionText(inspection.io, inspection.output, code, &facts, name, &buffer)) |text| {
                    if (!batch.add(.ofBytes(text, false))) return units.markUnfit();
                } else |_| {}
            }
        } else |_| {}
    }

    fn markUnfit(units: *ItemUnits) void {
        units.unfit = true;
        if (units.batch.digest_count != 0) return;
        const at = units.boundary orelse return;
        units.batch.identity_count = at.identities;
        units.cut = at.offset;
    }
};

const PartBoundary = struct { offset: u64, identities: u16 };

fn rejectionText(io: std.Io, output: *const ValidatedOutput, code: tool_proposal.Rejection, facts: *const tool_defs.CallFacts, name: OutputMetadataRecord, buffer: *[192]u8) ![]const u8 {
    var rejected_name: output_format.NameReader = .{ .io = io, .file = output.source, .position = name.start, .end = try name.end() };
    return tool_defs.rejectionResult(code, facts, &rejected_name, name.decoded_length, name.content_digest, buffer);
}

fn validateCandidate(io: std.Io, output: *const ValidatedOutput, candidate: turn_policy.Candidate) !void {
    var reader = try OutputMetadataReader.init(io, output.metadata);
    var shape: turn_policy.OutputShape = .{ .calls = output.call_count };
    while (try reader.next()) |record| switch (record.tag) {
        .item => {
            switch (record.kind) {
                .compaction => if (record.length == 0) {
                    shape.empty_compactions += 1;
                } else {
                    shape.compactions += 1;
                },
                .function_call => shape.calls = @max(shape.calls, 1),
                .web_search_call => shape.web_searches += 1,
                .message => shape.messages += 1,
                .reasoning, .reasoning_deadline, .current_time_reminder, .clock_call, .clock_call_output => {},
            }
        },
        .part => if (record.kind == .message) switch (record.part_kind) {
            .output_text => shape.message_text_bytes += record.decoded_length,
            .refusal => shape.refusals += 1,
            else => {},
        },
        else => {},
    };
    switch (candidate.judge(shape)) {
        .accepted => {},
        .contradictory => return error.InvalidProviderEnvelope,
        .ask_again => return error.SummaryCalledTool,
    }
}

pub const ImportedItem = struct {
    session: []const u8,
    step: history_import.Step,
    dropped_reasoning: u64,
};

pub const SettleSuccess = struct {
    const named = .{
        .{ settle_facts, error.OperationReadFailed },
        .{ settle_facts_offered, error.OperationReadFailed },
        .{ content_batch, error.OutputReadFailed },
        .{ content_batch_wide, error.OutputReadFailed },
        .{ duplicate_items, error.OutputReadFailed },
        .{ duplicate_items_wide, error.OutputReadFailed },
        .{ duplicate_calls, error.OutputReadFailed },
        .{ duplicate_calls_wide, error.OutputReadFailed },
        .{ historical_names, error.OutputReadFailed },
        .{ Approval.Servers, error.OperationReadFailed },
    };
    pub const rounds = transition.rounds(.{
        .facts = .{ .always, error.StatementFailed, named },
        .batch = .{ .paged, error.StatementFailed, named },
    });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(_: *const SettleSuccess) transition.Owner {
        return .chosen;
    }
    pub const pass: transition.Pass = .wide;
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct {
        io: std.Io,
        binding: AttemptBinding,
        output: *const ValidatedOutput,
        faults: Faults,
        batch: *Batch,
        scratch: *SettlementScratch,
        imported: ?*const ImportedItem = null,
        bash: ?action_domain.BashOffer = null,
    };
    pub const Result = ?action_domain.ActionAttemptAdmission;
    pub const Ordinary = store_core.Ordinary.model_success;
    pub const Guards = store_core.Ordinary.model_success;
    pub const Declined = error{};

    input: Input,
    facts: SettleFactsRow = undefined,
    found: store_access.Found = .missing,
    input_waiting: bool = false,
    import_next: history_import.Step.Next = .{ .fits = false },
    oversized: Oversized = .{},
    servers: ?*Approval.Servers.Result = null,
    settlement: Settlement = undefined,

    pub fn step(t: *SettleSuccess, r: *transition.Round(SettleSuccess), ran: ?rounds.At) !transition.Next(SettleSuccess) {
        switch (ran orelse return t.queueFacts(r)) {
            .facts => try t.settleFacts(r),
            .batch => try t.input.batch.checkReads(),
        }
        if (try t.settlement.advance(r, t.input.batch, &t.oversized)) return .{ .round = .batch };
        return t.finish(r);
    }

    pub fn committed(t: *const SettleSuccess) Result {
        return if (t.settlement.started) t.settlement.bash.?.admission() else null;
    }

    noinline fn queueFacts(t: *SettleSuccess, r: *transition.Round(SettleSuccess)) !transition.Next(SettleSuccess) {
        if (r.usesSessionMail()) r.resetDeclarations();
        const batch = t.input.batch;
        const operation_id = t.input.binding.operation_id;
        t.input.scratch.* = .{ .workspace = .{} };
        t.facts = batch.settleFacts(&t.input.scratch.workspace);
        if (t.input.output.call_count != 1 or t.input.imported != null) t.input.bash = null;
        if (t.input.bash) |offer| t.facts.workspace = offer.workspace();
        if (t.input.bash != null) {
            r.readInto(settle_facts_offered, .{ .operation_id = operation_id }, &t.facts, &t.found);
        } else r.readInto(settle_facts, .{ .operation_id = operation_id }, &t.facts, &t.found);
        if (t.input.imported) |item| item.step.queueNext(r, item.session, &t.import_next);
        if (t.input.faults.settlement_trace) |trace| if (r.transactionOpen()) trace.mark(.transaction_active);
        if (r.usesSessionMail() and t.input.output.call_count != 0) {
            t.servers = try Approval.readServers(r, operation_id);
        }
        collectItems(batch, t.input.output, t.input.io, 0, false, null, &t.oversized.cut);
        try batch.queueReads(r, operation_id, t.input.output, t.input.io, false);
        return .{ .round = .facts };
    }

    noinline fn settleFacts(t: *SettleSuccess, r: *transition.Round(SettleSuccess)) !void {
        const io = t.input.io;
        const output = t.input.output;
        const binding = t.input.binding;
        if (!t.found.get()) return error.StaleAttemptBinding;
        try attemptStanding(&t.facts, binding);
        r.own(&t.facts.session.ref);
        const row = &t.facts;
        const batch = t.input.batch;
        batch.offered_names = try offeredNames(row.tool_detail.bytes[0..row.tool_detail.len]);
        const offered = batch.offered_names;
        try settlement_rule.admits(.{
            .found = t.found.get(),
            .frozen = t.facts.frozen_revision != null,
            .invalid_owner = offered.invalid_owner,
            .importing = t.facts.importing,
        }, if (t.input.imported) |item| .{ .next = t.import_next.fits, .same_session = std.mem.eql(u8, &row.session.ref, item.session) } else null);
        const purpose: ModelOperationKind = if (row.compaction) .compaction else .assistant_response;
        try validateCandidate(io, output, .of(purpose, if (compaction_writer.hostWrote(t.facts.imported_call, t.facts.call_codec, t.facts.compaction_instructions)) .host else .provider));
        try t.input.batch.checkReads();

        const positions = try r.positions(row.session);
        t.input_waiting = positions.claim.inputWaiting() orelse return error.CorruptStore;
        const first_item_position = try positions.take(output.item_count);
        t.input.scratch.* = .{ .output = .{} };
        t.settlement = .{
            .bash = if (row.turn_open and !row.compaction and !row.imported_call and !row.stopped) t.input.bash else null,
            .message_cutoff = row.message_cutoff,
            .pages = &t.input.scratch.output,
            .io = io,
            .binding = binding,
            .output = output,
            .faults = t.input.faults,
            .session = row.session,
            .birth_id = row.birth_id.get(),
            .positions = positions,
            .first_item_position = first_item_position,
            .purpose = purpose,
            .tools = batch.offered(),
            .servers = t.servers,
            .entry_base = t.facts.entry_base,
            .permission_mode = t.facts.permission_mode,
            .revision = t.facts.revision.get(),
        };
    }

    noinline fn finish(t: *SettleSuccess, r: *transition.Round(SettleSuccess)) !transition.Next(SettleSuccess) {
        const s = &t.settlement;
        const row = &t.facts;
        const binding = s.binding;
        const output = s.output;
        const output_fact = turn_policy.outputFact(s.purpose, output.call_count);
        const usage = s.usage;
        try resolve_success.queue(r, .{
            .operation_id = binding.operation_id,
            .resolution = @tagName(turn_policy.Resolution.of(output_fact)),
            .content_id = s.answer_id,
            .response_id = optionalText(output.response_id.slice()),
            .model_evidence = .{ .bytes = output.model_evidence.slice() },
            .request_id = optionalText(output.request_id.slice()),
            .item_count = output.item_count,
            .uncached = if (usage) |counts| counts.uncached else null,
            .cache_read = if (usage) |counts| counts.cache_read else null,
            .cache_write = if (usage) |counts| counts.cache_write else null,
            .output = if (usage) |counts| counts.output else null,
            .attempt_ordinal = binding.attempt_ordinal,
            .session = row.session,
        });
        if (output_fact == .compacted) {
            s.positions.event(.{ .compacted = .{ .unchanged = row.unchanged } });
        } else if (output.item_count != 0) {
            s.positions.event(.context_advanced);
        }
        const last_item = if (output.item_count == 0) row.admission_position.get() else s.first_item_position + output.item_count - 1;
        const context = try settledContext(row, output_fact, usage, last_item, if (output.item_count == 0) null else seenTotals(row, s.positions.history));
        const batch = t.input.batch;
        batch.context = context.encode();
        s.positions.writeContext(batch.context.slice(), if (context.base) |base| base.position else 0, if (output_fact == .compacted) binding.operation_id else 0);
        const rejected_from = s.first_item_position + output.item_count;
        const newest = s.positions.head.next_position.get() + s.positions.taken - 1;
        if (newest >= rejected_from) r.write(tool_fulfillment.group_entry, .{ .session = row.session, .operation = binding.operation_id, .position = newest });
        if (turn_policy.completesTurn(output_fact, t.input_waiting)) {
            if (!row.turn_open) return error.StaleAttemptBinding;
            const answer = s.answer_id orelse return error.CorruptOutputMetadata;
            try turn_domain.queueCloseOr(r, s.positions, binding.turn_id, .{ .completed = @intCast(answer) }, &failure_report.Report.empty, error.StaleAttemptBinding);
        } else try turn_domain.queueContinuation(r, binding.turn_id, row.session);
        if (t.input.imported) |item| item.step.queueAdvance(r, row.session, .{ .operation = binding.operation_id, .dropped_reasoning = item.dropped_reasoning });
        if (s.faults.output_commit) return error.InjectedOutputCommitFailure;
        return .commit;
    }
};

fn seenTotals(row: *const SettleFactsRow, added: history_totals.Totals) history_totals.Totals {
    return .{
        .entry = row.history_entry_bytes + added.entry,
        .entry_parts = row.history_entry_parts + added.entry_parts,
        .item = row.history_item_bytes + added.item,
        .result = row.history_result_bytes,
        .result_parts = row.history_result_parts,
    };
}

fn settledContext(row: *const SettleFactsRow, output_fact: turn_policy.OutputFact, usage: ?output_format.Usage, last_item: u64, totals: ?history_totals.Totals) error{CorruptStore}!StoredContext {
    var context = try StoredContext.decode(row.context.slice());
    const call: StoredContext.Binding = .{
        .provider = row.call_provider orelse return error.CorruptStore,
        .codec = row.call_codec orelse return error.CorruptStore,
        .model = row.call_model.*,
    };
    const floor = if (row.floor) |value| value.get() else 0;
    const admission = row.admission_position.get();
    context.usage = .{ .counts = usage, .position = last_item, .result = admission, .floor = floor, .binding = call, .base = context.base, .totals = totals };
    if (output_fact == .compacted) context.base = .{ .position = admission, .floor = floor, .binding = call, .host = compaction_writer.hostWrote(row.imported_call, row.call_codec, row.compaction_instructions) };
    return context;
}

const Oversized = struct {
    cut: ?u64 = null,
    paused: ?Paused = null,

    const Paused = struct {
        item_at: u64,
        region_start: u64,
        progress: ItemProgress,
    };
};

const ItemProgress = struct {
    offset: u64,
    part_count: u64 = 0,
    text_length: u64 = 0,
};

const ContentRow = struct { id: u64, fresh: bool, form: u8 };

const Settlement = struct {
    bash: ?action_domain.BashOffer = null,
    message_cutoff: u64 = 0,
    started: bool = false,
    pages: *OutputPages,
    io: std.Io,
    binding: AttemptBinding,
    output: *const ValidatedOutput,
    faults: Faults,
    session: rsql.SessionHead,
    birth_id: u64,
    positions: *store_access.Positions,
    first_item_position: u64,
    purpose: ModelOperationKind,
    tools: tool_record.Offered,
    servers: ?*const Approval.Servers.Result,
    entry_base: u64,
    permission_mode: bool,
    revision: u64,
    imported_items: u64 = 0,
    imported_calls: u64 = 0,
    entries: u64 = 0,
    answer_id: ?u64 = null,
    usage_seen: bool = false,
    usage: ?output_format.Usage = null,

    fn advance(s: *Settlement, a: anytype, batch: *Batch, oversized: *Oversized) !bool {
        while (true) {
            try s.writeItems(a, batch, oversized);
            if (oversized.paused) |paused| {
                collectItems(batch, s.output, s.io, paused.progress.offset, true, &s.tools, &oversized.cut);
            } else if (batch.last) {
                try s.itemsDone();
                return false;
            } else collectItems(batch, s.output, s.io, batch.end, false, &s.tools, &oversized.cut);
            if (batch.identity_count != 0 or batch.digest_count != 0) {
                try batch.queueReads(a, s.binding.operation_id, s.output, s.io, true);
                return true;
            }
        }
    }

    fn itemsDone(s: *Settlement) !void {
        if (s.imported_items != s.output.item_count or s.imported_calls != s.output.call_count) return error.CorruptOutputMetadata;
        if (s.purpose == .assistant_response and s.output.answer_length != 0 and s.answer_id == null) return error.CorruptOutputMetadata;
    }

    fn content(a: anytype, batch: *Batch, imported: content_domain.Import) !ContentRow {
        const identity = batch.find(&imported) orelse return error.OutputSourceChanged;
        const fresh = identity.content_id == 0;
        if (fresh) identity.content_id = try content_domain.insertRow(a, &imported);
        return .{ .id = identity.content_id, .fresh = fresh, .form = identity.form };
    }

    fn sinkFor(a: anytype, row: ContentRow, length: u64) !?store_access.ContentSink {
        if (!row.fresh or length == 0) return null;
        return try a.contentSink(row.id, length);
    }

    noinline fn writeItems(s: *Settlement, a: anytype, batch: *Batch, oversized: *Oversized) !void {
        if (oversized.paused != null) return s.resumeItem(a, batch, oversized);
        var reader = try OutputMetadataReader.init(s.io, s.output.metadata);
        reader.offset = batch.start;
        var region_start = batch.start;
        var index: u8 = 0;
        var call_index: u8 = 0;
        while (reader.offset < batch.end) {
            const record_start = reader.offset;
            const record = try reader.next() orelse break;
            if (record.tag == .usage) {
                if (s.usage_seen) return error.CorruptOutputMetadata;
                s.usage_seen = true;
                s.usage = record.usage;
                continue;
            }
            if (record.tag != .item) continue;
            defer region_start = reader.offset;
            try BatchOrder.item(record.ordinal, s.imported_items, index, batch.digest_count);
            if (Batch.duplicate(&batch.duplicates, index)) return error.InvalidProviderEnvelope;
            if (record.kind == .function_call and !batch.inspected and try s.callNeedsReads(region_start, reader.offset)) {
                batch.end = region_start;
                batch.last = false;
                batch.stopped = null;
                return;
            }
            s.pages.* = .{};
            var progress: ItemProgress = .{ .offset = region_start };
            const neutral = try s.importItem(a, batch, record, region_start, reader.offset, &progress, oversized.cut) orelse {
                oversized.paused = .{ .item_at = record_start, .region_start = region_start, .progress = progress };
                return;
            };
            try s.recordItem(a, batch, record, batch.ids.digests[index], neutral, call_index);
            if (neutral.call != null) call_index += 1;
            index += 1;
        }
        if (batch.stopped) |err| return err;
    }

    fn resumeItem(s: *Settlement, a: anytype, batch: *Batch, oversized: *Oversized) !void {
        if (batch.stopped) |err| return err;
        const paused = &oversized.paused.?;
        var reader = try OutputMetadataReader.init(s.io, s.output.metadata);
        reader.offset = paused.item_at;
        const record = try reader.next() orelse return error.CorruptOutputMetadata;
        const neutral = try s.importItem(a, batch, record, paused.region_start, reader.offset, &paused.progress, oversized.cut) orelse return;
        oversized.paused = null;
        try s.recordItem(a, batch, record, record.id_digest, neutral, 0);
    }

    fn callNeedsReads(s: *Settlement, start: u64, end: u64) !bool {
        var metadata = try OutputMetadataReader.init(s.io, s.output.metadata);
        metadata.offset = start;
        metadata.length = end;
        var shape: CallShape = .{};
        while (try metadata.next()) |record| {
            if (record.tag == .item) break;
            const name, _, const arguments = try shape.accept(record) orelse continue;
            const facts = try inspectOutputCall(s.io, s.output.source, name, arguments, &s.tools);
            return (facts.tool == null and !facts.removed) or tool_defs.classifyCall(&facts) != null;
        }
        return error.CorruptOutputMetadata;
    }

    fn recordItem(s: *Settlement, a: anytype, batch: *Batch, record: OutputMetadataRecord, id_digest: [32]u8, neutral: ImportedNeutral, call_index: u8) !void {
        const call: ?CallRow = if (neutral.call) |fields| try s.settleCall(a, batch, call_index, &fields) else null;
        const call_ids: [3]?u64 = if (call) |row| row.content_ids else @splat(null);
        a.write(insert_item, .{
            .operation_id = s.binding.operation_id,
            .item_ordinal = record.ordinal,
            .session = s.session,
            .position = s.first_item_position + s.imported_items,
            .kind = @backingInt(record.kind),
            .attempt_ordinal = s.binding.attempt_ordinal,
            .id_digest = id_digest,
            .omits_reasoning_text = record.omit_reasoning_text,
            .phase = @backingInt(record.phase),
            .extras_content_id = neutral.bag,
            .part_count = neutral.part_count,
            .message_content_id = neutral.text,
            .hosted_action = neutral.hosted_action,
            .hosted_pattern_content_id = neutral.pattern,
            .call_failed = neutral.call_failed,
            .call_ordinal = if (call != null) s.imported_calls else null,
            .name_content_id = call_ids[0],
            .call_id_content_id = call_ids[1],
            .arguments_content_id = call_ids[2],
            .rejection_code = if (call) |row| row.settled.rejection() else null,
            .rejection_content_id = if (call) |row| row.rejection_content_id else null,
            .acceptance_position = if (call) |row| row.acceptance_position else null,
            .action_kind = if (call) |*row| row.actionKind() else null,
            .label = if (call) |row| row.label else null,
            .subject = if (call) |row| row.subject else null,
            .field_metadata = if (call) |row| row.field_metadata else null,
        });
        s.positions.event(session_state.proposed(s.binding.operation_id, record.kind == .function_call));
        const publication = output_item.Publication.of(s.purpose, record.kind, neutral.hosted_action != null);
        if (publication.call) try a.registerCorpusPublication(&s.session.ref, s.first_item_position + record.ordinal, .call);
        try s.pages.flush(a, s.binding.operation_id, record.ordinal);
        s.positions.added(.{ .item = s.pages.bytes });
        s.imported_items += 1;
        if (publication.entry) {
            if (try s.output.answerAt(record.ordinal, neutral.text_length, &neutral.text_digest)) |answer| s.answer_id = switch (answer) {
                .empty => (try content(a, batch, content_domain.empty_content)).id,
                .text => neutral.text.?,
            };
            s.entries += 1;
        }
        a.write(insert_entry, .{
            .session = s.session,
            .ordinal = if (publication.entry) s.entry_base + s.entries else null,
            .position = s.first_item_position + record.ordinal,
            .entry_kind = if (publication.entry) 3 else 6,
            .turn_id = s.binding.turn_id,
            .operation_id = s.binding.operation_id,
            .item_ordinal = record.ordinal,
            .content_id = neutral.text,
            .item_kind = @backingInt(record.kind),
            .phase = @backingInt(record.phase),
            .omits_reasoning_text = record.omit_reasoning_text,
            .attempt_ordinal = s.binding.attempt_ordinal,
            .extras_content_id = neutral.bag,
            .part_count = neutral.part_count,
            .name_content_id = call_ids[0],
            .call_id_content_id = call_ids[1],
            .arguments_content_id = call_ids[2],
            .item_parts = s.pages.first,
            .item_part_bytes = s.pages.bytes,
        });
        if (publication.entry) try a.registerCorpusPublication(&s.session.ref, s.first_item_position + record.ordinal, .assistant);
        if (call) |*row| {
            try s.bindCall(a, row);
            s.imported_calls += 1;
        }
    }

    fn importItem(s: *Settlement, a: anytype, batch: *Batch, item: OutputMetadataRecord, metadata_start: u64, metadata_end: u64, progress: *ItemProgress, cut: ?u64) !?ImportedNeutral {
        var metadata = try OutputMetadataReader.init(s.io, s.output.metadata);
        metadata.offset = progress.offset;
        metadata.length = metadata_end;
        var shape: ItemShape = .{ .item = item, .text_length = progress.text_length, .part_count = progress.part_count };
        var call_shape: CallShape = .{};
        var call: ?CallShape.Fields = null;
        var part_bag_length: u64 = 0;
        while (true) {
            if (cut) |at| if (metadata.offset == at) {
                std.debug.assert(shape.idle());
                progress.* = .{ .offset = at, .part_count = shape.part_count, .text_length = shape.text_length };
                return null;
            };
            const record = try metadata.next() orelse break;
            if (record.tag == .item) break;
            if (try call_shape.accept(record)) |fields| {
                if (call != null or fields[2].ordinal != item.ordinal) return error.CorruptOutputMetadata;
                call = fields;
            }
            const import = try shape.accept(record, metadata.offset);
            const id = switch (import) {
                .none => continue,
                .part_text, .target, .pattern => (try s.importDecoded(a, batch, record)).id,
                .part_bag => try s.importBag(a, batch, record, shape.part.?.start, metadata.offset),
                .item_bag => try s.importBag(a, batch, record, metadata_start, metadata.offset),
                .message_text => try s.importMessageText(a, batch, record, metadata_start, metadata.offset),
            };
            switch (import) {
                .target => try s.pages.append(a, s.binding.operation_id, item.ordinal, .{
                    .ordinal = shape.target_count - 1,
                    .array = 3,
                    .kind = 0,
                    .extras_content_id = id,
                }),
                .part_bag => part_bag_length = record.decoded_length,
                .item_bag => s.positions.added(.{ .item = record.decoded_length }),
                else => {},
            }
            const part = shape.took(import, id) orelse continue;
            s.pages.bytes += (if (part.record.part_kind == .opaque_block) 0 else part.record.decoded_length) + part_bag_length;
            part_bag_length = 0;
            try s.pages.append(a, s.binding.operation_id, item.ordinal, .{
                .ordinal = part.ordinal,
                .array = @intCast(@backingInt(part.record.part_array)),
                .kind = @intCast(@backingInt(part.record.part_kind)),
                .text_length = part.textLength(),
                .text_content_id = part.text,
                .extras_content_id = part.extras,
            });
        }
        if (!call_shape.whole() or (call != null) != (item.kind == .function_call)) return error.CorruptOutputMetadata;
        var neutral = try shape.finish();
        neutral.call = call;
        return neutral;
    }

    fn importMessageText(s: *Settlement, a: anytype, batch: *Batch, text: OutputMetadataRecord, start: u64, end: u64) !u64 {
        const row = try content(a, batch, recordImport(&text).?);
        const sink = try sinkFor(a, row, text.decoded_length) orelse return row.id;
        defer sink.close();
        try streamMessageText(s.io, s.output, text, start, end, sink, s.faults);
        return row.id;
    }

    fn importBag(s: *Settlement, a: anytype, batch: *Batch, trailer: OutputMetadataRecord, start: u64, end: u64) !u64 {
        const row = try content(a, batch, recordImport(&trailer).?);
        const sink = try sinkFor(a, row, trailer.decoded_length);
        defer if (sink) |value| value.close();
        try streamBag(s.io, s.output, trailer, start, end, sink, s.faults);
        return row.id;
    }

    fn importDecoded(s: *Settlement, a: anytype, batch: *Batch, part: OutputMetadataRecord) !ContentRow {
        return s.importKept(a, batch, part, null);
    }

    fn importKept(s: *Settlement, a: anytype, batch: *Batch, part: OutputMetadataRecord, head: ?*action_domain.ArgumentsHead) !ContentRow {
        const row = try content(a, batch, recordImport(&part).?);
        const sink = try sinkFor(a, row, part.decoded_length);
        defer if (sink) |value| value.close();
        if (sink == null and head == null) return row;
        if (head) |kept| kept.start(.{ .length = part.decoded_length, .digest = part.content_digest });
        try streamDecoded(s.io, s.output, part, sink, head, s.faults);
        return row;
    }

    fn settleCall(s: *Settlement, a: anytype, batch: *Batch, index: u8, fields: *const CallShape.Fields) !CallRow {
        const name, const call_id, const record = fields.*;
        const name_content_id = (try s.importDecoded(a, batch, name)).id;
        const call_id_content_id = (try s.importDecoded(a, batch, call_id)).id;
        const arguments = try s.importKept(a, batch, record, if (s.bash) |offer| offer.head else null);
        s.positions.added(.{ .item = name.decoded_length + call_id.decoded_length + record.decoded_length });
        if (Batch.duplicate(&batch.call_duplicates, index)) return error.InvalidProviderEnvelope;
        const call_facts = try inspectOutputCall(s.io, s.output.source, name, record, &s.tools);
        const settled = tool_defs.CallSettlement.of(&call_facts, s.permission_mode, s.first_item_position + record.ordinal);
        const rejection_content_id: ?u64 = if (settled.rejection()) |code| id: {
            var buffer: [192]u8 = undefined;
            const text = try rejectionText(s.io, s.output, code, &call_facts, name, &buffer);
            if (s.faults.output_import) return error.InjectedContentImportFailure;
            s.positions.added(.{ .rejection = text.len });
            const value: content_domain.Import = .ofBytes(text, false);
            const row = try content(a, batch, value);
            if (try sinkFor(a, row, value.length)) |sink| {
                defer sink.close();
                try sink.write(text, 0);
            }
            break :id row.id;
        } else null;
        var field_metadata: FieldCertificate.Bytes = undefined;
        for (fields.*, 0..) |field, at| FieldCertificate.write(&field_metadata, at, .{ .length = field.decoded_length, .digest = field.content_digest });
        var subject: ?tool_record.Description = null;
        if (call_facts.subject()) |text| subject = try tool_record.Description.from(text);
        return .{
            .content_ids = .{ name_content_id, call_id_content_id, arguments.id },
            .arguments_form = arguments.form,
            .facts = call_facts,
            .settled = settled,
            .rejection_content_id = rejection_content_id,
            .acceptance_position = if (settled.rejection() != null) try s.positions.take(1) else null,
            .label = try callLabel(&call_facts, s.io, s.output.source, record),
            .subject = subject,
            .field_metadata = field_metadata,
        };
    }

    noinline fn bindCall(s: *Settlement, a: anytype, call: *const CallRow) !void {
        s.positions.event(.{ .call_recorded = .{ .operation = s.binding.operation_id, .rejected = call.settled.rejection() != null } });
        const action = call.settled.accepted() orelse return;
        const action_id = try a.identity(.action_id);
        const runner = call.facts.tool.?.runner();
        const offer = if (action.authorized and runner == .bash) s.bash else null;
        if (offer) |bash| {
            const arguments = FieldCertificate.read(&call.field_metadata, @backingInt(tool_proposal.Field.arguments));
            const launch = try action_domain.BashLaunch.of(.{
                .turn_id = s.binding.turn_id,
                .parent_operation_id = s.binding.operation_id,
                .action_id = action_id,
            }, arguments, call.content_ids[2] orelse return error.CorruptOutputMetadata, call.arguments_form, action.timeout_ms, bash.timeout_ms, s.message_cutoff);
            try bash.fill(try action_domain.BashOffer.sender(s.io), s.session.ref, launch);
            s.started = true;
        }
        a.write(insert_action, .{
            .action_id = action_id,
            .operation_id = s.binding.operation_id,
            .call_ordinal = s.imported_calls,
            .session = s.session,
            .revision = s.revision,
            .authorized = action.authorized,
            .timeout_ms = action.timeout_ms,
            .approval_position = action.approval_position,
            .attempt_timeout_ms = if (offer) |bash| bash.out.timeout_ms else null,
            .sender_handle = if (offer) |bash| bash.out.sender_handle.slice() else null,
        });
        s.positions.actionBound(s.binding.operation_id, action_id, runner, action.authorized, s.started);
        if (action.app) app_call_domain.record(a, action_id, s.session, s.binding.operation_id, call.facts.tool.?.name, action.authorized);
        if (!action.authorized) {
            if (a.usesSessionMail()) {
                const approval: Approval = .{
                    .origin = .{ .ref = s.session.ref, .id = s.birth_id },
                    .action = action_id,
                    .operation = s.binding.operation_id,
                    .ordinal = s.imported_calls,
                    .position = action.approval_position.?,
                    .at = try a.second(),
                    .tool = try .from(call.facts.tool.?.name),
                    .server = try Approval.serverName(s.servers, call.facts.tool.?.name),
                    .label = call.label,
                    .subject = call.subject,
                    .fields = call.content_ids,
                    .certificate = call.field_metadata,
                };
                try approval.publish(a);
            } else try peer.publishApproval(a, &s.session.ref, action_id, &s.session.ref, null);
        }
    }
};

const CallRow = struct {
    content_ids: [3]?u64,
    arguments_form: u8,
    facts: tool_defs.CallFacts,
    settled: tool_defs.CallSettlement,
    rejection_content_id: ?u64,
    acceptance_position: ?u64,
    label: ?tool_record.Description,
    subject: ?tool_record.Description,
    field_metadata: FieldCertificate.Bytes,

    fn actionKind(row: *const CallRow) ?u64 {
        return if (row.settled.accepted() != null) 1 else null;
    }
};

const BatchOrder = struct {
    fn item(ordinal: u64, imported: u64, index: u8, collected: u8) error{CorruptOutputMetadata}!void {
        if (ordinal != imported or index == collected) return error.CorruptOutputMetadata;
    }
};

const CallShape = struct {
    name: ?OutputMetadataRecord = null,
    call_id: ?OutputMetadataRecord = null,

    const Fields = [3]OutputMetadataRecord;

    fn accept(self: *CallShape, record: OutputMetadataRecord) error{CorruptOutputMetadata}!?Fields {
        switch (record.tag) {
            .name => self.name = record,
            .call_id => self.call_id = record,
            .arguments => {
                const fields: Fields = .{
                    self.name orelse return error.CorruptOutputMetadata,
                    self.call_id orelse return error.CorruptOutputMetadata,
                    record,
                };
                for (fields) |field| if (field.ordinal != record.ordinal or field.kind != .function_call) return error.CorruptOutputMetadata;
                self.* = .{};
                return fields;
            },
            else => {},
        }
        return null;
    }

    fn whole(self: CallShape) bool {
        return self.name == null and self.call_id == null;
    }
};

const ImportedNeutral = struct { bag: u64, part_count: u64, text: ?u64, text_length: u64, text_digest: [32]u8, hosted_action: ?u64, pattern: ?u64, call_failed: bool, call: ?CallShape.Fields = null };

const ItemShape = struct {
    item: OutputMetadataRecord,
    text_length: u64,
    part_count: u64,
    part: ?Part = null,
    bag: ?u64 = null,
    text: ?u64 = null,
    text_record: ?OutputMetadataRecord = null,
    action: ?OutputMetadataRecord = null,
    pattern: ?u64 = null,
    target_count: u64 = 0,

    const Part = struct {
        ordinal: u64,
        record: OutputMetadataRecord,
        start: u64,
        text: ?u64 = null,
        extras: u64 = 0,

        fn textLength(self: Part) ?u64 {
            return switch (self.record.part_kind) {
                .output_text, .refusal => self.record.decoded_length,
                .opaque_block, .summary_text, .reasoning_text => null,
            };
        }
    };

    const Import = enum { none, part_text, part_bag, item_bag, message_text, target, pattern };

    fn idle(self: ItemShape) bool {
        return self.part == null and self.bag == null and self.text == null and self.action == null;
    }

    fn accept(self: *ItemShape, record: OutputMetadataRecord, offset: u64) error{ CorruptOutputMetadata, Overflow }!Import {
        if (record.ordinal != self.item.ordinal or record.kind != self.item.kind) return error.CorruptOutputMetadata;
        switch (record.tag) {
            .part => {
                if (self.part != null or self.bag != null) return error.CorruptOutputMetadata;
                self.part = .{ .ordinal = self.part_count, .record = record, .start = offset };
                switch (record.part_kind) {
                    .opaque_block => return .none,
                    .output_text, .refusal => {
                        if (self.item.kind != .message) return error.CorruptOutputMetadata;
                        self.text_length = try std.math.add(u64, self.text_length, record.decoded_length);
                        return .none;
                    },
                    .summary_text, .reasoning_text => return if (self.item.kind != .reasoning) error.CorruptOutputMetadata else .part_text,
                }
            },
            .extras => switch (record.scope) {
                .part => return if (self.part == null) error.CorruptOutputMetadata else .part_bag,
                .item => return if (self.part != null or self.bag != null) error.CorruptOutputMetadata else .item_bag,
            },
            .text => {
                if (self.bag == null or self.text != null or record.decoded_length != self.text_length) return error.CorruptOutputMetadata;
                self.text_record = record;
                return .message_text;
            },
            .action => {
                if (self.item.kind != .web_search_call or self.action != null) return error.CorruptOutputMetadata;
                self.action = record;
                return .none;
            },
            .target => {
                if (self.action == null or self.pattern != null or self.target_count == codec_abi.max_hosted_targets) return error.CorruptOutputMetadata;
                self.target_count += 1;
                return .target;
            },
            .pattern => return if (self.action == null or self.pattern != null) error.CorruptOutputMetadata else .pattern,
            .member, .name, .call_id, .arguments => return .none,
            .usage => return error.CorruptOutputMetadata,
            .item => unreachable,
        }
    }

    fn took(self: *ItemShape, import: Import, id: u64) ?Part {
        switch (import) {
            .none, .target => {},
            .part_text => self.part.?.text = id,
            .item_bag => self.bag = id,
            .message_text => self.text = id,
            .pattern => self.pattern = id,
            .part_bag => {
                var closed = self.part.?;
                closed.extras = id;
                self.part = null;
                self.part_count += 1;
                return closed;
            },
        }
        return null;
    }

    fn finish(self: ItemShape) error{CorruptOutputMetadata}!ImportedNeutral {
        if (self.part != null or (self.text != null) != (self.item.kind == .message) or
            (self.action != null) != (self.item.kind == .web_search_call)) return error.CorruptOutputMetadata;
        return .{
            .bag = self.bag orelse return error.CorruptOutputMetadata,
            .part_count = self.part_count,
            .text = self.text,
            .text_length = if (self.text_record) |record| record.decoded_length else 0,
            .text_digest = if (self.text_record) |record| record.content_digest else @splat(0),
            .hosted_action = if (self.action) |call| @backingInt(call.action) else null,
            .pattern = self.pattern,
            .call_failed = if (self.action) |call| call.call_failed else false,
        };
    }
};

test "an item batch closes at a whole unit: when it is full, resuming, or a unit does not fit" {
    const R = OutputMetadataRecord;
    const record = struct {
        fn part(n: u8) R {
            return .{ .tag = .part, .kind = .reasoning, .start = 0, .length = 0, .part_kind = .summary_text, .part_array = .summary, .decoded_length = n, .content_digest = @splat(n) };
        }
        fn opaquePart(n: u8) R {
            return .{ .tag = .part, .kind = .reasoning, .start = 0, .length = 0, .part_kind = .opaque_block, .part_array = .summary, .decoded_length = n, .content_digest = @splat(n) };
        }
        fn bag(n: u8, scope: output_format.BagScope) R {
            return .{ .tag = .extras, .kind = .reasoning, .start = 0, .length = 0, .scope = scope, .decoded_length = n, .content_digest = @splat(n) };
        }
        fn item(ordinal: u64) R {
            return .{ .tag = .item, .kind = .reasoning, .ordinal = ordinal, .start = 0, .length = 0, .id_digest = @splat(@intCast(ordinal + 1)) };
        }
        fn field(tag: output_format.OutputRecordTag, n: u8) R {
            return .{ .tag = tag, .kind = .function_call, .start = 0, .length = 0, .decoded_length = n, .content_digest = @splat(n) };
        }
        const usage: R = .{ .tag = .usage, .start = 0, .length = 0, .usage = .{ .uncached = 0, .cache_read = 0, .cache_write = 0, .output = 0 } };
    };
    const Step = struct { record: R, closes: ?u64 = null };
    const Case = struct {
        prefill: u16 = 0,
        resuming: bool = false,
        answer_length: u64 = 1,
        answer_item_ordinal: ?u64 = null,
        steps: []const Step,
        identities: u16,
        digests: u8,
        cut: ?u64 = null,
    };
    const cases = [_]Case{
        .{ .steps = &.{ .{ .record = record.part(1) }, .{ .record = record.bag(2, .part) }, .{ .record = record.bag(3, .item) }, .{ .record = record.item(0) }, .{ .record = record.usage } }, .identities = 3, .digests = 1 },
        .{ .steps = &.{ .{ .record = record.part(1) }, .{ .record = record.part(1) }, .{ .record = record.opaquePart(2) }, .{ .record = record.item(0) } }, .identities = 1, .digests = 1 },
        .{ .steps = &.{ .{ .record = record.field(.name, 1) }, .{ .record = record.field(.call_id, 2) }, .{ .record = record.field(.arguments, 3) }, .{ .record = record.item(0) } }, .identities = 3, .digests = 1 },
        .{ .resuming = true, .steps = &.{ .{ .record = record.part(1) }, .{ .record = record.item(0), .closes = 20 } }, .identities = 1, .digests = 0 },
        .{ .resuming = true, .steps = &.{.{ .record = record.usage, .closes = 10 }}, .identities = 0, .digests = 0 },
        .{ .prefill = batch_identities - 1, .steps = &.{ .{ .record = record.item(0) }, .{ .record = record.part(1) }, .{ .record = record.part(2) }, .{ .record = record.part(3) }, .{ .record = record.item(1), .closes = 10 } }, .identities = batch_identities - 1, .digests = 1 },
        .{ .prefill = batch_identities - 1, .steps = &.{ .{ .record = record.item(0) }, .{ .record = record.part(1) }, .{ .record = record.part(2) }, .{ .record = record.usage, .closes = 10 } }, .identities = batch_identities - 1, .digests = 1 },
        .{ .prefill = batch_identities - 2, .steps = &.{ .{ .record = record.item(0) }, .{ .record = record.part(1) }, .{ .record = record.bag(2, .part) }, .{ .record = record.part(3) }, .{ .record = record.item(1), .closes = 10 } }, .identities = batch_identities - 2, .digests = 1 },
        .{ .prefill = batch_identities - 2, .steps = &.{ .{ .record = record.part(1) }, .{ .record = record.bag(2, .part) }, .{ .record = record.part(3) }, .{ .record = record.part(4) }, .{ .record = record.item(0), .closes = 50 } }, .identities = batch_identities, .digests = 1, .cut = 20 },
        .{ .prefill = batch_identities - 2, .steps = &.{ .{ .record = record.part(1) }, .{ .record = record.bag(2, .item) }, .{ .record = record.part(3) }, .{ .record = record.item(0), .closes = 40 } }, .identities = batch_identities, .digests = 1 },
        .{ .prefill = batch_identities - 1, .steps = &.{ .{ .record = record.part(1) }, .{ .record = record.part(2) }, .{ .record = record.item(0), .closes = 30 } }, .identities = batch_identities, .digests = 1 },
        .{ .prefill = batch_identities - 1, .resuming = true, .steps = &.{ .{ .record = record.part(1) }, .{ .record = record.part(2) }, .{ .record = record.item(0), .closes = 30 } }, .identities = batch_identities, .digests = 0 },
        .{ .prefill = batch_identities, .answer_length = 0, .answer_item_ordinal = 0, .steps = &.{.{ .record = record.item(0), .closes = 10 }}, .identities = batch_identities, .digests = 1 },
        .{ .prefill = batch_identities, .answer_length = 0, .answer_item_ordinal = 0, .steps = &.{ .{ .record = record.item(1) }, .{ .record = record.item(0), .closes = 10 } }, .identities = batch_identities, .digests = 1 },
        .{ .prefill = batch_identities, .answer_length = 1, .answer_item_ordinal = 0, .steps = &.{ .{ .record = record.item(0) }, .{ .record = record.item(1) } }, .identities = batch_identities, .digests = 2 },
        .{ .answer_length = 0, .answer_item_ordinal = 0, .steps = &.{ .{ .record = record.item(0) }, .{ .record = record.item(1) } }, .identities = 1, .digests = 2 },
        .{ .answer_length = 0, .answer_item_ordinal = null, .steps = &.{.{ .record = record.item(0) }}, .identities = 0, .digests = 1 },
    };
    const batch = try std.testing.allocator.create(Batch);
    defer std.testing.allocator.destroy(batch);
    for (cases, 0..) |case, at| {
        errdefer std.debug.print("case {d}\n", .{at});
        var units: ItemUnits = .start(batch, 0, case.resuming, if (case.answer_length == 0) case.answer_item_ordinal else null, null);
        for (0..case.prefill) |index| {
            var digest: [32]u8 = @splat(0xff);
            std.mem.writeInt(u16, digest[0..2], @intCast(index), .little);
            try std.testing.expect(batch.add(.{ .digest = digest, .length = 1, .private = false }));
        }
        units.unit_identities = batch.identity_count;
        for (case.steps, 1..) |step, index| try std.testing.expectEqual(step.closes, units.take(&step.record, 10 * index));
        try std.testing.expectEqual(case.identities, batch.identity_count);
        try std.testing.expectEqual(case.digests, batch.digest_count);
        try std.testing.expectEqual(case.cut, units.cut);
    }
}

test "an item batch closes at its item limit" {
    const batch = try std.testing.allocator.create(Batch);
    defer std.testing.allocator.destroy(batch);
    var units: ItemUnits = .start(batch, 7, false, null, null);
    for (1..batch_items + 1) |index| {
        const item: OutputMetadataRecord = .{ .tag = .item, .kind = .message, .ordinal = index, .start = 0, .length = 0 };
        try std.testing.expectEqual(if (index == batch_items) @as(?u64, index) else null, units.take(&item, index));
    }
    try std.testing.expectEqual(@as(u8, batch_items), batch.digest_count);
}

test "a call's name and call id, in either order, close with arguments of the same function call item" {
    const R = OutputMetadataRecord;
    const field = struct {
        fn of(tag: output_format.OutputRecordTag, ordinal: u64) R {
            return .{ .tag = tag, .kind = .function_call, .ordinal = ordinal, .start = ordinal, .length = 0 };
        }
        fn kinded(tag: output_format.OutputRecordTag, kind: output_format.OutputItemKind) R {
            return .{ .tag = tag, .kind = kind, .start = 0, .length = 0 };
        }
    };
    const Outcome = enum { waits, closes, corrupt };
    const Step = struct { record: R, outcome: Outcome };
    const Case = struct { steps: []const Step, whole: bool };
    const cases = [_]Case{
        .{ .whole = true, .steps = &.{ .{ .record = field.of(.name, 0), .outcome = .waits }, .{ .record = field.of(.call_id, 0), .outcome = .waits }, .{ .record = field.of(.arguments, 0), .outcome = .closes } } },
        .{ .whole = true, .steps = &.{ .{ .record = field.of(.call_id, 2), .outcome = .waits }, .{ .record = field.of(.name, 2), .outcome = .waits }, .{ .record = field.of(.arguments, 2), .outcome = .closes } } },
        .{ .whole = true, .steps = &.{ .{ .record = field.of(.name, 0), .outcome = .waits }, .{ .record = field.kinded(.item, .function_call), .outcome = .waits }, .{ .record = field.kinded(.extras, .function_call), .outcome = .waits }, .{ .record = field.of(.call_id, 0), .outcome = .waits }, .{ .record = field.of(.arguments, 0), .outcome = .closes } } },
        .{ .whole = true, .steps = &.{} },
        .{ .whole = false, .steps = &.{.{ .record = field.of(.name, 0), .outcome = .waits }} },
        .{ .whole = false, .steps = &.{.{ .record = field.of(.call_id, 0), .outcome = .waits }} },
        .{ .whole = false, .steps = &.{.{ .record = field.of(.arguments, 0), .outcome = .corrupt }} },
        .{ .whole = false, .steps = &.{ .{ .record = field.of(.name, 0), .outcome = .waits }, .{ .record = field.of(.arguments, 0), .outcome = .corrupt } } },
        .{ .whole = false, .steps = &.{ .{ .record = field.of(.call_id, 0), .outcome = .waits }, .{ .record = field.of(.arguments, 0), .outcome = .corrupt } } },
        .{ .whole = false, .steps = &.{ .{ .record = field.of(.name, 1), .outcome = .waits }, .{ .record = field.of(.call_id, 0), .outcome = .waits }, .{ .record = field.of(.arguments, 0), .outcome = .corrupt } } },
        .{ .whole = false, .steps = &.{ .{ .record = field.of(.name, 0), .outcome = .waits }, .{ .record = field.of(.call_id, 1), .outcome = .waits }, .{ .record = field.of(.arguments, 0), .outcome = .corrupt } } },
        .{ .whole = false, .steps = &.{ .{ .record = field.kinded(.name, .message), .outcome = .waits }, .{ .record = field.of(.call_id, 0), .outcome = .waits }, .{ .record = field.of(.arguments, 0), .outcome = .corrupt } } },
        .{ .whole = false, .steps = &.{ .{ .record = field.of(.name, 0), .outcome = .waits }, .{ .record = field.kinded(.call_id, .message), .outcome = .waits }, .{ .record = field.of(.arguments, 0), .outcome = .corrupt } } },
        .{ .whole = false, .steps = &.{ .{ .record = field.of(.name, 0), .outcome = .waits }, .{ .record = field.of(.call_id, 0), .outcome = .waits }, .{ .record = field.kinded(.arguments, .message), .outcome = .corrupt } } },
        .{ .whole = true, .steps = &.{ .{ .record = field.of(.name, 0), .outcome = .waits }, .{ .record = field.of(.call_id, 0), .outcome = .waits }, .{ .record = field.of(.arguments, 0), .outcome = .closes }, .{ .record = field.of(.arguments, 0), .outcome = .corrupt } } },
    };
    for (cases, 0..) |case, at| {
        errdefer std.debug.print("case {d}\n", .{at});
        var shape: CallShape = .{};
        for (case.steps) |step| switch (step.outcome) {
            .corrupt => try std.testing.expectError(error.CorruptOutputMetadata, shape.accept(step.record)),
            .waits => try std.testing.expectEqual(null, try shape.accept(step.record)),
            .closes => {
                const fields = (try shape.accept(step.record)).?;
                try std.testing.expectEqual(.name, fields[0].tag);
                try std.testing.expectEqual(.call_id, fields[1].tag);
                try std.testing.expectEqual(step.record, fields[2]);
            },
        };
        if (case.steps.len == 0 or case.steps[case.steps.len - 1].outcome != .corrupt) try std.testing.expectEqual(case.whole, shape.whole());
    }
}

test "a written item is the next one its batch collected, in ordinal order" {
    const item_cases = [_]struct { ordinal: u64, imported: u64, index: u8, collected: u8, ok: bool }{
        .{ .ordinal = 0, .imported = 0, .index = 0, .collected = 1, .ok = true },
        .{ .ordinal = 4, .imported = 4, .index = 2, .collected = 3, .ok = true },
        .{ .ordinal = 4, .imported = 4, .index = 2, .collected = 2, .ok = false },
        .{ .ordinal = 0, .imported = 0, .index = 0, .collected = 0, .ok = false },
        .{ .ordinal = 5, .imported = 4, .index = 0, .collected = 3, .ok = false },
        .{ .ordinal = 3, .imported = 4, .index = 0, .collected = 3, .ok = false },
        .{ .ordinal = 5, .imported = 4, .index = 3, .collected = 3, .ok = false },
    };
    for (item_cases) |case| {
        const judged = BatchOrder.item(case.ordinal, case.imported, case.index, case.collected);
        if (case.ok) try judged else try std.testing.expectError(error.CorruptOutputMetadata, judged);
    }
}

test "a web search takes at most the hosted target cap" {
    var shape: ItemShape = .{ .item = .{ .tag = .item, .kind = .web_search_call, .start = 0, .length = 0 }, .text_length = 0, .part_count = 0 };
    const target: OutputMetadataRecord = .{ .tag = .target, .kind = .web_search_call, .start = 0, .length = 0 };
    try std.testing.expectEqual(ItemShape.Import.none, try shape.accept(.{ .tag = .action, .kind = .web_search_call, .start = 0, .length = 0 }, 0));
    for (0..codec_abi.max_hosted_targets) |_| try std.testing.expectEqual(ItemShape.Import.target, try shape.accept(target, 0));
    try std.testing.expectError(error.CorruptOutputMetadata, shape.accept(target, 0));
}

test "an output item's records arrive in its shape: parts close with their bags, then the item bag, then a message's text" {
    const R = OutputMetadataRecord;
    const Step = struct { record: R, import: ?ItemShape.Import };
    const Case = struct { kind: output_format.OutputItemKind, steps: []const Step, finished: bool, text_length: u64 = 0, part_count: u64 = 0 };
    const part = struct {
        fn of(kind: output_format.OutputItemKind, part_kind: output_format.PartKind, length: u64) R {
            return .{ .tag = .part, .kind = kind, .start = 0, .length = 0, .part_kind = part_kind, .decoded_length = length };
        }
        fn tagged(kind: output_format.OutputItemKind, tag: output_format.OutputRecordTag) R {
            return .{ .tag = tag, .kind = kind, .start = 0, .length = 0 };
        }
        fn bag(kind: output_format.OutputItemKind, scope: output_format.BagScope) R {
            return .{ .tag = .extras, .kind = kind, .start = 0, .length = 0, .scope = scope };
        }
        fn text(length: u64) R {
            return .{ .tag = .text, .kind = .message, .start = 0, .length = 0, .decoded_length = length };
        }
    };
    const cases = [_]Case{
        .{ .kind = .message, .finished = true, .steps = &.{
            .{ .record = part.of(.message, .output_text, 3), .import = .none },
            .{ .record = part.bag(.message, .part), .import = .part_bag },
            .{ .record = part.bag(.message, .item), .import = .item_bag },
            .{ .record = part.text(3), .import = .message_text },
        } },
        .{ .kind = .message, .finished = false, .steps = &.{.{ .record = part.bag(.message, .item), .import = .item_bag }} },
        .{ .kind = .message, .finished = false, .steps = &.{
            .{ .record = part.of(.message, .refusal, 3), .import = .none },
            .{ .record = part.bag(.message, .part), .import = .part_bag },
            .{ .record = part.bag(.message, .item), .import = .item_bag },
            .{ .record = part.text(4), .import = null },
        } },
        .{ .kind = .message, .finished = false, .steps = &.{.{ .record = part.text(0), .import = null }} },
        .{ .kind = .message, .finished = false, .steps = &.{
            .{ .record = part.of(.message, .output_text, 1), .import = .none },
            .{ .record = part.of(.message, .output_text, 1), .import = null },
        } },
        .{ .kind = .message, .finished = false, .steps = &.{
            .{ .record = part.of(.message, .output_text, 1), .import = .none },
            .{ .record = part.bag(.message, .item), .import = null },
        } },
        .{ .kind = .message, .finished = false, .steps = &.{.{ .record = part.bag(.message, .part), .import = null }} },
        .{ .kind = .message, .finished = false, .steps = &.{.{ .record = part.of(.message, .summary_text, 1), .import = null }} },
        .{ .kind = .reasoning, .finished = true, .steps = &.{
            .{ .record = part.of(.reasoning, .summary_text, 5), .import = .part_text },
            .{ .record = part.bag(.reasoning, .part), .import = .part_bag },
            .{ .record = part.of(.reasoning, .opaque_block, 0), .import = .none },
            .{ .record = part.bag(.reasoning, .part), .import = .part_bag },
            .{ .record = part.bag(.reasoning, .item), .import = .item_bag },
        } },
        .{ .kind = .reasoning, .finished = false, .steps = &.{.{ .record = part.of(.reasoning, .output_text, 1), .import = null }} },
        .{ .kind = .reasoning, .finished = false, .steps = &.{
            .{ .record = part.of(.reasoning, .reasoning_text, 1), .import = .part_text },
            .{ .record = part.bag(.reasoning, .item), .import = null },
        } },
        .{ .kind = .web_search_call, .finished = true, .steps = &.{
            .{ .record = part.bag(.web_search_call, .item), .import = .item_bag },
            .{ .record = part.tagged(.web_search_call, .action), .import = .none },
            .{ .record = part.tagged(.web_search_call, .target), .import = .target },
            .{ .record = part.tagged(.web_search_call, .target), .import = .target },
            .{ .record = part.tagged(.web_search_call, .pattern), .import = .pattern },
        } },
        .{ .kind = .web_search_call, .finished = false, .steps = &.{.{ .record = part.bag(.web_search_call, .item), .import = .item_bag }} },
        .{ .kind = .web_search_call, .finished = false, .steps = &.{.{ .record = part.tagged(.web_search_call, .target), .import = null }} },
        .{ .kind = .web_search_call, .finished = false, .steps = &.{
            .{ .record = part.tagged(.web_search_call, .action), .import = .none },
            .{ .record = part.tagged(.web_search_call, .action), .import = null },
        } },
        .{ .kind = .web_search_call, .finished = false, .steps = &.{
            .{ .record = part.tagged(.web_search_call, .action), .import = .none },
            .{ .record = part.tagged(.web_search_call, .pattern), .import = .pattern },
            .{ .record = part.tagged(.web_search_call, .target), .import = null },
        } },
        .{ .kind = .message, .finished = false, .steps = &.{.{ .record = part.tagged(.message, .action), .import = null }} },
        .{ .kind = .function_call, .finished = true, .steps = &.{
            .{ .record = part.tagged(.function_call, .name), .import = .none },
            .{ .record = part.tagged(.function_call, .arguments), .import = .none },
            .{ .record = part.bag(.function_call, .item), .import = .item_bag },
        } },
        .{ .kind = .reasoning, .finished = false, .steps = &.{.{ .record = part.tagged(.reasoning, .usage), .import = null }} },
        .{ .kind = .reasoning, .finished = false, .steps = &.{.{ .record = part.bag(.message, .item), .import = null }} },
        .{ .kind = .reasoning, .finished = false, .steps = &.{.{ .record = .{ .tag = .extras, .kind = .reasoning, .ordinal = 1, .start = 0, .length = 0 }, .import = null }} },
        .{ .kind = .message, .finished = true, .text_length = 4, .part_count = 2, .steps = &.{
            .{ .record = part.of(.message, .output_text, 3), .import = .none },
            .{ .record = part.bag(.message, .part), .import = .part_bag },
            .{ .record = part.bag(.message, .item), .import = .item_bag },
            .{ .record = part.text(7), .import = .message_text },
        } },
        .{ .kind = .message, .finished = false, .text_length = 4, .steps = &.{
            .{ .record = part.of(.message, .output_text, 3), .import = .none },
            .{ .record = part.bag(.message, .part), .import = .part_bag },
            .{ .record = part.bag(.message, .item), .import = .item_bag },
            .{ .record = part.text(3), .import = null },
        } },
    };
    for (cases, 0..) |case, number| {
        errdefer std.debug.print("case {d}\n", .{number});
        var shape: ItemShape = .{ .item = .{ .tag = .item, .kind = case.kind, .start = 0, .length = 0 }, .text_length = case.text_length, .part_count = case.part_count };
        var next_part = case.part_count;
        var refused = false;
        for (case.steps, 0..) |step, id| {
            const want = step.import orelse {
                try std.testing.expectError(error.CorruptOutputMetadata, shape.accept(step.record, id));
                refused = true;
                break;
            };
            const import = try shape.accept(step.record, id);
            try std.testing.expectEqual(want, import);
            if (import != .none) {
                const closed = shape.took(import, id + 100);
                try std.testing.expectEqual(import == .part_bag, closed != null);
                if (closed) |row| {
                    try std.testing.expectEqual(next_part, row.ordinal);
                    try std.testing.expectEqual(@as(u64, id + 100), row.extras);
                    next_part += 1;
                }
            }
        }
        if (refused) continue;
        if (case.finished) {
            const done = try shape.finish();
            try std.testing.expectEqual(shape.part_count, done.part_count);
        } else try std.testing.expectError(error.CorruptOutputMetadata, shape.finish());
    }
}

fn excerpt(io: std.Io, source: std.Io.File, record: OutputMetadataRecord, buffer: []u8) ![]const u8 {
    var reader: output_format.NameReader = .{ .io = io, .file = source, .position = record.start, .end = try record.end() };
    var length: usize = 0;
    while (length < buffer.len) : (length += 1) buffer[length] = try reader.next() orelse break;
    return buffer[0..length];
}

fn writeChecked(sink: ?store_access.ContentSink, hash: *std.crypto.hash.sha2.Sha256, bytes: []const u8, written: *u64, length: u64) !void {
    if (bytes.len > length - written.*) return error.OutputSourceChanged;
    hash.update(bytes);
    if (sink) |value| try value.write(bytes, written.*);
    written.* += bytes.len;
}

noinline fn streamBag(io: std.Io, output: *const ValidatedOutput, trailer: OutputMetadataRecord, start: u64, end: u64, sink: ?store_access.ContentSink, faults: Faults) !void {
    var members = try OutputMetadataReader.init(io, output.metadata);
    members.offset = start;
    members.length = end;
    var copy: content_domain.HashedWindow(import_window_bytes) = .{ .hash = content_string.hasher() };
    var written: u64 = 0;
    var first = true;
    while (try members.next()) |member| {
        if (!member.memberOf(&trailer)) continue;
        if (!first) try writeChecked(sink, &copy.hash, ",", &written, trailer.decoded_length);
        first = false;
        const member_end = try member.end();
        if (member_end > output.source_length) return error.CorruptOutputMetadata;
        var offset = member.start;
        while (offset < member_end) {
            const wanted: usize = @intCast(@min(member_end - offset, copy.window.len));
            const count = try output.source.readPositionalAll(io, copy.window[0..wanted], offset);
            if (count != wanted or faults.output_read) return error.OutputSourceReadFailed;
            try writeChecked(sink, &copy.hash, copy.window[0..count], &written, trailer.decoded_length);
            if (faults.output_import) return error.InjectedOutputImportFailure;
            offset += count;
        }
    }
    if (!trailer.holds(written, &copy.hash.finalResult())) return error.OutputSourceChanged;
}

noinline fn streamMessageText(io: std.Io, output: *const ValidatedOutput, text: OutputMetadataRecord, start: u64, end: u64, sink: store_access.ContentSink, faults: Faults) !void {
    var parts = try OutputMetadataReader.init(io, output.metadata);
    parts.offset = start;
    parts.length = end;
    var decoded: content_domain.HashedWindow(import_window_bytes) = .{ .hash = content_string.hasher() };
    var written: u64 = 0;
    while (try parts.next()) |part| {
        if (part.tag != .part or (part.part_kind != .output_text and part.part_kind != .refusal)) continue;
        try writeDecoded(io, output, .{ .sink = sink }, &decoded, part, &written, text.decoded_length);
        if (faults.output_import) return error.InjectedOutputImportFailure;
    }
    if (!text.holds(written, &decoded.hash.finalResult())) return error.OutputSourceChanged;
}

noinline fn streamDecoded(io: std.Io, output: *const ValidatedOutput, part: OutputMetadataRecord, sink: ?store_access.ContentSink, head: ?*action_domain.ArgumentsHead, faults: Faults) !void {
    var decoded: content_domain.HashedWindow(import_window_bytes) = .{ .hash = content_string.hasher() };
    var written: u64 = 0;
    try writeDecoded(io, output, .{ .sink = sink, .head = head }, &decoded, part, &written, part.decoded_length);
    if (faults.output_import) return error.InjectedOutputImportFailure;
    if (!part.holds(written, &decoded.hash.finalResult())) return error.OutputSourceChanged;
}

const DecodedTarget = struct {
    sink: ?store_access.ContentSink,
    head: ?*action_domain.ArgumentsHead = null,

    fn write(target: DecodedTarget, hash: *std.crypto.hash.sha2.Sha256, bytes: []const u8, written: *u64, length: u64) !void {
        if (target.head) |head| head.keep(written.*, bytes);
        try writeChecked(target.sink, hash, bytes, written, length);
    }
};

fn writeDecoded(io: std.Io, output: *const ValidatedOutput, target: DecodedTarget, decoded: *content_domain.HashedWindow(import_window_bytes), part: OutputMetadataRecord, written: *u64, length: u64) !void {
    if (try part.end() > output.source_length) return error.CorruptOutputMetadata;
    var count: usize = 0;
    var text: output_format.EncodedStringWindow(import_window_bytes) = .{ .io = io, .file = output.source, .position = part.start, .end = try part.end() };
    while (try text.next()) |byte| {
        decoded.window[count] = byte;
        count += 1;
        if (count == decoded.window.len) {
            try target.write(&decoded.hash, &decoded.window, written, length);
            count = 0;
        }
    }
    try target.write(&decoded.hash, decoded.window[0..count], written, length);
}

noinline fn callLabel(facts: *const tool_defs.CallFacts, io: std.Io, file: std.Io.File, arguments: OutputMetadataRecord) !?tool_record.Description {
    switch (facts.lineSource()) {
        .none => return null,
        .text => |text| {
            var line: tool_record.Description = .{ .len = 0 };
            try line.set(text);
            return line;
        },
        .description => |name| {
            var fallback: tool_record.Description = .{ .len = 0 };
            try fallback.set(name);
            var source: output_format.JsonStringSource = .{
                .encoded = .{ .io = io, .file = file, .position = arguments.start, .end = try arguments.end() },
            };
            const range = try mcp_arguments.descriptionRange(&source) orelse return fallback;
            source = .{ .encoded = .{ .io = io, .file = file, .position = arguments.start, .end = try arguments.end() } };
            for (0..@intCast(range.start)) |_| _ = try source.take();
            var encoded: [6 * tool_presentation.max_description_bytes]u8 = undefined;
            if (range.length > encoded.len) return error.CorruptOutputMetadata;
            const contents = encoded[0..@intCast(range.length)];
            for (contents) |*byte| byte.* = try source.take();
            var description: tool_record.Description = .{ .len = 0 };
            var decoded = std.Io.Writer.fixed(&description.bytes);
            try mcp_document.writeDecoded(&decoded, contents);
            const words = saved_label.readWords(saved_label.max_bytes, decoded.buffered()) orelse return fallback;
            try description.set(words.slice());
            return description;
        },
    }
}

noinline fn inspectOutputCall(io: std.Io, source: std.Io.File, name: OutputMetadataRecord, arguments: OutputMetadataRecord, offered: *const tool_record.Offered) !tool_defs.CallFacts {
    var call_name: output_format.NameReader = .{ .io = io, .file = source, .position = name.start, .end = try name.end() };
    var encoded: output_format.JsonStringSource = .{
        .encoded = .{ .io = io, .file = source, .position = arguments.start, .end = try arguments.end() },
    };
    return tool_defs.inspectCall(&call_name, name.decoded_length, &encoded, offered);
}

pub fn validateJsonBytes(bytes: []const u8) !bool {
    var scanner = std.json.Scanner.initCompleteInput(std.heap.c_allocator, bytes);
    defer scanner.deinit();
    try scanner.ensureTotalStackCapacity(@import("../../json_limits.zig").max_depth);
    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.SyntaxError, error.UnexpectedEndOfInput => return false,
            else => return err,
        };
        if (scanner.stackHeight() > @import("../../json_limits.zig").max_depth) return false;
        if (token == .end_of_document) return true;
    }
}

pub noinline fn validateJsonFile(io: std.Io, field: *const @import("../../content_custody.zig").ContentField) !bool {
    const range = field.sealedRange() orelse return error.MissingContentCustody;
    var read_buffer: [@import("../../conversation_read.zig").content_window_bytes]u8 = undefined;
    var file_reader = range.file.reader(io, &.{});
    try file_reader.seekTo(range.offset);
    var body = file_reader.interface.limited(.limited64(range.length), &read_buffer);
    var json_reader = std.json.Reader.init(std.heap.c_allocator, &body.interface);
    defer json_reader.deinit();
    try json_reader.ensureTotalStackCapacity(@import("../../json_limits.zig").max_depth);
    while (true) {
        const token = json_reader.next() catch |err| switch (err) {
            error.SyntaxError, error.UnexpectedEndOfInput => return false,
            else => return err,
        };
        if (json_reader.stackHeight() > @import("../../json_limits.zig").max_depth) return false;
        if (token == .end_of_document) return true;
    }
}

test "only the answer item carries the answer, as the empty content or its own text, and its length and digest must be the validated answer's" {
    const empty = &content_domain.empty_content;
    const text_digest: [32]u8 = @splat(6);
    const other_digest: [32]u8 = @splat(7);
    const Case = struct { answer_item: ?u64, answer_length: u64, answer_digest: [32]u8, item: u64, text_length: u64, digest: *const [32]u8, want: error{OutputSourceChanged}!?ValidatedOutput.Answer };
    for ([_]Case{
        .{ .answer_item = 2, .answer_length = 5, .answer_digest = text_digest, .item = 2, .text_length = 5, .digest = &text_digest, .want = .text },
        .{ .answer_item = 2, .answer_length = 5, .answer_digest = text_digest, .item = 1, .text_length = 5, .digest = &text_digest, .want = null },
        .{ .answer_item = null, .answer_length = 5, .answer_digest = text_digest, .item = 0, .text_length = 9, .digest = &other_digest, .want = null },
        .{ .answer_item = 2, .answer_length = 5, .answer_digest = text_digest, .item = 2, .text_length = 4, .digest = &text_digest, .want = error.OutputSourceChanged },
        .{ .answer_item = 2, .answer_length = 5, .answer_digest = text_digest, .item = 2, .text_length = 5, .digest = &other_digest, .want = error.OutputSourceChanged },
        .{ .answer_item = 3, .answer_length = 0, .answer_digest = empty.digest, .item = 3, .text_length = 5, .digest = &text_digest, .want = .empty },
        .{ .answer_item = 3, .answer_length = 0, .answer_digest = text_digest, .item = 3, .text_length = 0, .digest = &text_digest, .want = error.OutputSourceChanged },
        .{ .answer_item = 3, .answer_length = 0, .answer_digest = empty.digest, .item = 4, .text_length = 0, .digest = &empty.digest, .want = null },
    }) |case| {
        const output: ValidatedOutput = .{
            .source = undefined,
            .source_length = 0,
            .metadata = undefined,
            .item_count = 1,
            .call_count = 0,
            .answer_item_ordinal = case.answer_item,
            .answer_length = case.answer_length,
            .answer_digest = case.answer_digest,
            .response_id = .{},
            .model_evidence = .{},
            .request_id = .{},
        };
        const got = output.answerAt(case.item, case.text_length, case.digest);
        if (case.want) |want| try std.testing.expectEqual(want, try got) else |err| try std.testing.expectError(err, got);
    }
}

test "a failure close fills the context exactly when its turn ends with the context full" {
    var seen: std.enums.EnumSet(failure_class.Class) = .empty;
    const codes = [_][]const u8{ "provider_policy", "provider_quota", "provider_plan", "provider_model_unavailable", "provider_sign_in_required", "provider_api_key_rejected", "ResourceExceeded", "provider_http_500", "provider_transport_permanent", "retry_exhausted", "cancelled", "local_failure" };
    for (codes) |code| {
        seen.insert(failure_class.of(code));
        const close: failure_settlement.Close = .{ .failed = code };
        try std.testing.expectEqual(closedOutcome(close).ending(false) == .context_full, close.fillsContext());
    }
    try std.testing.expectEqual(std.enums.values(failure_class.Class).len, seen.count());
    for ([_]failure_settlement.Close{ .resource_exceeded, .retry_exhausted }) |close| {
        try std.testing.expectEqual(closedOutcome(close).ending(false) == .context_full, close.fillsContext());
    }
}

pub const superseded_sessions = 64;

pub const SupersededModel = struct {
    binding: AttemptBinding,
    session: ?change_ring.Id,
    control: ?SupersedingControl = null,
};

pub const SupersededBash = struct {
    binding: action_domain.ActionAttemptBinding,
    session: ?change_ring.Id,
    control: ?SupersedingControl = null,
};

pub fn reached(controls: *const change_ring.Controls, models: []const SupersededModel, bashes: []const SupersededBash) bool {
    for (models) |*model| if (reaches(controls, model)) return true;
    for (bashes) |*bash| if (reaches(controls, bash)) return true;
    return false;
}

fn reaches(controls: *const change_ring.Controls, candidate: anytype) bool {
    return controls.reaches(if (candidate.session) |*session| session else null);
}

pub fn scan(a: anytype, controls: *const change_ring.Controls, models: []SupersededModel, bashes: []SupersededBash) !void {
    var model_next: usize = 0;
    var bash_next: usize = 0;
    while (model_next < models.len or bash_next < bashes.len) {
        var model_keys: SupersedingControls.Args.Buffer = .{};
        var model_found: Found(SupersedingControls.Row, SupersededModel) = .{ .candidates = models };
        model_next = gather(controls, models, model_next, &model_keys, struct {
            fn key(id: usize, model: *const SupersededModel) SupersedingControls.Args.Row {
                return .{ .id = id, .operation_id = model.binding.operation_id };
            }
        }.key);
        var bash_keys: action_domain.SupersedingStops.Args.Buffer = .{};
        var bash_found: Found(action_domain.SupersedingStops.Row, SupersededBash) = .{ .candidates = bashes };
        bash_next = gather(controls, bashes, bash_next, &bash_keys, struct {
            fn key(id: usize, bash: *const SupersededBash) action_domain.SupersedingStops.Args.Row {
                return .{ .id = id, .action_id = bash.binding.action_id, .parent_operation_id = bash.binding.parent_operation_id };
            }
        }.key);
        if (model_keys.count != 0) a.readEach(SupersedingControls, model_keys.args(), model_keys.count, &model_found);
        if (bash_keys.count != 0) a.readEach(action_domain.SupersedingStops, bash_keys.args(), bash_keys.count, &bash_found);
        if (model_keys.count == 0 and bash_keys.count == 0) return;
        try a.run();
        if (model_found.corrupt or bash_found.corrupt) return error.CorruptStore;
    }
}

fn gather(controls: *const change_ring.Controls, candidates: anytype, from: usize, keys: anytype, comptime key: anytype) usize {
    var next = from;
    while (next < candidates.len and keys.count < action_domain.superseded_keys) : (next += 1) {
        if (reaches(controls, &candidates[next])) keys.add(key(next, &candidates[next]));
    }
    return next;
}

fn Found(comptime Row: type, comptime Candidate: type) type {
    return struct {
        candidates: []Candidate,
        corrupt: bool = false,

        pub fn visit(found: *@This(), row: *const Row) bool {
            if (row.id >= found.candidates.len) {
                found.corrupt = true;
                return false;
            }
            const candidate = &found.candidates[row.id];
            candidate.control = if (Candidate == SupersededModel) supersededAttempt(row, candidate.binding) else .{ .command_key = row.command_key };
            return true;
        }
    };
}
