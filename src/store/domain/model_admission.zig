const compaction_writer = @import("compaction_writer.zig");
const connection = @import("../../connection.zig");
const std = @import("std");
const replay_recipe = @import("../../replay_recipe.zig");
const replay_binding = @import("../../replay_binding.zig");
const replay_wire = @import("replay_wire.zig");
const attempt = @import("../../attempt.zig");
const outcome_code = @import("../../outcome_code.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const provider_name = @import("../../provider_name.zig");
const model_catalog = @import("../../model_catalog.zig");
const model_capability = @import("../../model_capability.zig");
const output_format = @import("../../output_format.zig");
const retry_policy = @import("../../retry_policy.zig");
const turn_policy = @import("../../turn_policy.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const rsql = @import("../rsql.zig");
const change_ring = @import("../../change_ring.zig");
const tool_fulfillment = @import("tool_fulfillment.zig");
const store_access = @import("../access.zig");
const transition = @import("../transition.zig");
const action_domain = @import("action.zig");
const rules = @import("../rules/rule.zig");
const configuration_domain = @import("configuration.zig");
const operation_effort = @import("operation_effort.zig");
const historical_domain = @import("historical.zig");
const content_parts = @import("content_parts.zig");
const content_domain = @import("content.zig");
const agents_md_domain = @import("agents_md.zig");
const history_floor_domain = @import("history_floor.zig");
const model_settlement_domain = @import("model_settlement.zig");
const model_facts_domain = @import("model_facts.zig");
const model_attempt = @import("model_attempt.zig");
const reads_domain = @import("reads.zig");
const tool_offer = @import("tool_offer.zig");
const store_schema = @import("../schema.zig");
const turn_domain = @import("turn.zig");
const history_import_domain = @import("history_import.zig");
const admission_rule = @import("../../admission_rule.zig");
const readiness_domain = @import("readiness.zig");
const connection_pause = @import("../../connection_pause.zig");
const ActiveOperationFilter = action_domain.ActiveOperationFilter;
const AttemptBinding = store_core.AttemptBinding;
const Faults = store_core.Faults;
const ModelOperationKind = historical_domain.ModelOperationKind;
const SessionFacts = configuration_domain.SessionFacts;
const accepted_resolutions = store_schema.accepted_resolutions;

pub const ModelAdmissionKind = admission_rule.Kind;
pub const AdmissionProgress = union(enum) { progress, done: ?AttemptAdmission };
const complete_tool_results_sql =
    store_schema.resolutionIs("current.resolution_code", .tool_proposals) ++ " AND EXISTS(" ++
    " SELECT 1 FROM model_output_item item WHERE item.operation_id=current.operation_id AND item.item_ordinal>=0 AND item.session_ref=current.session_ref AND item.item_kind=3" ++
    ") AND (SELECT count(*) FROM model_tool_call tool_call WHERE tool_call.operation_id=current.operation_id AND tool_call.session_ref=current.session_ref)=(" ++
    " SELECT count(*) FROM model_output_item item WHERE item.operation_id=current.operation_id AND item.item_ordinal>=0 AND item.session_ref=current.session_ref AND item.item_kind=3" ++
    ") AND NOT EXISTS(" ++
    " SELECT 1 FROM model_output_item item LEFT JOIN model_tool_call tool_call " ++
    " ON tool_call.operation_id=item.operation_id AND tool_call.session_ref=item.session_ref AND tool_call.item_ordinal=item.item_ordinal " ++
    " LEFT JOIN action_operation action ON action.parent_operation_id=tool_call.operation_id " ++
    " AND action.session_ref=tool_call.session_ref AND action.call_ordinal=tool_call.call_ordinal" ++
    " WHERE item.operation_id=current.operation_id AND item.item_ordinal>=0 AND item.session_ref=current.session_ref AND item.item_kind=3 " ++
    "AND tool_call.rejection_code IS NULL AND " ++ rules.render(tool_fulfillment.actionPosition("action")) ++ " IS NULL" ++
    ")";
const continues_with_input_sql =
    "(" ++ store_schema.oneOf("current.resolution_code", &turn_policy.continues_with_input) ++ " OR (" ++ complete_tool_results_sql ++ "))";
pub const continues_without_input_sql =
    "(" ++ store_schema.oneOf("current.resolution_code", &turn_policy.continues_without_input) ++ " OR (" ++ complete_tool_results_sql ++ "))";
/// Input waits for a Turn: no Turn has taken it, and no stop of its Session covers it.
fn queuedInput(comptime message: []const u8) rules.Expr {
    return rules.of("{m}.turn_id IS NULL AND NOT {stopped}", .{
        .m = message,
        .stopped = action_domain.sessionStopped(rules.of("{m}.session_ref", .{ .m = message }), rules.of("{m}.admission_id<=source_stop.admission_cutoff", .{ .m = message })),
    });
}
const queued_input_sql = rules.render(queuedInput("m"));
// A retry that starts with compaction still owes its first response to the saved Conversation.
const takes_later_input_sql = "NOT EXISTS(SELECT 1 FROM session_admission initial WHERE initial.admission_id=active.first_admission_id AND initial.session_ref=active.session_ref AND initial.retry_turn_id IS NOT NULL " ++
    "AND active.continuation_operation_id=active.operation_id AND NOT EXISTS(SELECT 1 FROM model_operation response WHERE response.turn_id=active.turn_id AND response.session_ref=active.session_ref AND response.purpose=0))";
const open_turn_takes_input_sql =
    "EXISTS(" ++
    " SELECT 1 FROM turn active JOIN model_operation current ON current.operation_id=active.operation_id AND current.session_ref=active.session_ref " ++
    " WHERE active.session_ref=m.session_ref AND active.outcome_code IS NULL " ++
    " AND " ++ takes_later_input_sql ++ " AND " ++ continues_with_input_sql ++
    ")";
const runnable_eligibility_sql =
    queued_input_sql ++ " AND (NOT EXISTS(" ++
    " SELECT 1 FROM turn active WHERE active.session_ref=m.session_ref AND active.outcome_code IS NULL" ++
    ") OR " ++ open_turn_takes_input_sql ++ ")";
const Selection = struct {
    session: rsql.SessionHead,
    first_admission: rsql.Positive,
    cutoff: rsql.Positive,
    selected: u64,
    session_retry: bool,
    skills: u64,
    turn_id: ?rsql.Positive,
};

// Message admissions can take the rest of the queue. A retry ends its own batch.
const batch_end = "CASE WHEN m.retry_turn_id IS NULL THEN " ++ std.fmt.comptimePrint("{d}", .{std.math.maxInt(i64)}) ++ " ELSE m.admission_id END";

/// Whether a model call may start in a Session now: its provider is served and unpaused, and no history import into it is unsealed.
/// Every selector that starts a model call filters through this.
fn admitsSql(comptime session_ref: []const u8, comptime provider: []const u8) []const u8 {
    return "@admits(" ++ provider ++ ") AND NOT " ++ history_import_domain.importingSql(session_ref);
}

/// `scope` is empty to read every Session's oldest message, or a "m.session_ref=?1 AND " filter for the Session the
/// ready set picked.
fn runnableCandidateSql(comptime eligibility: []const u8, comptime scope: []const u8) []const u8 {
    const index = if (scope.len == 0) " @index(session_admission_pending)" else "";
    return "SELECT m.session_ref," ++ batch_end ++ " AS batch_end FROM session_admission m" ++ index ++ " WHERE " ++ scope ++
        admitsSql("m.session_ref", "(SELECT provider FROM session WHERE session_ref=m.session_ref)") ++ " AND " ++ eligibility ++
        " ORDER BY m.admission_id LIMIT 1";
}

fn RunnableSelection(comptime eligibility: []const u8, comptime scope: []const u8, comptime Args: type) type {
    return rsql.Read(.{
        .sql = "WITH candidate AS (" ++ runnableCandidateSql(eligibility, scope) ++ ") " ++
            "SELECT " ++ rsql.session_head_columns ++ ",min(m.admission_id) AS first_admission,max(m.admission_id) AS cutoff,count(*) AS selected,max(m.retry_turn_id) IS NOT NULL AS session_retry," ++
            "coalesce(sum((SELECT count(*) FROM message_skill k WHERE k.admission_id=m.admission_id)),0) AS skills," ++
            "(SELECT active.turn_id FROM turn active JOIN model_operation current ON current.operation_id=active.operation_id " ++
            "WHERE active.session_ref=m.session_ref AND active.outcome_code IS NULL " ++
            "AND " ++ continues_with_input_sql ++ ") AS turn_id " ++
            "FROM candidate chosen JOIN session_admission m @index(session_admission_session_order) " ++
            "ON m.session_ref=chosen.session_ref AND m.admission_id<=chosen.batch_end JOIN session s ON s.session_ref=m.session_ref " ++
            "WHERE " ++ runnable_eligibility_sql ++
            " GROUP BY m.session_ref",
        .Args = Args,
        .Row = Selection,
        .cardinality = .optional,
    });
}
const open_turn_eligibility_sql = queued_input_sql ++ " AND " ++ open_turn_takes_input_sql;
const picked_scope = "m.session_ref=?1 AND ";
/// Every Session's oldest admissible message: the admission path while the ready set is not trusted.
pub const runnable_selection = RunnableSelection(runnable_eligibility_sql, "", struct {});
/// The same, among messages an open Turn takes, while Turns are paused.
pub const open_turn_selection = RunnableSelection(open_turn_eligibility_sql, "", struct {});
/// The same for one Session: the admission rule's test oracle.
const runnable_selection_in = RunnableSelection(runnable_eligibility_sql, picked_scope, PickedSession);
const open_turn_selection_in = RunnableSelection(open_turn_eligibility_sql, picked_scope, PickedSession);
pub const runnable_selection_sql = runnable_selection.sql;

/// The oldest message the Session `session` would admit, by any provider gate: its key in the ready set.
pub fn readyMessageSql(comptime session: []const u8) []const u8 {
    return oldestInputSql(session, runnable_eligibility_sql);
}

/// The same, among messages an open Turn takes, which admission may take while Turns are paused.
pub fn openTurnMessageSql(comptime session: []const u8) []const u8 {
    return oldestInputSql(session, open_turn_eligibility_sql);
}

fn oldestInputSql(comptime session: []const u8, comptime eligibility: []const u8) []const u8 {
    return "(SELECT min(m.admission_id) FROM session_admission m WHERE m.session_ref=" ++ session ++ " AND NOT " ++
        history_import_domain.importingSql(session) ++ " AND " ++ eligibility ++ ")";
}

/// The Session's open Turn that continues after its tool results, keyed by its Operation as the selection orders it.
pub fn readyContinuationSql(comptime session: []const u8) []const u8 {
    return "(SELECT min(active.operation_id) FROM turn active WHERE active.session_ref=" ++ session ++ " AND " ++ continuation_ready_sql ++
        " AND NOT " ++ history_import_domain.importingSql(session) ++ ")";
}

const continuation_ready_sql = "active.outcome_code IS NULL AND active.continuation_operation_id=active.operation_id" ++
    " AND NOT " ++ rules.render(action_domain.sessionStopped(rules.of("active.session_ref", .{}), rules.of("source_stop.selected_turn_id=active.turn_id", .{}))) ++
    " AND NOT EXISTS(SELECT 1 FROM session_admission m " ++
    "WHERE m.session_ref=active.session_ref AND " ++ queued_input_sql ++ " AND " ++ takes_later_input_sql ++ ")";

/// Whether the Session's open Turn waits to retry its current Operation, and whether that retry is scheduled.
pub fn retryingSql(comptime session: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM turn active JOIN model_operation current ON current.operation_id=active.operation_id " ++
        "WHERE active.session_ref=" ++ session ++ " AND active.outcome_code IS NULL AND current.resolution_code IS NULL AND current.retry_due_at_ms IS NOT NULL)";
}

pub fn retryWaitingSql(comptime session: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM turn waiting_turn JOIN model_operation waiting ON waiting.operation_id=waiting_turn.operation_id " ++
        "WHERE waiting_turn.session_ref=" ++ session ++ " AND waiting_turn.outcome_code IS NULL AND waiting.resolution_code IS NULL AND " ++
        rules.render(store_schema.retryAllowanceOpen("waiting")) ++ " AND waiting.retry_due_at_ms>0)";
}

fn toolContinuationSql(comptime from: []const u8, comptime where: []const u8) []const u8 {
    return "SELECT " ++ rsql.session_head_columns ++ ",active.first_admission_id AS first_admission,active.input_cutoff AS cutoff,0 AS selected,0 AS session_retry,0 AS skills,active.turn_id " ++
        "FROM " ++ from ++ " JOIN session s ON s.session_ref=active.session_ref " ++
        "WHERE " ++ where ++ continuation_ready_sql ++ " AND " ++ admitsSql("active.session_ref", "s.provider") ++ " ORDER BY active.operation_id LIMIT 1";
}

/// The oldest continuation of every Session: the admission path when the ready set is not trusted.
pub const tool_continuation_selection = rsql.Read(.{
    .sql = toolContinuationSql("turn active @index(turn_tool_continuation)", ""),
    .Args = struct {},
    .Row = Selection,
    .cardinality = .optional,
});

/// The continuation of one Session, if it is ready: the admission rule's test oracle.
const tool_continuation_selection_in = rsql.Read(.{
    .sql = toolContinuationSql("turn active", "active.session_ref=?1 AND "),
    .Args = PickedSession,
    .Row = Selection,
    .cardinality = .optional,
});

const PickedSession = struct { session: []const u8 };

/// The picked Session's input that no Turn took and no stop covers, each with its skills.
const picked_queue = rsql.Read(.{
    .sql = "WITH " ++ readiness_domain.stoppedSql("=?1") ++ " SELECT m.admission_id,m.retry_turn_id IS NOT NULL AS retry,count(k.admission_id) AS skills " ++
        "FROM session_admission m @index(session_admission_session_pending) LEFT JOIN stopped ON stopped.session_ref=m.session_ref " ++
        "LEFT JOIN message_skill k ON k.admission_id=m.admission_id WHERE " ++ readiness_domain.uncoveredInputSql("=?1") ++ " GROUP BY m.admission_id,m.retry_turn_id",
    .Args = PickedSession,
    .Row = struct { admission_id: rsql.Positive, retry: bool, skills: u64 },
    .cardinality = .each,
});

/// What the plain reads of the picked Session found: its facts as the ready set reads them, and its queued input
/// folded as each row lands.
const PickedReads = struct {
    facts: readiness_domain.Picked = .{},
    queue: admission_rule.Queue = .{},

    fn queueReads(reads: *PickedReads, reader: anytype, session: *const change_ring.Id) void {
        reads.queue = .{};
        reads.facts.queue(reader, session);
        reader.readEach(picked_queue, .{ .session = session }, std.math.maxInt(u64), reads);
    }

    pub fn visit(reads: *PickedReads, row: *const picked_queue.Row) bool {
        reads.queue.add(.{ .admission = row.admission_id.get(), .retry = row.retry, .skills = row.skills });
        return true;
    }

    /// What the admission rule selects for `kind`, headed by the Session's context row; null when the Session is gone
    /// or takes nothing now.
    fn selection(reads: *const PickedReads, kind: ModelAdmissionKind, gate: connection_pause.Gate, context: *const SelectedRow, found: store_access.Found) ?Selection {
        if (!found.get()) return null;
        const chosen = admission_rule.select(kind, .{
            .admitted = gate.admits(reads.facts.provider.slice()),
            .facts = reads.facts.facts orelse return null,
            .queue = reads.queue,
        }) orelse return null;
        return .{
            .session = context.session,
            .first_admission = .of(chosen.first_admission),
            .cutoff = .of(chosen.cutoff),
            .selected = chosen.selected,
            .session_retry = chosen.session_retry,
            .skills = chosen.skills,
            .turn_id = if (chosen.turn) |turn| .of(turn) else null,
        };
    }
};

/// Test builds: one Session's selection for a kind found two ways, by the plain reads and the admission rule, with the
/// Session's head from its context read as admission takes it, and by the scoped selection statement, for a test to
/// check that they agree.
pub const Probe = if (@import("builtin").is_test) struct {
    plain: PickedReads = .{},
    context: SelectedRow = undefined,
    context_found: store_access.Found = .pending,
    statement: runnable_selection.Result = null,

    pub const Answers = struct { plain: ?Selection, statement: ?Selection };

    pub fn queue(probe: *Probe, reader: anytype, kind: ModelAdmissionKind, session: *const change_ring.Id) void {
        probe.plain.queueReads(reader, session);
        reader.readInto(picked_context, .{ .session = session }, &probe.context, &probe.context_found);
        switch (kind) {
            .message => reader.read(runnable_selection_in, .{ .session = session }, &probe.statement),
            .open_turn_message => reader.read(open_turn_selection_in, .{ .session = session }, &probe.statement),
            .tool_continuation => reader.read(tool_continuation_selection_in, .{ .session = session }, &probe.statement),
        }
    }

    pub fn answers(probe: *const Probe, kind: ModelAdmissionKind, gate: connection_pause.Gate) Answers {
        return .{ .plain = probe.plain.selection(kind, gate, &probe.context, probe.context_found), .statement = probe.statement };
    }
} else struct {};

// Rows per read; AdmitRetry reads further pages until it has scanned one row more than the calls the Host may run.
pub const retry_admission_page_rows: usize = 101;
const retry_admission_select_text = std.fmt.comptimePrint(
    "SELECT o.turn_id,o.operation_id,o.attempt_ordinal,o.retry_due_at_ms," ++ rsql.session_head_columns ++ " " ++
        "FROM model_operation o @index(model_operation_retry_due) JOIN session s ON s.session_ref=o.session_ref " ++
        "WHERE o.resolution_code IS NULL AND " ++ rules.render(store_schema.retryAllowanceOpen("o")) ++ " " ++
        "AND o.retry_due_at_ms<=?1 AND o.operation_id>?2 AND " ++ admitsSql("o.session_ref", "s.provider") ++
        " ORDER BY o.operation_id LIMIT {d}",
    .{retry_admission_page_rows},
);
pub const DispatchPermit = attempt.DispatchPermit;

pub const AttemptAdmission = struct {
    permit: DispatchPermit,
    request_started: bool = false,
};

const latest_turn = rsql.Read(.{
    .sql = "SELECT current.purpose,current.resolution_code,current.operation_id,latest.outcome_code IS NULL AS active,latest.first_admission_id," ++ replay_wire.operationBindingSql("r") ++ "," ++ compaction_writer.hostWrittenSql("current") ++ " AS host " ++
        "FROM turn latest @index(turn_session_latest) LEFT JOIN model_operation current ON current.operation_id=latest.operation_id " ++
        "LEFT JOIN session_revision r ON r.session_ref=current.session_ref AND r.revision=current.settings_revision " ++
        "WHERE latest.session_ref=?1 ORDER BY latest.turn_id DESC LIMIT 1",
    .Args = struct { session: []const u8 },
    .Row = struct {
        purpose: u1,
        resolution_code: ?Bounded(outcome_code.max_bytes),
        operation_id: rsql.Positive,
        active: bool,
        first_admission_id: rsql.Positive,
        provider: connection.Name,
        codec: provider_name.Codec,
        model: Bounded(model_capability.max_model_bytes),
        host: bool,
    },
    .cardinality = .optional,
});

const first_runnable = rsql.Read(.{
    .sql = "SELECT coalesce(min(m.admission_id),0) AS first FROM session_admission m WHERE m.session_ref=?1 AND " ++ runnable_eligibility_sql,
    .Args = struct { session: []const u8 },
    .Row = struct { first: u64 },
    .cardinality = .one,
});

pub const compaction_failures = .{
    .{ latest_turn, error.CorruptStore },
    .{ first_runnable, error.CorruptStore },
    .{ admission_context, error.CorruptStore },
    .{ context_bytes, error.CorruptStore },
    .{ context_compound_bytes, error.CorruptStore },
};

pub const CompactionRead = struct {
    session: []const u8,
    boundary: u64,
    provider: connection.Name,
    codec: provider_name.Codec,
    model: []const u8,
    wire: replay_binding.Wire,
    facts: turn_policy.CompactionFacts,
    stage: enum { latest, first, bytes, compound_bytes, done } = .latest,
    latest: latest_turn.Result = undefined,
    first: first_runnable.Result = undefined,
    context: ContextRow = undefined,
    context_found: store_access.Found = .missing,
    bytes_args: context_bytes.Args = undefined,
    bytes: context_bytes.Result = undefined,
    compound_bytes: context_compound_bytes.Result = undefined,

    /// The image cost rule of this read's provider and model, which a parts-pressure request is priced by.
    pub fn imageCostRule(read: *const CompactionRead) ?model_catalog.ImageCostRule {
        return model_catalog.imageCostRule(read.provider.slice(), read.model);
    }

    pub fn init(session: []const u8, boundary: u64, provider: connection.Name, codec: provider_name.Codec, model: []const u8, compacts: bool, policy: model_capability.CompactionPolicy) CompactionRead {
        return .{ .session = session, .boundary = boundary, .provider = provider, .codec = codec, .model = model, .wire = replay_wire.wireOf(provider, codec), .facts = .{
            .trigger = policy.compaction_trigger,
            .compacts = compacts,
            .context_changed = false,
            .usage_tokens = null,
            .uncovered_bytes = 0,
            .builtin_instruction_bytes = model_catalog.builtinInstructions(model).bytes().len,
            .output_reservation = policy.output_reservation,
        } };
    }

    pub fn queue(read: *CompactionRead, a: anytype) bool {
        switch (read.stage) {
            .latest => {
                a.read(latest_turn, .{ .session = read.session }, &read.latest);
                a.readInto(admission_context, .{ .session = read.session, .boundary = read.boundary, .provider = read.provider, .codec = read.codec, .model = read.model }, &read.context, &read.context_found);
            },
            .first => a.read(first_runnable, .{ .session = read.session }, &read.first),
            .bytes => a.read(context_bytes, read.bytes_args, &read.bytes),
            .compound_bytes => a.read(context_compound_bytes, read.bytes_args, &read.compound_bytes),
            .done => return false,
        }
        return true;
    }

    /// `pressure` is the parts-pressure read fulfilled for the bytes stage; null until the caller has one.
    pub fn advance(read: *CompactionRead, pressure: ?*const PartsPressure.Read) !void {
        read.stage = switch (read.stage) {
            .latest => stage: {
                const latest = read.latest orelse break :stage .done;
                if (asksNextInput(latest.purpose == 1, latest.active)) break :stage .first;
                break :stage try read.weigh(null);
            },
            .first => try read.weigh(read.first.first),
            .bytes => stage: {
                if (read.bytes.uncovered_bytes) |bytes| {
                    read.facts.uncovered_bytes = bytes;
                    break :stage .done;
                }
                const prepared = pressure orelse return error.PartsPressureRequired;
                if (!prepared.ready or prepared.cutoff != std.math.maxInt(i64) or prepared.boundary != read.boundary or !std.mem.eql(u8, &prepared.session, read.bytes_args.session) or
                    prepared.covered != read.bytes_args.covered or prepared.frontier != read.bytes_args.frontier or
                    prepared.results != read.bytes_args.results) return error.PartsPressureRequired;
                break :stage .compound_bytes;
            },
            .compound_bytes => stage: {
                const parts = pressure.?.total;
                read.facts.uncovered_bytes = read.compound_bytes.uncovered_bytes - parts.manifest_bytes +| parts.text_bytes;
                parts.apply(&read.facts, read.provider, read.model);
                break :stage .done;
            },
            .done => .done,
        };
    }

    fn weigh(read: *CompactionRead, next_first: ?u64) !@TypeOf(read.stage) {
        const latest = read.latest.?;
        const resolution: []const u8 = if (latest.resolution_code) |*code| code.slice() else "";
        read.facts.previous = previousTurn(latest.purpose == 1, resolution, latest.active, latest.first_admission_id.get(), next_first, replaysBase(latest.purpose == 1 and latest.host, replay_wire.bindingOf(replay_wire.wireOf(latest.provider, latest.codec), latest.model.slice()), replay_wire.bindingOf(read.wire, read.model)));
        if (turn_policy.forcedPurpose(read.facts.previous, read.facts.trigger, read.facts.compacts) != null) return .done;
        const context = if (read.context_found.get()) &read.context else return error.CorruptStore;
        read.bytes_args = try takeContext(&read.facts, context, replay_wire.bindingOf(read.wire, read.model), read.session) orelse return .done;
        return .bytes;
    }
};

fn asksNextInput(compaction: bool, active: bool) bool {
    return compaction and !active;
}

fn previousTurn(compaction: bool, resolution: []const u8, active: bool, latest_first: u64, next_first: ?u64, same_model: bool) turn_policy.Previous {
    return .{
        .purpose = if (compaction and same_model) .compaction else .assistant_response,
        .context_overflow = same_model and turn_policy.Resolution.parse(resolution) == .context_overflow,
        .turn_active = active,
        .same_input_prefix = same_model and asksNextInput(compaction, active) and next_first.? == latest_first,
    };
}

/// Whether the latest Operation, made at the `producer` Binding, still applies to `request`: a Host summary does on any binding.
fn replaysBase(host_summary: bool, producer: replay_binding.Binding, request: replay_binding.Binding) bool {
    return replay_recipe.Base.replays(if (host_summary) .host else .provider, producer, request);
}

fn currentRecipe(context: anytype, request: replay_binding.Binding) error{CorruptStore}!replay_recipe.Recipe {
    return replay_recipe.Recipe.select(request, if (context.base_position) |position| .{
        .position = position.get(),
        .floor = if (context.base_floor) |floor| floor.get() else 0,
        .binding = try replay_wire.optionalBinding(context.base_provider, context.base_codec, if (context.base_model) |*model| model.slice() else null),
        .writer = if (context.base_host) .host else .provider,
    } else null, 0);
}

fn takeContext(compaction: *turn_policy.CompactionFacts, context: anytype, request: replay_binding.Binding, session: []const u8) !?context_bytes.Args {
    const recipe = try currentRecipe(context, request);
    compaction.context_changed = recipe.frontier == 0 or context.changed;
    if (!compaction.context_changed) return null;
    var coverage: context_bytes.Args = .{ .session = session, .covered = 0, .frontier = recipe.frontier, .results = recipe.frontier };
    if (context.uncached) |uncached| {
        const measured = replay_recipe.Recipe.select(request, if (context.usage_base_position) |position| .{
            .position = position.get(),
            .floor = if (context.usage_base_floor) |floor| floor.get() else 0,
            .binding = try replay_wire.optionalBinding(context.usage_base_provider, context.usage_base_codec, if (context.usage_base_model) |*model| model.slice() else null),
            .writer = if (context.usage_base_host) .host else .provider,
        } else null, if (context.usage_floor) |floor| floor.get() else 0);
        const counts: output_format.Usage = .{
            .uncached = uncached,
            .cache_read = context.cache_read orelse return error.CorruptStore,
            .cache_write = context.cache_write orelse return error.CorruptStore,
            .output = context.output orelse return error.CorruptStore,
        };
        const position = context.usage_position orelse return error.CorruptStore;
        const admission = context.result_admission orelse return error.CorruptStore;
        if (recipe.measuredBy(measured)) {
            compaction.usage_tokens = counts.pressure();
            coverage.covered = position.get();
            coverage.results = admission.get();
        }
    }
    return coverage;
}

fn latestUsageSql(comptime session: []const u8, comptime request: replay_wire.Side) []const u8 {
    return "SELECT o.history_floor AS usage_floor,o.usage_uncached_tokens AS uncached,o.usage_cache_read_tokens AS cache_read,o.usage_cache_write_tokens AS cache_write," ++
        "o.usage_output_tokens AS output,coalesce((SELECT max(i.session_position) FROM model_output_item i WHERE i.operation_id=o.operation_id),o.admission_position) AS usage_position," ++
        "o.admission_position AS result_admission " ++
        "FROM model_operation o JOIN session_revision r ON r.session_ref=o.session_ref AND r.revision=o.settings_revision " ++
        "WHERE o.session_ref=" ++ session ++ " AND " ++ store_schema.oneOf("o.resolution_code", &accepted_resolutions) ++ " " ++
        "AND " ++ replay_wire.sameBindingSql(replay_wire.revisionSide("r"), request) ++ " ORDER BY o.admission_position DESC LIMIT 1";
}

fn historyBytesSql(comptime session: []const u8, comptime usage_position: []const u8, comptime aggregate: []const u8) []const u8 {
    return "(SELECT " ++ aggregate ++ " FROM conversation_entry e " ++ content_domain.Field.joinStored("c", "e.content_id") ++
        "WHERE e.session_ref=" ++ session ++ " AND e.entry_kind IN (1,2,4,5) AND e.session_position>" ++ usage_position ++ ")";
}

fn uncoveredBytesUsingSql(comptime session: []const u8, comptime usage_position: []const u8, comptime frontier: []const u8, comptime result_admission: []const u8, comptime cutoff: []const u8, comptime entries: ?[]const u8, comptime pending: ?[]const u8, comptime require_parts: ?[]const u8) []const u8 {
    const pending_prefix = " AND m.admission_id<=" ++ cutoff;
    const aggregate = if (require_parts != null) "CASE WHEN @count_where(c.form<>0)=0 THEN coalesce(sum(c.byte_length),0) END" else "coalesce(sum(c.byte_length),0)";
    const later = "max(" ++ usage_position ++ "," ++ frontier ++ ")";
    const terms = .{
        entries orelse historyBytesSql(session, usage_position, aggregate),
        "(" ++ history_floor_domain.item_bytes_sql ++ " " ++
            "WHERE i.session_ref=" ++ session ++ " AND i.session_position>=max(" ++ usage_position ++ "+1,coalesce((SELECT max(anchor.session_position) " ++
            "FROM model_operation b @index(model_operation_compaction_bases) CROSS JOIN model_output_item anchor ON anchor.operation_id=b.operation_id AND anchor.session_ref=b.session_ref " ++
            "WHERE b.session_ref=" ++ session ++ " AND b.purpose=1 AND " ++ store_schema.resolutionIs("b.resolution_code", .compacted) ++ " AND b.admission_position=" ++ frontier ++ " AND anchor.item_kind=" ++ compaction_writer.itemKindSql("b") ++ "),0)))",
        "(SELECT coalesce(sum(c.byte_length),0) FROM model_operation o @index(model_operation_context_history) " ++
            "CROSS JOIN model_tool_call tool_call ON tool_call.operation_id=o.operation_id AND tool_call.session_ref=o.session_ref " ++
            content_domain.Field.joinStored("c", "tool_call.rejection_content_id") ++ "WHERE o.session_ref=" ++ session ++ " AND o.admission_position>=" ++ result_admission ++ " " ++
            "AND " ++ store_schema.oneOf("o.resolution_code", &accepted_resolutions) ++ " AND tool_call.acceptance_position>" ++ later ++ ")",
        "((SELECT " ++ aggregate ++ " FROM action_operation a " ++ content_domain.Field.joinStored("c", "a.background_content_id") ++
            "WHERE a.session_ref=" ++ session ++ " AND a.background_position>" ++ later ++ ") + " ++
            "(SELECT " ++ aggregate ++ " FROM action_operation a " ++ content_domain.Field.joinStored("c", "a.resolution_content_id") ++
            "WHERE a.session_ref=" ++ session ++ " AND a.background_position IS NULL AND a.acceptance_position>" ++ later ++ "))",
        pending orelse "(SELECT " ++ aggregate ++ " FROM session_admission m JOIN message_admission input ON input.admission_id=m.admission_id AND input.session_ref=m.session_ref " ++ content_domain.Field.joinStored("c", "input.content_id") ++
            "WHERE m.session_ref=" ++ session ++ pending_prefix ++ " AND " ++ runnable_eligibility_sql ++ ")",
        "(SELECT coalesce(sum(c.byte_length),0) FROM session_admission m JOIN message_skill k ON k.admission_id=m.admission_id " ++
            content_domain.Field.joinStored("c", "k.content_id") ++ "WHERE m.session_ref=" ++ session ++ pending_prefix ++ " AND " ++ runnable_eligibility_sql ++ ") + " ++
            agents_md_domain.pendingBytesSql(session),
        "(SELECT coalesce(sum(c.byte_length),0) FROM session_revision r " ++ content_domain.Field.joinStored("c", "r.instructions_content_id") ++
            "WHERE r.session_ref=" ++ session ++ " AND r.revision>coalesce((SELECT max(e.source_revision) FROM conversation_entry e WHERE e.session_ref=" ++ session ++ "),1) " ++
            "AND r.instructions_updated=1)",
        "(SELECT coalesce(sum(c.byte_length),0) FROM session_revision r " ++ content_domain.Field.joinStored("c", "r.instructions_content_id") ++
            "WHERE r.session_ref=" ++ session ++ " AND r.revision=1 AND " ++ usage_position ++ "=0)",
    };
    return "((" ++ terms[0] ++ " + " ++ terms[1] ++ ") + (" ++ terms[2] ++ " + " ++ terms[3] ++ ")) + ((" ++ terms[4] ++ " + " ++ terms[5] ++ ") + (" ++ terms[6] ++ " + " ++ terms[7] ++ "))";
}

fn baseCteSql(comptime session: []const u8, comptime boundary: []const u8) []const u8 {
    return "base AS (SELECT candidate.operation_id,candidate.admission_position,candidate.history_floor,candidate.session_ref,candidate.settings_revision FROM context_session context JOIN model_operation candidate ON candidate.operation_id=" ++
        historical_domain.newestBaseSql(session, boundary) ++ ")";
}

fn changedSinceBaseSql(comptime session: []const u8, comptime boundary: []const u8) []const u8 {
    return "NOT EXISTS(SELECT 1 FROM base " ++
        "WHERE NOT EXISTS(SELECT 1 FROM conversation_entry e WHERE e.session_ref=" ++ session ++ " " ++
        "AND e.entry_kind IN (1,2,4,5) AND e.session_position>base.admission_position AND e.session_position<" ++ boundary ++ ") " ++
        "AND NOT EXISTS(SELECT 1 FROM model_output_item item @index(model_output_history) " ++
        "CROSS JOIN model_operation suffix ON suffix.operation_id=item.operation_id " ++
        "WHERE item.session_ref=" ++ session ++ " AND suffix.session_ref=" ++ session ++ " AND suffix.purpose=0 " ++
        "AND item.session_position>base.admission_position AND item.session_position<" ++ boundary ++ "))";
}

const base_columns_sql = "base.admission_position AS base_position," ++
    "base.history_floor AS base_floor," ++ replay_wire.operationBindingAsSql("base_revision", "base") ++ "," ++ compaction_writer.hostWrittenSql("base") ++ " AS base_host";
const base_revision_join_sql = " LEFT JOIN session_revision base_revision ON base_revision.session_ref=base.session_ref AND base_revision.revision=base.settings_revision ";

pub const context_changed = rsql.Read(.{
    .sql = "WITH context_session AS (SELECT ?1 AS session_ref,?2 AS boundary)," ++ baseCteSql("context.session_ref", "context.boundary") ++ ",since AS (SELECT " ++ changedSinceBaseSql("context.session_ref", "context.boundary") ++ " AS changed FROM context_session context) SELECT since.changed," ++ base_columns_sql ++
        "," ++ replay_wire.operationBindingSql("request_revision") ++ "," ++
        compaction_writer.instructionsSql("request_operation.session_ref", "request_operation.settings_revision") ++ " IS NOT NULL AS host_compacts" ++
        " FROM since LEFT JOIN base ON 1" ++ base_revision_join_sql ++
        " LEFT JOIN model_operation request_operation ON request_operation.session_ref=?1 AND request_operation.admission_position=?2" ++
        " LEFT JOIN session_revision request_revision ON request_revision.session_ref=request_operation.session_ref AND request_revision.revision=request_operation.settings_revision",
    .Args = struct { session: []const u8, boundary: u64 },
    .Row = struct {
        changed: bool,
        base_position: ?rsql.Positive,
        base_floor: ?rsql.Positive,
        base_provider: ?connection.Name,
        base_codec: ?provider_name.Codec,
        base_model: ?Bounded(model_capability.max_model_bytes),
        base_host: bool,
        provider: connection.Name,
        codec: provider_name.Codec,
        model: Bounded(model_capability.max_model_bytes),
        host_compacts: bool,
    },
    .cardinality = .one,
});

pub fn contextChanged(context: *const context_changed.Row) error{CorruptStore}!bool {
    const request = replay_wire.bindingOf(replay_wire.wireOf(context.provider, context.codec), context.model.slice());
    return (try currentRecipe(context, request)).frontier == 0 or context.changed;
}

fn disagreeingContinuationSql(comptime scope: []const u8) []const u8 {
    return "SELECT 1 AS disagrees FROM turn active JOIN model_operation current ON current.operation_id=active.operation_id " ++
        "WHERE " ++ scope ++ "active.outcome_code IS NULL AND @same(active.continuation_operation_id,active.operation_id)<>" ++
        "(CASE WHEN " ++ continues_without_input_sql ++ " THEN 1 ELSE 0 END) LIMIT 1";
}

const Disagrees = struct { disagrees: u64 };

const disagreeing_continuation = rsql.Read(.{
    .sql = disagreeingContinuationSql(""),
    .Args = struct {},
    .Row = Disagrees,
    .cardinality = .optional,
});

const disagreeing_continuation_in = rsql.Read(.{
    .sql = disagreeingContinuationSql("active.session_ref=?1 AND "),
    .Args = struct { session: []const u8 },
    .Row = Disagrees,
    .cardinality = .each,
});

/// The open Turns an idle check reads: every one, or only those of the Sessions a commit touched since the last clean check.
/// A marker can only start to disagree in a commit that changes its Session's rows, and every such commit touches the Session.
pub const IdleScope = union(enum) {
    all,
    /// Borrowed from the Store: stays put until the survey's reads have run.
    sessions: []const change_ring.Id,

    /// Gathers distinct Sessions into room the caller owns.
    pub const Collector = struct {
        room: []change_ring.Id,
        len: usize = 0,

        /// Adds `id` unless it is already there; false when the room is full.
        pub fn add(self: *Collector, id: *const change_ring.Id) bool {
            for (self.room[0..self.len]) |*kept| if (std.mem.eql(u8, kept, id)) return true;
            if (self.len == self.room.len) return false;
            self.room[self.len] = id.*;
            self.len += 1;
            return true;
        }

        pub fn scope(self: *const Collector) IdleScope {
            return .{ .sessions = self.room[0..self.len] };
        }
    };
};

fn appliedFrontierSql(comptime session: []const u8) []const u8 {
    return "coalesce((SELECT max(e.source_revision) FROM conversation_entry e WHERE e.session_ref=" ++ session ++ "),1)";
}

fn lastOrdinalSql(comptime session: []const u8) []const u8 {
    return "coalesce((SELECT max(e.entry_ordinal) FROM conversation_entry e WHERE e.session_ref=" ++ session ++ "),0)";
}

fn pendingInstructionsSql(comptime session: []const u8, comptime revision: []const u8) []const u8 {
    return "r.session_ref=" ++ session ++ " AND r.revision>" ++ appliedFrontierSql(session) ++ " AND r.revision<=" ++ revision ++ " AND r.instructions_updated=1";
}

fn factsColumnsSql(comptime session: []const u8) []const u8 {
    return "s.revision,s.provider,(SELECT r.codec FROM session_revision r WHERE r.session_ref=s.session_ref AND r.revision=s.revision) AS codec,s.model,s.compaction_trigger,s.output_reservation," ++ configuration_domain.reasoningEffortOverrideSql("s") ++ " AS reasoning_effort," ++
        configuration_domain.previousReasoningEffortSql("s") ++ " AS previous_reasoning_effort," ++
        compaction_writer.instructionsSql("s.session_ref", "s.revision") ++ " IS NOT NULL AS host_compacts," ++
        "s.tool_set_id,s.loaded_tool_set_id," ++ tool_offer.laneAppSetSql("s") ++ " AS app_tool_set_id," ++ tool_offer.stale_sql ++ " AS offer_stale," ++
        "latest.turn_id AS latest_turn,latest.outcome_code IS NULL AS latest_active,latest.first_admission_id AS latest_first," ++
        "current.operation_id AS latest_operation,current.purpose AS latest_compaction,current.resolution_code AS latest_resolution," ++ replay_wire.operationBindingAsSql("latest_revision", "latest") ++ "," ++
        compaction_writer.hostWrittenSql("current") ++ " AS latest_host," ++
        "(SELECT count(*) FROM session_revision r WHERE " ++ pendingInstructionsSql(session, "s.revision") ++ ") AS instructions," ++
        agents_md_domain.pendingCountSql(session) ++ " AS agents_md";
}

fn factsJoinsSql(comptime session: []const u8) []const u8 {
    return " LEFT JOIN turn latest ON latest.turn_id=(SELECT t.turn_id FROM turn t @index(turn_session_latest) " ++
        "WHERE t.session_ref=" ++ session ++ " ORDER BY t.turn_id DESC LIMIT 1) " ++
        "LEFT JOIN model_operation current ON current.operation_id=latest.operation_id " ++
        "LEFT JOIN session_revision latest_revision ON latest_revision.session_ref=current.session_ref AND latest_revision.revision=current.settings_revision";
}

fn contextCtesSql(comptime scope: []const u8) []const u8 {
    const session = "context.session_ref";
    const boundary = "context.boundary";
    return "context_session AS (" ++ scope ++ ")," ++ baseCteSql(session, boundary) ++ ",since AS (SELECT " ++ changedSinceBaseSql(session, boundary) ++ " AS changed FROM context_session context),latest_usage AS (" ++ latestUsageSql("(SELECT session_ref FROM context_session)", .{ .provider = "(SELECT provider FROM context_session)", .codec = "(SELECT codec FROM context_session)", .model = "(SELECT model FROM context_session)" }) ++ ")," ++
        "measured AS (SELECT since.changed," ++ base_columns_sql ++
        ",saved.uncached,saved.cache_read,saved.cache_write,saved.output,saved.usage_position,saved.result_admission,saved.usage_floor," ++
        "usage_base.admission_position AS usage_base_position," ++
        "usage_base.history_floor AS usage_base_floor," ++ replay_wire.operationBindingAsSql("usage_revision", "usage_base") ++ "," ++ compaction_writer.hostWrittenSql("usage_base") ++ " AS usage_base_host " ++
        "FROM context_session context CROSS JOIN since LEFT JOIN base ON 1" ++ base_revision_join_sql ++
        "LEFT JOIN latest_usage saved ON 1 LEFT JOIN model_operation usage_base ON usage_base.operation_id=" ++
        historical_domain.newestBaseSql(session, "saved.result_admission") ++
        " LEFT JOIN session_revision usage_revision ON usage_revision.session_ref=usage_base.session_ref AND usage_revision.revision=usage_base.settings_revision)";
}

const context_columns_sql = "measured.changed,measured.base_position,measured.base_floor,measured.base_provider,measured.base_codec,measured.base_model,measured.base_host," ++
    "measured.uncached,measured.cache_read,measured.cache_write,measured.output,measured.usage_position,measured.result_admission," ++
    "measured.usage_floor,measured.usage_base_position,measured.usage_base_floor,measured.usage_base_provider,measured.usage_base_codec,measured.usage_base_model,measured.usage_base_host";

const ContextRow = struct {
    model: ?Bounded(model_capability.max_model_bytes),
    changed: bool,
    base_position: ?rsql.Positive,
    base_floor: ?rsql.Positive,
    base_provider: ?connection.Name,
    base_codec: ?provider_name.Codec,
    base_model: ?Bounded(model_capability.max_model_bytes),
    base_host: bool,
    uncached: ?u64,
    cache_read: ?u64,
    cache_write: ?u64,
    output: ?u64,
    usage_position: ?rsql.Positive,
    result_admission: ?rsql.Positive,
    usage_floor: ?rsql.Positive,
    usage_base_position: ?rsql.Positive,
    usage_base_floor: ?rsql.Positive,
    usage_base_provider: ?connection.Name,
    usage_base_codec: ?provider_name.Codec,
    usage_base_model: ?Bounded(model_capability.max_model_bytes),
    usage_base_host: bool,
};

const admission_context = rsql.Read(.{
    .sql = "WITH " ++ contextCtesSql("SELECT ?1 AS session_ref,?2 AS boundary,?3 AS provider,?4 AS model,?5 AS codec WHERE EXISTS(SELECT 1 FROM turn latest @index(turn_session_latest) WHERE latest.session_ref=?1)") ++ " SELECT ?4 AS model," ++ context_columns_sql ++ " FROM measured",
    .Args = struct { session: []const u8, boundary: u64, provider: connection.Name, model: []const u8, codec: provider_name.Codec },
    .Row = ContextRow,
    .cardinality = .optional,
});

const SelectedRow = struct {
    session: rsql.SessionHead,
    revision: rsql.Positive,
    provider: connection.Name,
    codec: provider_name.Codec,
    model: Bounded(model_capability.max_model_bytes),
    compaction_trigger: ?rsql.Positive,
    output_reservation: ?u64,
    reasoning_effort: ?model_capability.ReasoningEffort,
    previous_reasoning_effort: ?model_capability.ReasoningEffort,
    host_compacts: bool,
    tool_set_id: rsql.Positive,
    loaded_tool_set_id: ?rsql.Positive,
    app_tool_set_id: ?rsql.Positive,
    offer_stale: bool,
    latest_turn: ?rsql.Positive,
    latest_active: bool,
    latest_first: ?rsql.Positive,
    latest_operation: ?rsql.Positive,
    latest_compaction: ?bool,
    latest_resolution: ?Bounded(outcome_code.max_bytes),
    latest_provider: ?connection.Name,
    latest_codec: ?provider_name.Codec,
    latest_model: ?Bounded(model_capability.max_model_bytes),
    latest_host: bool,
    instructions: u64,
    agents_md: u64,
    changed: bool,
    base_position: ?rsql.Positive,
    base_floor: ?rsql.Positive,
    base_provider: ?connection.Name,
    base_codec: ?provider_name.Codec,
    base_model: ?Bounded(model_capability.max_model_bytes),
    base_host: bool,
    uncached: ?u64,
    cache_read: ?u64,
    cache_write: ?u64,
    output: ?u64,
    usage_position: ?rsql.Positive,
    result_admission: ?rsql.Positive,
    usage_floor: ?rsql.Positive,
    usage_base_position: ?rsql.Positive,
    usage_base_floor: ?rsql.Positive,
    usage_base_provider: ?connection.Name,
    usage_base_codec: ?provider_name.Codec,
    usage_base_model: ?Bounded(model_capability.max_model_bytes),
    usage_base_host: bool,
};

/// The settings, facts and context measures of the Session that `from`, a clause after `FROM session s`, keeps;
/// `with` names any CTE it reads, ending in a comma.
fn selectedContextSql(comptime with: []const u8, comptime from: []const u8) []const u8 {
    return "WITH " ++ with ++
        contextCtesSql("SELECT s.session_ref,s.next_position AS boundary,s.provider,s.model,(SELECT r.codec FROM session_revision r WHERE r.session_ref=s.session_ref AND r.revision=s.revision) AS codec FROM session s " ++ from) ++
        " SELECT " ++ rsql.session_head_columns ++ "," ++ factsColumnsSql("context.session_ref") ++ "," ++ context_columns_sql ++
        " FROM context_session context CROSS JOIN measured JOIN session s ON s.session_ref=context.session_ref" ++ factsJoinsSql("context.session_ref");
}

fn SelectedContext(comptime candidate_sql: []const u8) type {
    return rsql.Read(.{
        .sql = selectedContextSql("admission_selection AS (" ++ candidate_sql ++ "),", "JOIN admission_selection chosen ON chosen.session_ref=s.session_ref"),
        .Args = struct {},
        .Row = SelectedRow,
        .cardinality = .optional,
    });
}
const selected_context = SelectedContext(runnableCandidateSql(runnable_eligibility_sql, ""));
pub const selected_context_sql = selected_context.sql;
const open_turn_context = SelectedContext(runnableCandidateSql(open_turn_eligibility_sql, ""));
const tool_continuation_context = SelectedContext(tool_continuation_selection.made_from.sql);

/// The same for the Session the ready set picked, read by its key whatever the admission rule selects.
const picked_context = rsql.Read(.{
    .sql = selectedContextSql("", "WHERE s.session_ref=?1"),
    .Args = PickedSession,
    .Row = SelectedRow,
    .cardinality = .optional,
});

const report_batch = "WITH batch AS (SELECT " ++ batch_end ++ " AS cutoff FROM session_admission m @index(session_admission_session_pending) " ++
    "WHERE m.session_ref=?1 AND m.turn_id IS NULL AND m.admission_id>coalesce(" ++ rules.render(@import("command.zig").newestStopCutoff(rules.of("?1", .{}))) ++ ",0) ORDER BY m.admission_id LIMIT 1) ";
const report_cutoff = "(SELECT cutoff FROM batch)";

const context_bytes = rsql.Read(.{
    .sql = report_batch ++ "SELECT " ++ uncoveredBytesUsingSql("?1", "?2", "?3", "?4", report_cutoff, null, null, "classify") ++ " AS uncovered_bytes",
    .Args = struct { session: []const u8, covered: u64, frontier: u64, results: u64 },
    .Row = struct { uncovered_bytes: ?u64 },
    .cardinality = .one,
});
pub const context_bytes_sql = context_bytes.sql;

const context_compound_bytes = rsql.Read(.{
    .sql = report_batch ++ "SELECT " ++ uncoveredBytesUsingSql("?1", "?2", "?3", "?4", report_cutoff, null, null, null) ++ " AS uncovered_bytes",
    .Args = context_bytes.Args,
    .Row = struct { uncovered_bytes: u64 },
    .cardinality = .one,
});
pub const context_compound_bytes_sql = context_compound_bytes.sql;

const pressure_pending_bound = rsql.Read(.{
    .sql = report_batch ++ "SELECT coalesce(max(m.admission_id),0) AS cutoff FROM session_admission m @index(session_admission_session_pending) WHERE m.session_ref=?1 AND m.turn_id IS NULL AND m.admission_id<=" ++ report_cutoff,
    .Args = struct { session: []const u8 },
    .Row = struct { cutoff: u64 },
    .cardinality = .one,
});

const PressurePart = struct { position: u64, c_ref: ?rsql.Positive, c_length: ?u64, c_digest: ?[32]u8, c_private: ?bool, c_form: ?u8, eligible: bool };
const pressure_pending = rsql.Read(.{
    .sql = "SELECT m.admission_id AS position," ++ content_domain.Field.columns("c", "input.content_id") ++ ",(" ++ runnable_eligibility_sql ++ ") AS eligible " ++
        "FROM session_admission m @index(session_admission_session_pending) JOIN message_admission input ON input.admission_id=m.admission_id AND input.session_ref=m.session_ref " ++ content_domain.Field.join("c", "input.content_id") ++
        "WHERE m.session_ref=?1 AND m.turn_id IS NULL AND m.admission_id>?2 AND m.admission_id<=?3 ORDER BY m.admission_id LIMIT 16",
    .Args = struct { session: []const u8, after: u64, cutoff: u64 },
    .Row = PressurePart,
    .cardinality = .{ .at_most = 16 },
});
const pressure_history = rsql.Read(.{
    .sql = "SELECT e.session_position AS position," ++ content_domain.Field.columns("c", "e.content_id") ++ ",(e.entry_kind=1 AND e.source_admission_id<=?3) AS eligible " ++
        "FROM conversation_entry e @index(conversation_entry_history) " ++ content_domain.Field.join("c", "e.content_id") ++
        "WHERE e.session_ref=?1 AND e.session_position>?2 AND e.session_position<?4 ORDER BY e.session_position LIMIT 16",
    .Args = struct { session: []const u8, after: u64, cutoff: u64, boundary: u64 },
    .Row = PressurePart,
    .cardinality = .{ .at_most = 16 },
});

const pressure_results = rsql.Read(.{
    .sql = "SELECT a.acceptance_position AS position," ++ content_domain.Field.columns("c", "a.resolution_content_id") ++ ",1 AS eligible " ++
        "FROM action_operation a @index(action_operation_acceptance) " ++ content_domain.Field.join("c", "a.resolution_content_id") ++
        "WHERE a.session_ref=?1 AND a.acceptance_position>?2 AND a.acceptance_position<?3 AND a.background_position IS NULL UNION ALL " ++
        "SELECT a.background_position," ++ content_domain.Field.columns("c", "a.background_content_id") ++ ",1 " ++
        "FROM action_operation a @index(action_operation_background) " ++ content_domain.Field.join("c", "a.background_content_id") ++
        "WHERE a.session_ref=?1 AND a.background_position>?2 AND a.background_position<?3 ORDER BY 1 LIMIT 16",
    .Args = struct { session: []const u8, after: u64, boundary: u64 },
    .Row = PressurePart,
    .cardinality = .{ .at_most = 16 },
    .compound = true,
});

pub const PartsPressure = struct {
    manifest_bytes: u64 = 0,
    text_bytes: u64 = 0,
    unknown_images: u64 = 0,
    astra_tokens: u64 = 0,
    astra_unknown: u64 = 0,
    astra_impossible: u64 = 0,
    gpt41_unknown: u64 = 0,
    gpt41_tokens: u64 = 0,

    fn apply(self: PartsPressure, facts: *turn_policy.CompactionFacts, provider: connection.Name, model: []const u8) void {
        facts.unknown_images = self.unknown_images;
        if (model_catalog.imageCostRule(provider.slice(), model)) |rule| switch (rule) {
            .astra_auto => {
                facts.image_tokens = self.astra_tokens;
                facts.unknown_images = self.astra_unknown;
                facts.impossible_images = self.astra_impossible;
            },
            .gpt41_auto => {
                facts.image_tokens = self.gpt41_tokens;
                facts.unknown_images = self.gpt41_unknown;
            },
        };
    }

    pub const Coverage = context_bytes.Args;

    /// Caller-owned continuation; neither an Entry nor an Access survives a
    /// step. The canonical Cursor certifies each manifest using bounded reads.
    pub const Read = struct {
        session: change_ring.Id = undefined,
        covered: u64 = 0,
        frontier: u64 = 0,
        results: u64 = 0,
        cutoff: u64 = 0,
        pending_cutoff: ?u64 = null,
        bound: pressure_pending_bound.Result = undefined,
        boundary: u64 = std.math.maxInt(i64),
        after: u64 = 0,
        rows: pressure_pending.Result = undefined,
        stream: enum { history, results, pending } = .history,
        row: usize = 0,
        loaded: bool = false,
        cursor: ?@import("../../os/pages.zig").Mapped(content_parts.Cursor) = null,
        total: PartsPressure = .{},
        rule: ?model_catalog.ImageCostRule = null,
        ready: bool = false,

        pub fn init(self: *Read, session: []const u8, covered: u64, frontier: u64, results: u64, cutoff: u64) void {
            std.debug.assert(session.len == self.session.len);
            @memcpy(&self.session, session);
            self.covered = covered;
            self.frontier = frontier;
            self.results = results;
            self.cutoff = cutoff;
            self.pending_cutoff = if (cutoff == std.math.maxInt(i64)) null else cutoff;
            self.boundary = std.math.maxInt(i64);
            self.after = covered;
            self.stream = .history;
            self.row = 0;
            self.loaded = false;
            self.cursor = null;
            self.total = .{};
            self.rule = null;
            self.ready = false;
        }

        pub fn deinit(self: *Read) void {
            if (self.cursor) |mapped| mapped.unmap();
            self.cursor = null;
        }

        pub fn coverage(self: *const Read) Coverage {
            return .{ .session = &self.session, .covered = self.covered, .frontier = self.frontier, .results = self.results };
        }

        pub fn step(self: *Read, a: anytype) !bool {
            if (self.ready) return true;
            if (self.pending_cutoff == null) {
                a.read(pressure_pending_bound, .{ .session = &self.session }, &self.bound);
                try store_access.runAs(a, error.CorruptStore);
                self.pending_cutoff = self.bound.cutoff;
                return false;
            }
            if (!self.loaded) {
                switch (self.stream) {
                    .history => a.read(pressure_history, .{ .session = &self.session, .after = self.after, .cutoff = self.cutoff, .boundary = self.boundary }, &self.rows),
                    .results => a.read(pressure_results, .{ .session = &self.session, .after = self.after, .boundary = self.boundary }, &self.rows),
                    .pending => a.read(pressure_pending, .{ .session = &self.session, .after = self.after, .cutoff = self.pending_cutoff.? }, &self.rows),
                }
                try store_access.runAs(a, error.CorruptStore);
                self.row = 0;
                self.loaded = true;
                if (self.rows.len == 0) self.finishPage();
                return self.ready;
            }
            const row = &self.rows.items[self.row];
            // Only parts content is weighed; a Turn runs without content a database team deleted.
            const found = if (row.eligible) switch (try content_domain.Field.maybe(row, "c") orelse return error.CorruptStore) {
                .present => |found| found,
                .unavailable => null,
            } else null;
            if (found == null or found.?.metadata.form == 0) {
                self.finishRow(row.position);
                return self.ready;
            }
            if (self.cursor == null) {
                const value = try found.?.value();
                const mapped = try @import("../../os/pages.zig").Mapped(content_parts.Cursor).map();
                mapped.value.init(value);
                mapped.value.weight.rule = self.rule;
                self.cursor = mapped;
            }
            const cursor = self.cursor.?.value;
            switch (try cursor.step(a)) {
                .raw, .certified => {},
                .rows => try store_access.runAs(a, error.CorruptStore),
                .part, .done => unreachable, // Stop after complete certification.
            }
            if (cursor.certified) {
                self.total.manifest_bytes +|= found.?.metadata.byte_length;
                self.total.text_bytes +|= cursor.weight.text_bytes;
                self.total.unknown_images +|= cursor.weight.unknown_images;
                self.total.astra_tokens +|= cursor.weight.astra_tokens;
                self.total.astra_unknown +|= cursor.weight.astra_unknown;
                self.total.astra_impossible +|= cursor.weight.astra_impossible;
                self.total.gpt41_unknown +|= cursor.weight.gpt41_unknown;
                self.total.gpt41_tokens +|= cursor.weight.gpt41_tokens;
                self.deinit();
                self.finishRow(row.position);
            }
            return self.ready;
        }

        fn finishRow(self: *Read, admission: u64) void {
            self.after = admission;
            self.row += 1;
            if (self.row == self.rows.len) self.finishPage();
        }

        fn finishPage(self: *Read) void {
            self.loaded = false;
            if (self.rows.len < 16) switch (self.stream) {
                .history => {
                    self.stream = .results;
                    self.after = @max(self.covered, self.frontier);
                },
                .results => {
                    self.stream = .pending;
                    self.after = 0;
                },
                .pending => self.ready = true,
            };
        }
    };
};

pub const AdmissionPreparation = struct {
    kind: ?ModelAdmissionKind = null,
    phase: enum { idle, candidate, weighing, ready } = .idle,
    read: PartsPressure.Read = undefined,
    selection: Selection = undefined,
    revision: u64 = 0,
    latest_operation: ?u64 = null,
    latest_active: bool = false,
    resolution: ?Bounded(outcome_code.max_bytes) = null,
    floor: ?@import("../../os/pages.zig").Mapped(history_floor_domain.Preparation) = null,
    floor_operation: u64 = 0,

    pub fn init(self: *AdmissionPreparation) void {
        self.kind = null;
        self.phase = .idle;
        self.floor = null;
        self.floor_operation = 0;
    }

    pub fn deinit(self: *AdmissionPreparation) void {
        if (self.phase != .idle) self.read.deinit();
        if (self.floor) |mapped| {
            mapped.value.deinit();
            mapped.unmap();
        }
        self.init();
    }

    pub fn pending(self: *const AdmissionPreparation) bool {
        return self.phase == .weighing or self.phase == .ready or self.floor != null;
    }

    pub fn pendingReady(self: *const AdmissionPreparation) bool {
        return self.pending() and self.phase != .weighing and (if (self.floor) |mapped| mapped.value.ready else true);
    }

    fn capture(self: *AdmissionPreparation, kind: ModelAdmissionKind, selection: *const Selection, facts: *const SelectedRow, coverage: PartsPressure.Coverage) void {
        self.deinit();
        self.kind = kind;
        self.selection = selection.*;
        self.revision = facts.revision.get();
        self.latest_operation = if (facts.latest_operation) |op| op.get() else null;
        self.latest_active = facts.latest_active;
        self.resolution = facts.latest_resolution;
        self.read.init(&selection.session.ref, coverage.covered, coverage.frontier, coverage.results, selection.cutoff.get());
        self.read.boundary = facts.session.next_position.get();
        self.read.rule = model_catalog.imageCostRule(facts.provider.slice(), facts.model.slice());
        self.phase = .weighing;
    }

    fn matches(self: *const AdmissionPreparation, kind: ModelAdmissionKind, selection: *const Selection, facts: *const SelectedRow, coverage: PartsPressure.Coverage) bool {
        if (self.phase == .idle or self.kind != kind) return false;
        if (!std.mem.eql(u8, &self.read.session, &selection.session.ref) or self.revision != facts.revision.get() or
            self.selection.first_admission.get() != selection.first_admission.get() or
            self.selection.cutoff.get() > selection.cutoff.get() or self.latest_active != facts.latest_active or
            self.latest_operation != (if (facts.latest_operation) |op| op.get() else null) or
            self.read.covered != coverage.covered or self.read.frontier != coverage.frontier or self.read.results != coverage.results) return false;
        if (self.resolution) |*old| {
            const current = if (facts.latest_resolution) |*value| value else return false;
            if (!std.mem.eql(u8, old.slice(), current.slice())) return false;
        } else if (facts.latest_resolution != null) return false;
        return true;
    }
};

pub const Pressure = enum { weighed, over };

const within_pressure = rsql.Write(.{
    .sql = "UPDATE session SET next_position=next_position WHERE session_ref=@session(?1) AND " ++
        // A compound produces NULL in the existing aggregate, so this guard
        // requests canonical classification without estimating image tokens.
        uncoveredBytesUsingSql("session.session_ref", "?2", "?3", "?4", "?6", null, null, "?5") ++ "<?5",
    .Args = struct { session: rsql.SessionHead, covered: u64, frontier: u64, results: u64, limit: u64, cutoff: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CompactionDue } },
});

const within_compound_pressure = rsql.Write(.{
    .sql = "UPDATE session SET next_position=next_position WHERE session_ref=@session(?1) AND " ++
        // Correct the shallow history term so the deeply nested eligibility
        // branch keeps the same expression depth as the ordinary guard.
        uncoveredBytesUsingSql("session.session_ref", "?2", "?3", "?4", "?8", "(" ++ historyBytesSql("session.session_ref", "?2", "coalesce(sum(c.byte_length),0)") ++ "-?6+?7)", null, null) ++ "<?5",
    .Args = struct { session: rsql.SessionHead, covered: u64, frontier: u64, results: u64, limit: u64, manifest_bytes: u64, text_bytes: u64, cutoff: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CompactionDue } },
});

const PressureGuard = union(enum) { plain: within_pressure.Args, parts: within_compound_pressure.Args };

pub const within_pressure_sql = within_pressure.sql;

const insert_turn = rsql.Write(.{
    .sql = "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_content_id) " ++
        "VALUES(?1,@session(?2),?3,?4,?5,NULL,NULL)",
    .Args = struct { turn_id: u64, session: rsql.SessionHead, first_admission: u64, cutoff: u64, operation_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const continue_turn = rsql.Write(.{
    .sql = "UPDATE turn SET input_cutoff=?2,operation_id=?3 WHERE turn_id=?1 AND session_ref=@session(?4) AND outcome_code IS NULL",
    .Args = struct { turn_id: u64, cutoff: u64, operation_id: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.SelectionChanged } },
});

const bind_admissions = rsql.Write(.{
    .sql = "UPDATE session_admission SET turn_id=?1 WHERE session_ref=@session(?2) AND admission_id<=?3 AND " ++ rules.render(queuedInput("session_admission")),
    .Args = struct { turn_id: u64, session: rsql.SessionHead, cutoff: u64 },
    .expect = .{ .counted = .{ .otherwise = error.SelectionChanged } },
});

const entry_columns = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_kind," ++
    "source_revision,source_operation_id,content_id,recorded_at) ";

/// An earlier input of the same Turn's selection: same Session, bound to Turn ?2, from admission ?4 up to `ahead`.
fn selectedBefore(comptime ahead: []const u8) rules.Expr {
    return rules.of("prior.session_ref={ahead}.session_ref AND prior.turn_id=?2 AND prior.admission_id>=?4 AND prior.admission_id<{ahead}.admission_id", .{ .ahead = ahead });
}

const project_messages = rsql.Write(.{
    .sql = entry_columns ++ "SELECT m.session_ref," ++ lastOrdinalSql("@session(?1)") ++ "+row_number() OVER (ORDER BY m.admission_id)+" ++ prior_skills_sql ++ "," ++
        "?3+row_number() OVER (ORDER BY m.admission_id)-1+" ++ prior_skills_sql ++ ",1,?2,m.admission_id,input.source_kind,NULL,NULL,input.content_id,@now " ++
        "FROM session_admission m JOIN message_admission input ON input.admission_id=m.admission_id AND input.session_ref=m.session_ref WHERE m.session_ref=@session(?1) AND m.turn_id=?2 AND m.admission_id>=?4 ORDER BY m.admission_id",
    .Args = struct { session: rsql.SessionHead, turn_id: u64, position_base: u64, first_admission: u64 },
    .expect = .{ .counted = .{ .otherwise = error.ProjectionFailed } },
});
const prior_skills_sql = "(SELECT count(*) FROM session_admission prior JOIN message_skill k ON k.admission_id=prior.admission_id WHERE " ++ rules.render(selectedBefore("m")) ++ ")";

const project_skills = rsql.Write(.{
    .sql = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_skill_admission_id,source_skill_position,content_id,recorded_at) " ++
        "SELECT owner.session_ref,owner.entry_ordinal+k.position,owner.session_position+k.position,4,?2,k.admission_id,k.position,k.content_id,@now " ++
        "FROM session_admission m JOIN conversation_entry owner ON owner.session_ref=m.session_ref AND owner.source_admission_id=m.admission_id JOIN message_skill k ON k.admission_id=m.admission_id " ++
        "WHERE m.session_ref=@session(?1) AND m.turn_id=?2 AND m.admission_id>=?3 ORDER BY m.admission_id,k.position",
    .Args = struct { session: rsql.SessionHead, turn_id: u64, first_admission: u64 },
    .expect = .{ .counted = .{ .otherwise = error.ProjectionFailed } },
});

/// The Session's pending AGENTS.md captures, ahead of the admission's Messages so the model reads them first.
const project_agents_md = agents_md_domain.project(lastOrdinalSql("@session(?1)"));

const project_instructions = rsql.Write(.{
    .sql = entry_columns ++ "SELECT r.session_ref," ++ lastOrdinalSql("@session(?1)") ++ "+row_number() OVER (ORDER BY r.revision)," ++
        "?3+row_number() OVER (ORDER BY r.revision)-1,2,?2,NULL,NULL,r.revision,NULL,r.instructions_content_id,@now " ++
        "FROM session_revision r WHERE " ++ pendingInstructionsSql("@session(?1)", "?4") ++ " ORDER BY r.revision",
    .Args = struct { session: rsql.SessionHead, turn_id: u64, position_base: u64, revision: u64 },
    .expect = .{ .counted = .{ .otherwise = error.InstructionSelectionFailed } },
});

const insert_operation = rsql.Write(.{
    .sql = "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff," ++
        "admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,history_floor,history_level,history_dropped,attempt_ordinal,retry_due_at_ms,attempt_at,tool_set_id,context_window,output_limit,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override) " ++
        "SELECT ?1,?2,selected_revision.session_ref,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,1,0,@now,?17," ++
        model_facts_domain.contextWindowSql("?14", "?15", "?16") ++ "," ++ model_facts_domain.outputLimitSql("?14", "?18", "?19") ++ "," ++
        configuration_domain.effortChoiceRevisionSql("selected_revision") ++ "," ++ operation_effort.previousSql("selected_revision.session_ref", "?6", replay_wire.revisionSide("selected_revision")) ++ "," ++
        "selected_revision.codec='openai-responses/2' AND ?10 IS NOT NULL AND NOT @same(?10," ++ historical_domain.effortBeforeSql("selected_revision.session_ref", "?6", replay_wire.revisionSide("selected_revision"), "?11", "?10") ++ ")," ++ operation_effort.previousOverrideSql("selected_revision.session_ref", "?6", replay_wire.revisionSide("selected_revision")) ++ " " ++
        "FROM session_revision selected_revision JOIN session selected_session ON selected_session.session_ref=selected_revision.session_ref WHERE selected_revision.session_ref=@session(?3) AND selected_revision.revision=?4",
    .Args = struct {
        operation_id: u64,
        turn_id: u64,
        session: rsql.SessionHead,
        revision: u64,
        cutoff: u64,
        position: u64,
        compaction: bool,
        compaction_trigger: ?u64,
        output_reservation: u64,
        reasoning_effort: ?model_capability.ReasoningEffort,
        history_floor: ?u64,
        history_level: ?u8,
        history_dropped: ?u64,
        model: []const u8,
        shipped_context_window: u64,
        unlisted_context_window: u64,
        tool_set_id: u64,
        shipped_output_limit: u32,
        unlisted_output_limit: u32,
    },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

/// What opening an imported Operation in one Session reads: the Session's settings, its queued
/// input, its open Turn, and its unresolved Operation (an opening a crash cut off before settlement).
pub const imported_opening = rsql.Read(.{
    .sql = "SELECT " ++ rsql.session_head_columns ++ ",s.revision,s.model," ++
        "(SELECT r.codec FROM session_revision r WHERE r.session_ref=s.session_ref AND r.revision=s.revision) AS codec,s.compaction_trigger,s.output_reservation," ++
        compaction_writer.instructionsSql("s.session_ref", "s.revision") ++ " IS NOT NULL AS host_compacts," ++
        "(SELECT count(*) FROM session_revision r WHERE " ++ pendingInstructionsSql("s.session_ref", "s.revision") ++ ") AS instructions," ++
        agents_md_domain.pendingCountSql("s.session_ref") ++ " AS agents_md," ++
        "(SELECT min(m.admission_id) FROM session_admission m WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") AS first_queued," ++
        "(SELECT max(m.admission_id) FROM session_admission m WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") AS last_queued," ++
        "(SELECT count(*) FROM session_admission m WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") AS queued," ++
        "(SELECT count(*) FROM session_admission m JOIN message_skill k ON k.admission_id=m.admission_id WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") AS skills," ++
        "active.turn_id AS open_turn,active.first_admission_id AS open_first,active.input_cutoff AS open_cutoff," ++
        // The live selectors' rule: queued input continues a Turn whose current Operation `continues_with_input_sql`
        // (`open_turn_selection`); with none queued, only a tool continuation does (`tool_continuation_selection`).
        "coalesce((SELECT CASE WHEN EXISTS(SELECT 1 FROM session_admission m WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") " ++
        "THEN (CASE WHEN " ++ continues_with_input_sql ++ " THEN 1 ELSE 0 END) " ++
        "WHEN active.continuation_operation_id=active.operation_id THEN 1 ELSE 0 END " ++
        "FROM model_operation current WHERE current.operation_id=active.operation_id AND current.session_ref=active.session_ref),0) AS open_continues," ++
        "EXISTS(SELECT 1 FROM tool_set offered WHERE offered.tool_set_id=?2) AND NOT EXISTS(SELECT 1 FROM tool_set_member member " ++
        "JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE member.tool_set_id=?2 AND tool.owner<>'imported') AS imported_tools," ++
        "pending.operation_id AS unresolved,pending.turn_id AS unresolved_turn,pending.attempt_ordinal AS unresolved_attempt " ++
        "FROM session s LEFT JOIN turn active ON active.session_ref=s.session_ref AND active.outcome_code IS NULL " ++
        "LEFT JOIN model_operation pending ON pending.session_ref=s.session_ref AND pending.resolution_code IS NULL WHERE s.session_ref=?1",
    .Args = struct { session: []const u8, tool_set_id: u64 },
    .Row = struct {
        session: rsql.SessionHead,
        revision: rsql.Positive,
        model: Bounded(model_capability.max_model_bytes),
        codec: provider_name.Codec,
        compaction_trigger: ?rsql.Positive,
        output_reservation: ?u64,
        host_compacts: bool,
        instructions: u64,
        agents_md: u64,
        first_queued: ?rsql.Positive,
        last_queued: ?rsql.Positive,
        queued: u64,
        skills: u64,
        open_turn: ?rsql.Positive,
        open_first: ?rsql.Positive,
        open_cutoff: ?rsql.Positive,
        /// Whether the open Turn may take another Operation now.
        open_continues: bool,
        /// Whether `tool_set_id` names a saved set of imported records only.
        imported_tools: bool,
        unresolved: ?rsql.Positive,
        unresolved_turn: ?rsql.Positive,
        unresolved_attempt: ?rsql.Positive,
    },
    .cardinality = .optional,
});

/// Open an imported assistant item's Operation: it takes the Session's queued input into its open
/// Turn, or into a new one, under `tool_set_id`, the imported records named after its calls.
/// Null when the Session has neither queued input nor an open Turn that may continue.
pub fn queueImportedOpen(r: anytype, facts: *const imported_opening.Row, tool_set_id: u64) !?Opened {
    if (facts.open_turn != null and !facts.open_continues) return null;
    const first = if (facts.open_turn != null) (facts.first_queued orelse facts.open_first.?).get() else (facts.first_queued orelse return null).get();
    const cutoff = if (facts.last_queued) |last| last.get() else (facts.open_cutoff orelse return error.CorruptStore).get();
    const model = facts.model.slice();
    const policy = model_capability.compactionPolicy(model, configuration_domain.compactsWith(facts.codec, facts.host_compacts), if (facts.compaction_trigger) |trigger| trigger.get() else null, facts.output_reservation);
    return try queueOpen(r, &.{
        .session = facts.session,
        .turn = if (facts.open_turn) |turn| turn.get() else null,
        .first_admission = first,
        .cutoff = cutoff,
        .bound = facts.queued,
        .project = true,
        .skills = facts.skills,
        .agents_md = facts.agents_md,
        .instructions = facts.instructions,
        .operation = .{
            .revision = facts.revision.get(),
            .compaction = false,
            .compaction_trigger = policy.compaction_trigger,
            .output_reservation = policy.output_reservation,
            .reasoning_effort = null,
            .history_floor = null,
            .history_level = null,
            .history_dropped = null,
            .model = model,
            .shipped_context_window = model_capability.contextWindow(model_catalog.shipped, model),
            .tool_set_id = tool_set_id,
            .shipped_output_limit = model_capability.outputLimit(model_catalog.shipped, model),
        },
    });
}

/// One Operation's opening: the Turn it opens or continues, the queued input it binds and projects, and the Operation row.
pub const Opening = struct {
    session: rsql.SessionHead,
    /// The open Turn this Operation continues; null opens a new Turn.
    turn: ?u64,
    first_admission: u64,
    cutoff: u64,
    /// Queued admissions up to `cutoff` that the Turn takes; 0 binds none.
    bound: u64,
    /// Whether the bound admissions and their skills become conversation entries (a retry's already are).
    project: bool,
    skills: u64,
    agents_md: u64,
    instructions: u64,
    operation: OperationValues,
};

/// The Operation row's own values, beside the identities `queueOpen` takes.
pub const OperationValues = struct {
    revision: u64,
    compaction: bool,
    compaction_trigger: ?u64,
    output_reservation: u64,
    reasoning_effort: ?model_capability.ReasoningEffort,
    history_floor: ?u64,
    history_level: ?u8,
    history_dropped: ?u64,
    model: []const u8,
    shipped_context_window: u64,
    tool_set_id: u64,
    shipped_output_limit: u32,
};

pub const Opened = struct { binding: AttemptBinding, position: u64 };

/// Queue the writes that open one Operation, in the order its Session's positions are taken: AGENTS.md captures,
/// the bound Messages and their skills, pending instructions, then the Operation itself at its first attempt.
pub fn queueOpen(r: anytype, opening: *const Opening) !Opened {
    const session = opening.session;
    const turn_id = opening.turn orelse try r.identity(.turn_id);
    const operation_id = try r.identity(.operation_id);
    if (opening.turn == null) {
        r.write(insert_turn, .{ .turn_id = turn_id, .session = session, .first_admission = opening.first_admission, .cutoff = opening.cutoff, .operation_id = operation_id });
    } else {
        r.write(continue_turn, .{ .turn_id = turn_id, .cutoff = opening.cutoff, .operation_id = operation_id, .session = session });
    }
    const positions = try r.positions(session);
    if (opening.agents_md != 0) r.writeCount(project_agents_md, .{
        .session = session,
        .turn_id = turn_id,
        .position_base = try positions.take(opening.agents_md),
    }, opening.agents_md);
    if (opening.bound != 0) r.writeCount(bind_admissions, .{ .turn_id = turn_id, .session = session, .cutoff = opening.cutoff }, opening.bound);
    if (opening.bound != 0 and opening.project) {
        r.writeCount(project_messages, .{
            .session = session,
            .turn_id = turn_id,
            .position_base = try positions.take(opening.bound + opening.skills),
            .first_admission = opening.first_admission,
        }, opening.bound);
        if (opening.skills != 0) r.writeCount(project_skills, .{ .session = session, .turn_id = turn_id, .first_admission = opening.first_admission }, opening.skills);
    }
    if (opening.instructions != 0) {
        r.writeCount(project_instructions, .{
            .session = session,
            .turn_id = turn_id,
            .position_base = try positions.take(opening.instructions),
            .revision = opening.operation.revision,
        }, opening.instructions);
    }
    const position = try positions.take(1);
    const values = &opening.operation;
    r.write(insert_operation, .{
        .operation_id = operation_id,
        .turn_id = turn_id,
        .session = session,
        .revision = values.revision,
        .cutoff = opening.cutoff,
        .position = position,
        .compaction = values.compaction,
        .compaction_trigger = values.compaction_trigger,
        .output_reservation = values.output_reservation,
        .reasoning_effort = values.reasoning_effort,
        .history_floor = values.history_floor,
        .history_level = values.history_level,
        .history_dropped = values.history_dropped,
        .model = values.model,
        .shipped_context_window = values.shipped_context_window,
        .unlisted_context_window = @import("../../product_defaults.zig").unlisted_context_window,
        .tool_set_id = values.tool_set_id,
        .shipped_output_limit = values.shipped_output_limit,
        .unlisted_output_limit = @import("../../product_defaults.zig").unlisted_output_limit,
    });
    return .{ .binding = .{ .turn_id = turn_id, .operation_id = operation_id, .attempt_ordinal = 1 }, .position = position };
}

/// Every Session's oldest selection for `kind`, with its Session's facts: the admission path while the ready set is not trusted.
fn queueSelection(reader: anytype, kind: ModelAdmissionKind, found: *runnable_selection.Result, row: *SelectedRow, facts_found: *store_access.Found) void {
    switch (kind) {
        .message => {
            reader.read(runnable_selection, .{}, found);
            reader.readInto(selected_context, .{}, row, facts_found);
        },
        .open_turn_message => {
            reader.read(open_turn_selection, .{}, found);
            reader.readInto(open_turn_context, .{}, row, facts_found);
        },
        .tool_continuation => {
            reader.read(tool_continuation_selection, .{}, found);
            reader.readInto(tool_continuation_context, .{}, row, facts_found);
        },
    }
}

const IdleChecks = struct {
    scope: IdleScope = .all,
    whole: ?Disagrees = null,
    scoped: reads_domain.First(Disagrees) = .{},
    blocked: reads_domain.First(blocked_operation.Row) = .{},
    /// A scoped check also validates the scope's blocked tool calls, so a clean one can advance the checkpoint.
    outcomes: reads_domain.ToolOutcomeCheck = .{},

    /// `checks` must stay put until the reads run.
    fn queue(checks: *IdleChecks, reader: anytype, scope: IdleScope) void {
        checks.scope = scope;
        switch (scope) {
            .all => reader.read(disagreeing_continuation, .{}, &checks.whole),
            .sessions => |sessions| for (sessions) |*id| {
                reader.readEach(disagreeing_continuation_in, .{ .session = id }, 1, &checks.scoped);
                reader.readEach(blocked_tool_calls_in, .{ .session = id }, std.math.maxInt(u64), &checks.outcomes);
            },
        }
        reader.readEach(blocked_operation, .{}, 1, &checks.blocked);
    }

    /// Whether the scope's checks all ran clean, so the next survey may read only Sessions written after this one:
    /// no continuation marker disagrees, and either no Turn waits on tool calls or the scope's blocked calls were validated:
    /// a scoped check validates its own (`finish`), and a whole check only when the caller ran `validateBlockedToolCalls`.
    pub fn clean(checks: *const IdleChecks, whole_validated: bool) bool {
        const validated = checks.scope == .sessions or whole_validated;
        return checks.markersAgree() and (checks.blocked.row == null or validated);
    }

    fn markersAgree(checks: *const IdleChecks) bool {
        return checks.whole == null and checks.scoped.row == null;
    }

    /// Runs after the queued reads: a scoped check's tool calls are validated by then.
    fn finish(checks: *IdleChecks) error{CorruptStore}!void {
        if (checks.scope == .sessions) try checks.outcomes.finish();
    }

    fn settled(checks: *const IdleChecks) error{CorruptStore}!bool {
        if (!checks.markersAgree()) return error.CorruptStore;
        return checks.blocked.row == null;
    }
};

pub const AdmitModel = struct {
    pub const rounds = transition.rounds(.{
        .select = .{ .always, error.RunnableSelectionFailed, .{
            .{ selected_context, error.SessionReadFailed },
            .{ open_turn_context, error.SessionReadFailed },
            .{ tool_continuation_context, error.SessionReadFailed },
            .{ picked_context, error.SessionReadFailed },
        } },
        .floor_facts = .{ .branch, error.CorruptStore },
        .floor_page = .{ .paged, error.CorruptStore },
        .dropped = .{ .branch, error.CorruptStore },
        .inherited = .{ .branch, error.CorruptStore },
        .offer_project = .{.branch},
        .offer_lookup = .{.branch},
        .offer_intern = .{.branch},
    });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .floor_facts;
    pub const Input = struct {
        entry: *const store_core.Entry,
        kind: ModelAdmissionKind,
        pressure: Pressure,
        preparation: *AdmissionPreparation,
        faults: Faults,
        start: ?Starting,
        scratch: *Scratch,
        /// The Session the ready set picked; null reads every Session's.
        picked: ?*const change_ring.Id = null,
    };
    pub const Result = ?AttemptAdmission;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{ SelectionChanged, ProjectionFailed, InstructionSelectionFailed, CompactionDue };
    pub const Declined = error{};

    pub const Starting = struct { start: historical_domain.Start, selector: *const @FieldType(Store, "selector") };

    pub const Scratch = struct {
        model: @FieldType(SelectedRow, "model"),
        wire: replay_binding.Wire,
        request: historical_domain.SettingsRead,
        read: union(enum) {
            facts: SelectedRow,
            floor: history_floor_domain.FloorSearch,
            inherited: history_floor_domain.InheritedFloor,
            offer: tool_offer.Freeze,
        },
    };

    input: Input,
    found: runnable_selection.Result = undefined,
    plain: PickedReads = .{},
    facts_found: store_access.Found = undefined,
    admitting: Admitting = undefined,
    dropped: history_floor_domain.DroppedEntries = .{},
    room: ?history_floor_domain.Choice = null,
    floor: ?u64 = null,
    offer: u64 = 0,
    binding: AttemptBinding = undefined,
    opened: bool = false,
    /// The selection found nothing: a picked Session's readiness was stale.
    missed: bool = false,

    const Admitting = struct {
        session: rsql.SessionHead,
        revision: u64,
        policy: model_capability.CompactionPolicy,
        reasoning_effort: ?model_capability.ReasoningEffort,
        shipped_context_window: u64,
        shipped_output_limit: u32,
        instructions: u64,
        agents_md: u64,
        tool_set_id: u64,
        loaded_tool_set_id: ?u64,
        app_tool_set_id: ?u64,
        offer_stale: bool,
        compaction: bool,
        weighed: ?PressureGuard,
    };

    pub fn step(t: *AdmitModel, r: *transition.Round(AdmitModel), ran: ?rounds.At) !transition.Next(AdmitModel) {
        const at = ran orelse {
            t.input.scratch.read = .{ .facts = undefined };
            const facts = &t.input.scratch.read.facts;
            if (t.input.picked) |session| {
                t.plain.queueReads(r, session);
                r.readInto(picked_context, .{ .session = session }, facts, &t.facts_found);
            } else queueSelection(r, t.input.kind, &t.found, facts, &t.facts_found);
            return .{ .round = .select };
        };
        switch (at) {
            .select => {
                const store = t.input.entry.store;
                if (t.input.picked != null) t.found = t.plain.selection(t.input.kind, .of(store.servedSet(), store.connectionPauses()), &t.input.scratch.read.facts, t.facts_found);
                return t.decide(r);
            },
            .floor_facts, .floor_page => {
                const search = &t.input.scratch.read.floor;
                if (try search.next(r)) return .{ .round = .floor_page };
                const room = search.room() orelse return error.CorruptStore;
                t.room = room.choice;
                t.floor = room.choice.floor;
                t.dropped.queue(r, search.operation, room);
                return .{ .round = .dropped };
            },
            .dropped => return t.freeze(r),
            .inherited => {
                t.floor = t.input.scratch.read.inherited.floor(replay_wire.bindingOf(t.input.scratch.wire, t.input.scratch.model.slice()));
                return t.freeze(r);
            },
            .offer_project => {
                try t.input.scratch.read.offer.intern(r);
                return .{ .round = .offer_lookup };
            },
            .offer_lookup => {
                const offer = &t.input.scratch.read.offer;
                t.offer = try offer.set(r);
                if (offer.interning.inserted) return .{ .round = .offer_intern };
                return t.queueAdmission(r);
            },
            .offer_intern => return t.queueAdmission(r),
        }
    }

    fn decide(t: *AdmitModel, r: *transition.Round(AdmitModel)) !transition.Next(AdmitModel) {
        const selection = if (t.found) |*value| value else {
            t.missed = true;
            // A picked Session's miss is the set's stale entry, not an empty Store: the next pick may use what is prepared.
            if (t.input.picked != null) return .{ .done = null };
            t.input.preparation.deinit();
            return .{ .done = null };
        };
        if (selection.cutoff.get() < selection.first_admission.get()) return error.CorruptStore;
        const session_ref: []const u8 = &selection.session.ref;
        const first_admission = selection.first_admission.get();
        if (!t.facts_found.get()) return error.CorruptStore;
        const facts = &t.input.scratch.read.facts;
        t.input.scratch.model = facts.model;
        t.input.scratch.wire = replay_wire.wireOf(facts.provider, facts.codec);
        if (facts.session.next_position != selection.session.next_position) return error.SelectionChanged;
        const compacts = configuration_domain.compactsWith(facts.codec, facts.host_compacts);
        const policy = model_capability.compactionPolicy(facts.model.slice(), compacts, if (facts.compaction_trigger) |trigger| trigger.get() else null, facts.output_reservation);
        var compaction: turn_policy.CompactionFacts = .{
            .trigger = policy.compaction_trigger,
            .compacts = compacts,
            .context_changed = false,
            .usage_tokens = null,
            .uncovered_bytes = 0,
            .builtin_instruction_bytes = model_catalog.builtinInstructions(facts.model.slice()).bytes().len,
            .output_reservation = policy.output_reservation,
        };
        if (facts.latest_turn != null) {
            if (facts.latest_operation == null) return error.CorruptStore;
            const latest_first = facts.latest_first orelse return error.CorruptStore;
            const resolution: []const u8 = if (facts.latest_resolution) |*code| code.slice() else "";
            const request = replay_wire.bindingOf(replay_wire.wireOf(facts.provider, facts.codec), facts.model.slice());
            const latest_producer = try replay_wire.optionalBinding(facts.latest_provider, facts.latest_codec, if (facts.latest_model) |*model| model.slice() else null);
            compaction.previous = previousTurn(facts.latest_compaction orelse return error.CorruptStore, resolution, facts.latest_active, latest_first.get(), first_admission, replaysBase((facts.latest_compaction orelse false) and facts.latest_host, latest_producer, request));
        }
        var purpose = turn_policy.nextPurpose(compaction);
        var weighed: ?PressureGuard = null;
        if (try takeContext(&compaction, facts, replay_wire.bindingOf(replay_wire.wireOf(facts.provider, facts.codec), facts.model.slice()), session_ref)) |coverage| {
            purpose = turn_policy.nextPurpose(compaction);
            if (purpose != .compaction) if (turn_policy.compactingBytes(compaction)) |limit| switch (t.input.pressure) {
                .over => purpose = .compaction,
                .weighed => {
                    const prepared = t.input.preparation;
                    if (prepared.matches(t.input.kind, selection, facts, coverage) and prepared.phase == .ready) {
                        selection.cutoff = prepared.selection.cutoff;
                        selection.selected = prepared.selection.selected;
                        selection.skills = prepared.selection.skills;
                        prepared.read.total.apply(&compaction, facts.provider, facts.model.slice());
                        const adjusted_limit = turn_policy.compactingBytes(compaction);
                        if (adjusted_limit == null) {
                            purpose = .compaction;
                        } else weighed = .{ .parts = .{
                            .session = facts.session,
                            .covered = coverage.covered,
                            .frontier = coverage.frontier,
                            .results = coverage.results,
                            .limit = @min(adjusted_limit.?, std.math.maxInt(i64)),
                            .manifest_bytes = prepared.read.total.manifest_bytes,
                            .text_bytes = prepared.read.total.text_bytes,
                            .cutoff = selection.cutoff.get(),
                        } };
                    } else {
                        prepared.capture(t.input.kind, selection, facts, coverage);
                        prepared.phase = .candidate;
                        weighed = .{ .plain = .{
                            .session = facts.session,
                            .covered = coverage.covered,
                            .frontier = coverage.frontier,
                            .results = coverage.results,
                            .limit = @min(limit, std.math.maxInt(i64)),
                            .cutoff = selection.cutoff.get(),
                        } };
                    }
                },
            };
        }
        const deepens = if (compaction.previous) |previous|
            purpose == .compaction and previous.purpose == .compaction and previous.context_overflow and previous.turn_active
        else
            false;
        const latest: u64 = if (deepens) (facts.latest_operation orelse return error.CorruptStore).get() else 0;
        t.admitting = .{
            .session = facts.session,
            .revision = facts.revision.get(),
            .policy = policy,
            .reasoning_effort = configuration_domain.effectiveReasoningEffort(facts),
            .shipped_context_window = model_capability.contextWindow(model_catalog.shipped, facts.model.slice()),
            .shipped_output_limit = model_capability.outputLimit(model_catalog.shipped, facts.model.slice()),
            .instructions = if (purpose == .compaction) 0 else facts.instructions,
            .agents_md = if (purpose == .compaction) 0 else facts.agents_md,
            .tool_set_id = facts.tool_set_id.get(),
            .loaded_tool_set_id = if (facts.loaded_tool_set_id) |id| id.get() else null,
            .app_tool_set_id = if (facts.app_tool_set_id) |id| id.get() else null,
            .offer_stale = facts.offer_stale,
            .compaction = purpose == .compaction,
            .weighed = weighed,
        };
        if (deepens) {
            t.input.preparation.floor_operation = latest;
            const prepared_floor = if (t.input.preparation.floor) |mapped| if (mapped.value.ready) &mapped.value.prepared.? else null else null;
            t.input.scratch.read = .{ .floor = .{ .operation = latest, .prepared = prepared_floor } };
            t.input.scratch.read.floor.start(r);
            return .{ .round = .floor_facts };
        }
        if (purpose == .compaction) {
            t.input.scratch.read = .{ .inherited = .{} };
            t.input.scratch.read.inherited.queue(r, session_ref, selection.session.next_position.get());
            return .{ .round = .inherited };
        }
        return t.freeze(r);
    }

    fn freeze(t: *AdmitModel, r: *transition.Round(AdmitModel)) !transition.Next(AdmitModel) {
        const admitting = &t.admitting;
        if (tool_offer.Freeze.unchanged(admitting.tool_set_id, admitting.loaded_tool_set_id, admitting.offer_stale)) |offer| {
            t.offer = offer;
            return t.queueAdmission(r);
        }
        t.input.scratch.read = .{ .offer = .{} };
        t.input.scratch.read.offer.project(r, admitting.tool_set_id, admitting.loaded_tool_set_id, admitting.app_tool_set_id orelse 0);
        return .{ .round = .offer_project };
    }

    fn queueAdmission(t: *AdmitModel, r: *transition.Round(AdmitModel)) !transition.Next(AdmitModel) {
        const selection = &t.found.?;
        const admitting = &t.admitting;
        const first_admission = selection.first_admission.get();
        const selected = if (admitting.compaction and !selection.session_retry) 0 else selection.selected;
        if (admitting.weighed) |guard| switch (guard) {
            .plain => |args| r.write(within_pressure, args),
            .parts => |args| r.write(within_compound_pressure, args),
        };
        const opened = try queueOpen(r, &.{
            .session = admitting.session,
            .turn = if (selection.turn_id) |existing| existing.get() else null,
            .first_admission = first_admission,
            .cutoff = selection.cutoff.get(),
            .bound = selected,
            .project = !selection.session_retry,
            .skills = selection.skills,
            .agents_md = admitting.agents_md,
            .instructions = admitting.instructions,
            .operation = .{
                .revision = admitting.revision,
                .compaction = admitting.compaction,
                .compaction_trigger = admitting.policy.compaction_trigger,
                .output_reservation = admitting.policy.output_reservation,
                .reasoning_effort = admitting.reasoning_effort,
                .history_floor = t.floor,
                .history_level = if (t.room) |choice| choice.level else null,
                .history_dropped = if (t.room != null) t.dropped.dropped() else null,
                .model = t.input.scratch.model.slice(),
                .shipped_context_window = admitting.shipped_context_window,
                .tool_set_id = t.offer,
                .shipped_output_limit = admitting.shipped_output_limit,
            },
        });
        const position = opened.position;
        if (t.input.faults.attempt_before_commit) return error.InjectedAttemptCommitFailure;
        t.binding = opened.binding;
        if (t.input.start) |starting| if (starting.start.open(t.binding)) {
            t.opened = true;
            const request = &t.input.scratch.request;
            request.* = .init(starting.start.view, starting.start.settings, starting.selector);
            request.readAhead(starting.start, &admitting.session.ref, position);
        };
        return .commit;
    }

    pub fn follow(t: *AdmitModel) ?*historical_domain.SettingsRead {
        return if (t.opened) &t.input.scratch.request else null;
    }

    pub fn committed(t: *const AdmitModel) Result {
        const started = t.opened and t.input.start.?.start.view.read != null;
        if (t.opened and !started) t.input.start.?.start.view.close();
        return .{ .permit = .{ .binding = t.binding }, .request_started = started };
    }

    pub fn failed(t: *AdmitModel) void {
        if (t.opened) t.input.start.?.start.view.close();
    }
};

pub const DispatchWork = struct {
    core: bool,
    mcp: bool,
    bash: bool,
    message: bool,
    tool_continuation: bool,
    retry: bool,
    retry_waiting: bool,

    pub const unknown: DispatchWork = .{ .core = true, .mcp = true, .bash = true, .message = true, .tool_continuation = true, .retry = true, .retry_waiting = true };
};

/// What the ready set answers for a survey: whether a message is admissible (among those an open Turn takes while
/// Turns are paused), whether a continuation is ready, whether an open Turn waits to retry its Operation, and
/// whether one such retry is scheduled.
pub const Kept = struct {
    message: bool,
    continuation: bool,
    retry: bool,
    retry_waiting: bool,
    /// The lane whose call is oldest among the lanes open now: a declined approval or a call whose arguments are
    /// gone is the core lane's.
    core_call: bool,
    mcp: bool,
    bash: bool,

    /// While the set is not trusted: admission then reads the Store.
    pub const unknown: Kept = .{ .message = true, .continuation = true, .retry = true, .retry_waiting = true, .core_call = true, .mcp = true, .bash = true };
};

pub const DispatchSurvey = struct {
    actions: action_domain.WorkProbe = .{},
    idle: IdleChecks = .{},

    pub const named = .{.{ blocked_operation, error.CallReadFailed }};

    pub fn queue(survey: *DispatchSurvey, reader: anytype, scope: IdleScope) void {
        survey.actions.queue(reader);
        survey.idle.queue(reader, scope);
    }

    /// `kept` is what the ready set answers; the survey reads none of it itself.
    fn unsettled(survey: *DispatchSurvey, kept: Kept) error{CorruptStore}!bool {
        try survey.idle.finish();
        if (kept.message and kept.continuation) return false;
        return !try survey.idle.settled();
    }

    pub fn work(survey: *DispatchSurvey, kept: Kept) error{CorruptStore}!?DispatchWork {
        if (try survey.unsettled(kept)) return null;
        return survey.found(kept);
    }

    /// Runs the queued reads.
    pub fn run(reader: anytype) !void {
        try store_access.runNamed(reader, DispatchSurvey.named, error.TurnReadFailed);
    }

    /// The work the survey found once its reads ran, validating every blocked tool call when its whole idle check
    /// was unsettled.
    pub fn conclude(survey: *DispatchSurvey, reader: anytype, kept: Kept) !Surveyed {
        const whole_validated = try survey.unsettled(kept) and survey.idle.scope == .all;
        if (whole_validated) try validateBlockedToolCalls(reader, &survey.idle.scope);
        return .{ .work = survey.found(kept), .clean = survey.idle.clean(whole_validated) };
    }

    fn found(survey: *const DispatchSurvey, kept: Kept) DispatchWork {
        return .{
            .core = survey.actions.linked() or kept.core_call,
            .mcp = kept.mcp,
            .bash = kept.bash,
            .message = kept.message,
            .tool_continuation = kept.continuation,
            .retry = kept.retry,
            .retry_waiting = kept.retry and kept.retry_waiting,
        };
    }
};

/// The work a survey found, and whether its idle check read its whole scope clean.
pub const Surveyed = struct { work: DispatchWork, clean: bool };

const due_retries = rsql.Read(.{
    .sql = retry_admission_select_text,
    .Args = struct { now_ms: u64, after: u64 },
    .Row = struct { turn_id: rsql.Positive, operation_id: rsql.Positive, attempt_ordinal: rsql.Positive, retry_due_at_ms: u64, session: rsql.SessionHead },
    .cardinality = .each,
});

const next_scheduled_retry = rsql.Read(.{
    .sql = "SELECT o.retry_due_at_ms FROM model_operation o @index(model_operation_retry_due) JOIN session s ON s.session_ref=o.session_ref " ++
        "WHERE o.resolution_code IS NULL AND " ++ rules.render(store_schema.retryAllowanceOpen("o")) ++ " " ++
        "AND o.retry_due_at_ms>?1 AND " ++ admitsSql("o.session_ref", "s.provider") ++
        " ORDER BY o.retry_due_at_ms LIMIT 1",
    .Args = struct { now_ms: u64 },
    .Row = struct { retry_due_at_ms: u64 },
    .cardinality = .optional,
});

pub const retry_admission_select_sql = due_retries.sql;

const retry_attempt = rsql.Write(.{
    .sql = "UPDATE model_operation SET " ++ model_attempt.replacement_sql ++ ",attempt_ordinal=?2,retry_due_at_ms=0,attempt_at=@now,retry_scheduled_at=NULL " ++
        "WHERE operation_id=?1 AND session_ref=@session(?6) AND turn_id=?3 AND resolution_code IS NULL " ++
        "AND attempt_ordinal=?4 AND " ++ rules.render(store_schema.retryAllowanceOpen("")) ++ " AND retry_due_at_ms<=?5",
    .Args = struct { operation_id: u64, replacement: u64, turn_id: u64, attempt_ordinal: u64, now_ms: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.RetryNoLongerDue } },
});

const RetryChoice = struct {
    active: ActiveOperationFilter,
    now_ms: u64,
    scanned: u64 = 0,
    page_rows: u64 = 0,
    after: u64 = 0,
    chosen: ?due_retries.Row = null,
    corrupt: bool = false,

    pub fn visit(choice: *RetryChoice, row: *const due_retries.Row) bool {
        if (row.attempt_ordinal.get() >= retry_policy.maximum_attempts or row.retry_due_at_ms > choice.now_ms) {
            choice.corrupt = true;
            return false;
        }
        choice.scanned += 1;
        choice.page_rows += 1;
        choice.after = row.operation_id.get();
        if (choice.active.contains(row.operation_id.get())) return true;
        choice.chosen = row.*;
        return false;
    }
};

pub const AdmitRetry = struct {
    pub const rounds = transition.rounds(.{
        .first_page = .{ .always, error.RetrySelectionFailed },
        .next_page = .{ .paged, error.RetrySelectionFailed },
    });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = null;
    pub const Input = struct { io: std.Io, active: ActiveOperationFilter, scheduled: ?*?u64 };
    pub const Result = ?AttemptAdmission;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Declined = error{RetryNoLongerDue};
    pub const Guards = Declined;

    input: Input,
    limit: u64 = 0,
    choice: RetryChoice = undefined,
    next_scheduled: next_scheduled_retry.Result = null,

    pub fn step(t: *AdmitRetry, r: *transition.Round(AdmitRetry), ran: ?rounds.At) !transition.Next(AdmitRetry) {
        const page = ran orelse {
            const now_ms = std.math.cast(u64, try store_core.readUnixMilliseconds(t.input.io)) orelse return error.IntegerOutOfRange;
            t.limit = try std.math.add(u64, t.input.active.maximum_exclusions, 1);
            t.choice = .{ .active = t.input.active, .now_ms = now_ms };
            t.queuePage(r);
            if (t.input.scheduled != null) r.read(next_scheduled_retry, .{ .now_ms = now_ms }, &t.next_scheduled);
            return .{ .round = .first_page };
        };
        if (page == .first_page) if (t.input.scheduled) |out| {
            out.* = if (t.next_scheduled) |row| row.retry_due_at_ms else null;
        };
        if (t.choice.corrupt) return error.CorruptStore;
        if (t.choice.chosen == null and t.choice.scanned < t.limit and t.choice.page_rows >= retry_admission_page_rows) {
            t.queuePage(r);
            return .{ .round = .next_page };
        }
        const chosen = t.choice.chosen orelse return .{ .done = null };
        r.write(retry_attempt, .{
            .operation_id = chosen.operation_id.get(),
            .replacement = chosen.attempt_ordinal.get() + 1,
            .turn_id = chosen.turn_id.get(),
            .attempt_ordinal = chosen.attempt_ordinal.get(),
            .now_ms = t.choice.now_ms,
            .session = chosen.session,
        });
        if (r.faults().attempt_before_commit) return error.InjectedAttemptCommitFailure;
        return .commit;
    }

    fn queuePage(t: *AdmitRetry, r: *transition.Round(AdmitRetry)) void {
        t.choice.page_rows = 0;
        r.readEach(due_retries, .{ .now_ms = t.choice.now_ms, .after = t.choice.after }, t.limit - t.choice.scanned, &t.choice);
    }

    pub fn committed(t: *const AdmitRetry) Result {
        const chosen = t.choice.chosen.?;
        return .{ .permit = .{ .binding = .{
            .turn_id = chosen.turn_id.get(),
            .operation_id = chosen.operation_id.get(),
            .attempt_ordinal = chosen.attempt_ordinal.get() + 1,
        } } };
    }

    pub fn declined(_: *const AdmitRetry, _: Declined) Result {
        return null;
    }
};

fn blockedOperationsSql(comptime filter: []const u8) []const u8 {
    return "FROM turn active JOIN model_operation operation ON operation.operation_id=active.operation_id " ++
        "WHERE " ++ filter ++ "active.outcome_code IS NULL AND " ++ store_schema.resolutionIs("operation.resolution_code", .tool_proposals);
}

const blocked_operations_sql = blockedOperationsSql("");

const blocked_operation = rsql.Read(.{
    .sql = "SELECT operation.operation_id " ++ blocked_operations_sql,
    .Args = struct {},
    .Row = struct { operation_id: rsql.Positive },
    .cardinality = .each,
});

const blocked_tool_calls = reads_domain.ToolOutcome("", "SELECT DISTINCT operation.operation_id," ++
    reads_domain.expectedCallsSql("operation.operation_id") ++ " " ++ blocked_operations_sql, struct {}, false);

const blocked_tool_calls_in = reads_domain.ToolOutcome("", "SELECT DISTINCT operation.operation_id," ++
    reads_domain.expectedCallsSql("operation.operation_id") ++ " " ++ blockedOperationsSql("active.session_ref=?1 AND "), struct { session: []const u8 }, false);

pub const idle_statements = .{ disagreeing_continuation, blocked_operation, blocked_tool_calls, disagreeing_continuation_in, blocked_tool_calls_in };

/// Reads the blocked tool calls of the idle check's scope: a call's outcome rows change only in a commit that touches its Session.
fn validateBlockedToolCalls(reader: anytype, scope: *const IdleScope) !void {
    var check: reads_domain.ToolOutcomeCheck = .{};
    queueBlockedToolCalls(reader, scope, &check);
    try store_access.runAs(reader, error.CallReadFailed);
    try check.finish();
}

/// `scope` must stay put until the reads run: they bind its Sessions.
fn queueBlockedToolCalls(reader: anytype, scope: *const IdleScope, check: *reads_domain.ToolOutcomeCheck) void {
    switch (scope.*) {
        .all => reader.readEach(blocked_tool_calls, .{}, std.math.maxInt(u64), check),
        .sessions => |sessions| for (sessions) |*id|
            reader.readEach(blocked_tool_calls_in, .{ .session = id }, std.math.maxInt(u64), check),
    }
}

test "an idle check is clean only when markers agree and any blocked tool calls were validated" {
    const Case = struct { scoped: bool, disagrees: bool, blocked: bool, whole_validated: bool, clean: bool };
    for ([_]Case{
        .{ .scoped = false, .disagrees = false, .blocked = false, .whole_validated = false, .clean = true },
        .{ .scoped = false, .disagrees = false, .blocked = true, .whole_validated = false, .clean = false },
        .{ .scoped = false, .disagrees = false, .blocked = true, .whole_validated = true, .clean = true },
        .{ .scoped = false, .disagrees = true, .blocked = false, .whole_validated = false, .clean = false },
        .{ .scoped = false, .disagrees = true, .blocked = true, .whole_validated = true, .clean = false },
        .{ .scoped = true, .disagrees = false, .blocked = true, .whole_validated = false, .clean = true },
        .{ .scoped = true, .disagrees = true, .blocked = true, .whole_validated = false, .clean = false },
    }) |case| {
        var checks: IdleChecks = .{ .scope = if (case.scoped) .{ .sessions = &.{} } else .all };
        if (case.disagrees) checks.whole = std.mem.zeroes(Disagrees);
        if (case.blocked) checks.blocked.row = .{ .operation_id = .of(1) };
        try std.testing.expectEqual(case.clean, checks.clean(case.whole_validated));
    }
}

test "queued-input rules render the text the admission statements were built from" {
    try std.testing.expectEqualStrings("m.turn_id IS NULL AND NOT (EXISTS(SELECT 1 FROM session_stop source_stop WHERE source_stop.session_ref=m.session_ref AND m.admission_id<=source_stop.admission_cutoff) OR EXISTS(SELECT 1 FROM session_stop_owed owed WHERE owed.child_ref=m.session_ref AND owed.settled=0))", comptime rules.render(queuedInput("m")));
    try std.testing.expectEqualStrings("prior.session_ref=m.session_ref AND prior.turn_id=?2 AND prior.admission_id>=?4 AND prior.admission_id<m.admission_id", comptime rules.render(selectedBefore("m")));
}

test "CompactionRead advance at the bytes stage needs a parts-pressure read while the uncovered bytes are unknown" {
    var read: CompactionRead = .{
        .session = "",
        .boundary = 5,
        .provider = undefined,
        .codec = undefined,
        .model = "",
        .wire = undefined,
        .facts = undefined,
        .stage = .bytes,
        .bytes = .{ .uncovered_bytes = null },
        .bytes_args = .{ .session = "s", .covered = 1, .frontier = 2, .results = 3 },
    };

    try std.testing.expectError(error.PartsPressureRequired, read.advance(null));
    try std.testing.expectEqual(@as(@TypeOf(read.stage), .bytes), read.stage);
}

test "CompactionRead advance at the bytes stage finishes with the uncovered bytes it already knows and reads no pressure" {
    var read: CompactionRead = .{
        .session = "",
        .boundary = 5,
        .provider = undefined,
        .codec = undefined,
        .model = "",
        .wire = undefined,
        .facts = undefined,
        .stage = .bytes,
        .bytes = .{ .uncovered_bytes = 42 },
        .bytes_args = .{ .session = "s", .covered = 1, .frontier = 2, .results = 3 },
    };

    try read.advance(null);
    try std.testing.expectEqual(@as(@TypeOf(read.stage), .done), read.stage);
    try std.testing.expectEqual(@as(u64, 42), read.facts.uncovered_bytes);
}
