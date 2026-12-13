const Pending = @import("../../session_state.zig").Pending;
const compaction_writer = @import("compaction_writer.zig");
const connection = @import("../../connection.zig");
const std = @import("std");
const replay_assessment = @import("replay_assessment.zig");
const replay_recipe = @import("../../replay_recipe.zig");
const replay_binding = @import("../../replay_binding.zig");
const replay_wire = @import("replay_wire.zig");
const attempt = @import("../../attempt.zig");
const outcome_code = @import("../../outcome_code.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const provider_name = @import("../../provider_name.zig");
const codecs = @import("../../codecs.zig");
const effort_facts = @import("../../effort_facts.zig");
const product_defaults = @import("../../product_defaults.zig");
const model_catalog = @import("../../model_catalog.zig");
const model_capability = @import("../../model_capability.zig");
const output_format = @import("../../output_format.zig");
const retry_policy = @import("../../retry_policy.zig");
const previous_turn = @import("../../previous_turn.zig");
const pressure_limit = @import("../../pressure_limit.zig");
const turn_policy = @import("../../turn_policy.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const rsql = @import("../rsql.zig");
const ready_set = @import("../../ready_set.zig");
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
const history_totals = @import("../../history_totals.zig");
const compaction_floor = @import("../../compaction_floor.zig");
const session_facts = @import("session_facts.zig");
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
    ") AND " ++ reads_domain.callsWrittenSql("current.operation_id", "current.session_ref") ++ " AND NOT EXISTS(" ++
    " SELECT 1 FROM model_output_item item " ++
    " LEFT JOIN action_operation action ON action.parent_operation_id=item.operation_id " ++
    " AND action.session_ref=item.session_ref AND action.call_ordinal=item.call_ordinal" ++
    " WHERE item.operation_id=current.operation_id AND item.item_ordinal>=0 AND item.session_ref=current.session_ref AND item.item_kind=3 " ++
    "AND item.rejection_code IS NULL AND " ++ rules.render(tool_fulfillment.actionPosition("action")) ++ " IS NULL" ++
    ")";
const continues_with_input_sql =
    "(" ++ store_schema.oneOf("current.resolution_code", &turn_policy.continues_with_input) ++ " OR (" ++ complete_tool_results_sql ++ "))";
pub const continues_without_input_sql =
    "(" ++ store_schema.oneOf("current.resolution_code", &turn_policy.continues_without_input) ++ " OR (" ++ complete_tool_results_sql ++ "))";
fn queuedInput(comptime message: []const u8) rules.Expr {
    return rules.of("{m}.turn_id IS NULL AND NOT {stopped}", .{
        .m = message,
        .stopped = action_domain.sessionStopped(rules.of("{m}.session_ref", .{ .m = message }), rules.of("{m}.admission_id<=source_stop.admission_cutoff", .{ .m = message })),
    });
}
pub const queued_input_sql = rules.render(queuedInput("m"));

const waiting_after_prepared = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ firstQueuedAfterSql("?1", "?2") ++ " AS next",
    .Args = struct { session: []const u8, after: u64 },
    .Row = struct { next: ?rsql.Positive },
    .cardinality = .one,
});

pub fn firstQueuedAfterSql(comptime session: []const u8, comptime after: []const u8) []const u8 {
    return "(SELECT min(n.admission_id) FROM admission n WHERE n.session_ref=" ++ session ++ " AND n.admission_id>" ++ after ++ " AND " ++ rules.render(queuedInput("n")) ++ ")";
}
const continues_flag_sql = "(SELECT continues_state.turn_continues FROM session_state continues_state WHERE continues_state.session_ref=active.session_ref)";
const continues_sql = continues_flag_sql ++ "=1";
const takes_later_input_sql = "NOT EXISTS(SELECT 1 FROM admission initial WHERE initial.admission_id=active.first_admission_id AND initial.session_ref=active.session_ref AND initial.retry_turn_id IS NOT NULL " ++
    "AND " ++ continues_sql ++ " AND NOT EXISTS(SELECT 1 FROM model_call response WHERE response.turn_id=active.turn_id AND response.session_ref=active.session_ref AND response.purpose=0))";
const open_turn_takes_input_sql =
    "EXISTS(" ++
    " SELECT 1 FROM turn active JOIN model_call current ON current.operation_id=active.operation_id AND current.session_ref=active.session_ref " ++
    " WHERE active.session_ref=m.session_ref AND active.outcome_at=0 " ++
    " AND " ++ takes_later_input_sql ++ " AND " ++ continues_with_input_sql ++
    ")";
const runnable_eligibility_sql =
    queued_input_sql ++ " AND (NOT EXISTS(" ++
    " SELECT 1 FROM turn active WHERE active.session_ref=m.session_ref AND active.outcome_at=0" ++
    ") OR " ++ open_turn_takes_input_sql ++ ")";
const Selection = struct {
    session: rsql.SessionHead,
    first_admission: rsql.Positive,
    cutoff: rsql.Positive,
    next_admission: ?rsql.Positive,
    selected: u64,
    session_retry: bool,
    skills: u64,
    message_bytes: u64,
    message_parts: u64,
    skill_bytes: u64,
    turn_id: ?rsql.Positive,
};

const batch_end = "CASE WHEN m.retry_turn_id IS NULL THEN " ++ std.fmt.comptimePrint("{d}", .{std.math.maxInt(i64)}) ++ " ELSE m.admission_id END";

fn admitsSql(comptime session_ref: []const u8, comptime provider: []const u8) []const u8 {
    return "@admits(" ++ provider ++ ") AND NOT " ++ history_import_domain.importingSql(session_ref);
}

fn runnableCandidateSql(comptime eligibility: []const u8, comptime scope: []const u8) []const u8 {
    const index = if (scope.len == 0) " @index(admission_pending)" else "";
    return "SELECT m.session_ref," ++ batch_end ++ " AS batch_end FROM admission m" ++ index ++ " WHERE " ++ scope ++
        admitsSql("m.session_ref", "(SELECT provider FROM session WHERE session_ref=m.session_ref)") ++ " AND " ++ eligibility ++
        " ORDER BY m.admission_id LIMIT 1";
}

fn RunnableSelection(comptime eligibility: []const u8, comptime scope: []const u8, comptime Args: type) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = "WITH candidate AS (" ++ runnableCandidateSql(eligibility, scope) ++ ") " ++
            "SELECT " ++ rsql.session_head_columns ++ ",min(m.admission_id) AS first_admission,max(m.admission_id) AS cutoff," ++
            firstQueuedAfterSql("chosen.session_ref", "chosen.batch_end") ++ " AS next_admission," ++
            "count(*) AS selected,max(m.retry_turn_id) IS NOT NULL AS session_retry," ++
            session_facts.waiting_totals_sql ++ "," ++
            "(SELECT active.turn_id FROM turn active JOIN model_call current ON current.operation_id=active.operation_id " ++
            "WHERE active.session_ref=m.session_ref AND active.outcome_at=0 " ++
            "AND " ++ continues_with_input_sql ++ ") AS turn_id " ++
            "FROM candidate chosen JOIN admission m @index(admission_session_order) " ++
            "ON m.session_ref=chosen.session_ref AND m.admission_id<=chosen.batch_end " ++ content_domain.Field.join("message", "m.content_id") ++ "JOIN session s ON s.session_ref=m.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
            "WHERE " ++ runnable_eligibility_sql ++
            " GROUP BY m.session_ref,chosen.session_ref,chosen.batch_end",
        .Args = Args,
        .Row = Selection,
        .cardinality = .optional,
    });
}
const open_turn_eligibility_sql = queued_input_sql ++ " AND " ++ open_turn_takes_input_sql;
const picked_scope = "m.session_ref=?1 AND ";
pub const runnable_selection = RunnableSelection(runnable_eligibility_sql, "", struct {});
pub const open_turn_selection = RunnableSelection(open_turn_eligibility_sql, "", struct {});
const runnable_selection_in = RunnableSelection(runnable_eligibility_sql, picked_scope, PickedSession);
const open_turn_selection_in = RunnableSelection(open_turn_eligibility_sql, picked_scope, PickedSession);
pub const runnable_selection_sql = runnable_selection.sql;

pub fn readyMessageSql(comptime session: []const u8) []const u8 {
    return oldestInputSql(session, runnable_eligibility_sql);
}

pub fn openTurnMessageSql(comptime session: []const u8) []const u8 {
    return oldestInputSql(session, open_turn_eligibility_sql);
}

fn oldestInputSql(comptime session: []const u8, comptime eligibility: []const u8) []const u8 {
    return "(SELECT min(m.admission_id) FROM admission m WHERE m.session_ref=" ++ session ++ " AND NOT " ++
        history_import_domain.importingSql(session) ++ " AND " ++ eligibility ++ ")";
}

pub fn readyContinuationSql(comptime session: []const u8) []const u8 {
    return "(SELECT min(active.operation_id) FROM turn active WHERE active.session_ref=" ++ session ++ " AND " ++ continuation_ready_sql ++
        " AND NOT " ++ history_import_domain.importingSql(session) ++ ")";
}

const continuation_ready_sql = "active.outcome_at=0 AND " ++ continues_sql ++
    " AND NOT " ++ rules.render(action_domain.sessionStopped(rules.of("active.session_ref", .{}), rules.of("source_stop.selected_turn_id=active.turn_id", .{}))) ++
    " AND NOT EXISTS(SELECT 1 FROM admission m " ++
    "WHERE m.session_ref=active.session_ref AND " ++ queued_input_sql ++ " AND " ++ takes_later_input_sql ++ ")";

pub fn retryingSql(comptime session: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM turn active JOIN model_call current ON current.operation_id=active.operation_id " ++
        "WHERE active.session_ref=" ++ session ++ " AND active.outcome_at=0 AND current.resolution_code IS NULL AND current.retry_due_at_ms IS NOT NULL)";
}

pub fn retryWaitingSql(comptime session: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM turn waiting_turn JOIN model_call waiting ON waiting.operation_id=waiting_turn.operation_id " ++
        "WHERE waiting_turn.session_ref=" ++ session ++ " AND waiting_turn.outcome_at=0 AND waiting.resolution_code IS NULL AND " ++
        rules.render(store_schema.retryAllowanceOpen("waiting")) ++ " AND waiting.retry_due_at_ms>0)";
}

fn toolContinuationSql(comptime from: []const u8, comptime where: []const u8) []const u8 {
    return "SELECT " ++ rsql.session_head_columns ++ ",active.first_admission_id AS first_admission,active.input_cutoff AS cutoff,NULL AS next_admission,0 AS selected,0 AS session_retry,0 AS skills,0 AS message_bytes,0 AS message_parts,0 AS skill_bytes,active.turn_id " ++
        "FROM " ++ from ++ " JOIN session s ON s.session_ref=active.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "WHERE " ++ where ++ continuation_ready_sql ++ " AND " ++ admitsSql("active.session_ref", "s.provider") ++ " ORDER BY active.operation_id LIMIT 1";
}

pub const tool_continuation_selection = rsql.Read(.{
    .loop_debt = true,
    .sql = toolContinuationSql("turn active @index(turn_open_operation)", ""),
    .Args = struct {},
    .Row = Selection,
    .cardinality = .optional,
});

const tool_continuation_selection_in = rsql.Read(.{
    .sql = toolContinuationSql("turn active", "active.session_ref=?1 AND "),
    .Args = PickedSession,
    .Row = Selection,
    .cardinality = .optional,
});

const PickedSession = struct { session: []const u8 };

fn pickedSelection(heads: *const rsql.HeadsRead, kind: ModelAdmissionKind, gate: connection_pause.Gate, context: *const SelectedRow, found: store_access.Found) error{CorruptStore}!?Selection {
    if (!found.get()) return null;
    const head = heads.committed(&context.session.ref) orelse return error.CorruptStore;
    const queue: admission_rule.Queue = .{
        .oldest = if (context.waiting_id) |first| .{ .admission = first.get(), .retry = context.first_retry == first } else null,
        .second = rsql.Positive.optional(context.waiting_second),
        .count = context.waiting_count,
        .newest = rsql.Positive.optional(context.waiting_last) orelse 0,
        .retry = context.first_retry != null,
    };
    const chosen = try session_facts.chosen(.of(kind, &queue, rsql.Positive.optional(context.waiting_id)), gate, head) orelse return null;
    return .{
        .session = context.session,
        .first_admission = .of(chosen.first_admission),
        .cutoff = .of(chosen.cutoff),
        .next_admission = if (chosen.next) |next| .of(next) else null,
        .selected = chosen.selected,
        .session_retry = chosen.session_retry,
        .skills = chosen.skills,
        .message_bytes = chosen.weight.bytes,
        .message_parts = chosen.weight.parts,
        .skill_bytes = chosen.weight.skill_bytes,
        .turn_id = if (chosen.turn) |turn| .of(turn) else null,
    };
}

pub const Probe = if (@import("builtin").is_test) struct {
    heads: rsql.HeadsRead = .{},
    context: SelectedRow = undefined,
    context_found: store_access.Found = .pending,
    statement: runnable_selection.Result = null,

    pub const Answers = struct { plain: ?Selection, statement: ?Selection };

    pub fn run(probe: *Probe, reader: anytype, kind: ModelAdmissionKind, session: *const change_ring.Id) !void {
        switch (kind) {
            .message => reader.read(runnable_selection_in, .{ .session = session }, &probe.statement),
            .open_turn_message => reader.read(open_turn_selection_in, .{ .session = session }, &probe.statement),
            .tool_continuation => reader.read(tool_continuation_selection_in, .{ .session = session }, &probe.statement),
        }
        try reader.run();
        reader.readHeadsFor(.{ .heads_read = &probe.heads });
        queuePicked(reader, kind, session, &probe.context, &probe.context_found);
        try reader.run();
    }

    pub fn answers(probe: *const Probe, kind: ModelAdmissionKind, gate: connection_pause.Gate) Answers {
        return .{ .plain = pickedSelection(&probe.heads, kind, gate, &probe.context, probe.context_found) catch @panic("the picked Session's head is damaged"), .statement = probe.statement };
    }
} else struct {};

pub const retry_admission_page_rows: usize = 101;
fn retryDueSql(comptime now: []const u8) []const u8 {
    return "o.resolved_at=0 AND " ++ rules.render(store_schema.retryAllowanceOpen("o")) ++ " AND o.retry_due_at_ms<=" ++ now;
}
const retry_admission_select_text = std.fmt.comptimePrint(
    "SELECT o.turn_id,o.operation_id,o.attempt_ordinal,o.retry_due_at_ms,o.admission_position,o.history_floor,o.purpose," ++
        compaction_writer.hostWroteSql("o") ++ " AS host," ++ operation_effort.effectiveSql("o") ++ " AS effort," ++
        replay_wire.operationBindingSql("frozen") ++ "," ++ rsql.session_head_columns ++ " " ++
        "FROM model_call o @index(model_call_retry) JOIN session s ON s.session_ref=o.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "JOIN session_revision frozen ON frozen.session_ref=o.session_ref AND frozen.revision=o.settings_revision " ++
        "WHERE " ++ retryDueSql("?1") ++ " AND o.operation_id>?2 AND " ++ admitsSql("o.session_ref", "s.provider") ++
        " ORDER BY o.operation_id LIMIT {d}",
    .{retry_admission_page_rows},
);
pub const DispatchPermit = attempt.DispatchPermit;

pub const AttemptAdmission = struct {
    permit: DispatchPermit,
    request_started: bool = false,
};

pub const latest_turn = rsql.Read(.{
    .sql = "SELECT current.purpose,current.resolution_code,current.operation_id,latest.outcome_code IS NULL AS active,latest.first_admission_id," ++ replay_wire.operationBindingSql("r") ++ "," ++ compaction_writer.hostWroteSql("current") ++ " AS host " ++
        "FROM turn latest @index(turn_session_latest) LEFT JOIN model_call current ON current.operation_id=latest.operation_id " ++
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
    .sql = "SELECT coalesce(min(m.admission_id),0) AS first FROM admission m WHERE m.session_ref=?1 AND " ++ runnable_eligibility_sql,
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
    context: StoredRow = undefined,
    context_found: store_access.Found = .missing,
    bytes_args: context_bytes.Args = undefined,
    bytes: context_bytes.Result = undefined,
    compound_bytes: context_compound_bytes.Result = undefined,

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
                a.readInto(admission_context, .{ .session = read.session }, &read.context, &read.context_found);
            },
            .first => a.read(first_runnable, .{ .session = read.session }, &read.first),
            .bytes => a.read(context_bytes, read.bytes_args, &read.bytes),
            .compound_bytes => a.read(context_compound_bytes, read.bytes_args, &read.compound_bytes),
            .done => return false,
        }
        return true;
    }

    pub fn advance(read: *CompactionRead, pressure: ?*const PartsPressure.Read) !void {
        read.stage = switch (read.stage) {
            .latest => stage: {
                const latest = read.latest orelse break :stage .done;
                if (previous_turn.asksNextInput(latest.purpose == 1, latest.active)) break :stage .first;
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
        read.facts.previous = previous_turn.of(.{
            .first_admission = latest.first_admission_id.get(),
            .compaction = latest.purpose == 1,
            .host = latest.host,
            .resolution = resolution,
            .active = latest.active,
            .producer = replay_wire.bindingOf(replay_wire.wireOf(latest.provider, latest.codec), latest.model.slice()),
        }, next_first, replay_wire.bindingOf(read.wire, read.model));
        if (turn_policy.forcedPurpose(read.facts.previous, read.facts.trigger, read.facts.compacts) != null) return .done;
        if (!read.context_found.get()) return error.CorruptStore;
        const request = replay_wire.bindingOf(read.wire, read.model);
        const stored = try StoredContext.decode(if (read.context.context) |*text| text.slice() else null);
        read.bytes_args = try takeContext(&read.facts, &stored.row(read.context.changed, request), request, read.session) orelse return .done;
        return .bytes;
    }
};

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
        "FROM model_call o JOIN session_revision r ON r.session_ref=o.session_ref AND r.revision=o.settings_revision " ++
        "WHERE o.session_ref=" ++ session ++ " AND " ++ store_schema.oneOf("o.resolution_code", &accepted_resolutions) ++ " " ++
        "AND " ++ replay_wire.sameBindingSql(replay_wire.revisionSide("r"), request) ++ " ORDER BY o.admission_position DESC LIMIT 1";
}

fn historyBytesSql(comptime session: []const u8, comptime usage_position: []const u8, comptime aggregate: []const u8) []const u8 {
    return "(SELECT " ++ aggregate ++ " FROM conversation_entry e @index(conversation_entry_activity_assistant) " ++ content_domain.Field.joinStored("c", "e.content_id") ++
        "WHERE e.session_ref=" ++ session ++ " AND e.entry_kind IN (1,2,4,5) AND e.session_position>" ++ usage_position ++ ")";
}

fn uncoveredBytesUsingSql(comptime session: []const u8, comptime usage_position: []const u8, comptime frontier: []const u8, comptime result_admission: []const u8, comptime cutoff: []const u8, comptime entries: ?[]const u8, comptime batch_first: ?[]const u8, comptime require_parts: ?[]const u8) []const u8 {
    const pending_prefix = " AND m.admission_id<=" ++ cutoff;
    const pending_rule = if (batch_first) |first| queued_input_sql ++ " AND m.admission_id>=" ++ first else runnable_eligibility_sql;
    const aggregate = if (require_parts != null) "CASE WHEN @count_where(c.form<>0)=0 THEN coalesce(sum(c.byte_length),0) END" else "coalesce(sum(c.byte_length),0)";
    const later = "max(" ++ usage_position ++ "," ++ frontier ++ ")";
    const terms = .{
        entries orelse historyBytesSql(session, usage_position, aggregate),
        "(" ++ history_floor_domain.item_bytes_sql ++ " " ++
            "WHERE i.session_ref=" ++ session ++ " AND i.session_position>=max(" ++ usage_position ++ "+1,coalesce((SELECT max(anchor.session_position) " ++
            "FROM model_call b @index(model_call_compaction_bases) CROSS JOIN model_output_item anchor @index(model_output_compaction_anchor) ON anchor.operation_id=b.operation_id AND anchor.session_ref=b.session_ref " ++
            "WHERE b.session_ref=" ++ session ++ " AND b.purpose=1 AND " ++ store_schema.resolutionIs("b.resolution_code", .compacted) ++ " AND b.admission_position=" ++ frontier ++ " AND anchor.item_kind=" ++ compaction_writer.itemKindSql("b") ++ "),0)))",
        "(SELECT coalesce(sum(c.byte_length),0) FROM model_call o @index(model_call_context_history) " ++
            "CROSS JOIN model_output_item tool_call ON tool_call.operation_id=o.operation_id AND tool_call.session_ref=o.session_ref AND tool_call.item_kind=3 " ++
            content_domain.Field.joinStored("c", "tool_call.rejection_content_id") ++ "WHERE o.session_ref=" ++ session ++ " AND o.admission_position>=" ++ result_admission ++ " " ++
            "AND " ++ store_schema.oneOf("o.resolution_code", &accepted_resolutions) ++ " AND tool_call.acceptance_position>" ++ later ++ ")",
        "((SELECT " ++ aggregate ++ " FROM action_operation a " ++ content_domain.Field.joinStored("c", "a.background_content_id") ++
            "WHERE a.session_ref=" ++ session ++ " AND a.background_position>" ++ later ++ ") + " ++
            "(SELECT " ++ aggregate ++ " FROM action_operation a " ++ content_domain.Field.joinStored("c", "a.resolution_content_id") ++
            "WHERE a.session_ref=" ++ session ++ " AND a.background_position IS NULL AND a.acceptance_position>" ++ later ++ "))",
        "(SELECT " ++ aggregate ++ " FROM admission m " ++ content_domain.Field.joinStored("c", "m.content_id") ++
            "WHERE m.session_ref=" ++ session ++ pending_prefix ++ " AND m.source_kind IS NOT NULL AND " ++ pending_rule ++ ")",
        "(SELECT coalesce(sum(c.byte_length),0) FROM admission m JOIN context_capture k ON k.admission_id=m.admission_id AND k.session_ref=m.session_ref " ++
            content_domain.Field.joinStored("c", "k.content_id") ++ "WHERE m.session_ref=" ++ session ++ pending_prefix ++ " AND " ++ pending_rule ++ ") + " ++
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
    return "base AS (SELECT candidate.operation_id,candidate.admission_position,candidate.history_floor,candidate.session_ref,candidate.settings_revision,candidate.import_ordinal FROM context_session context JOIN model_call candidate ON candidate.operation_id=" ++
        compaction_writer.newestBaseSql(session, boundary) ++ ")";
}

fn changedSinceBaseSql(comptime session: []const u8, comptime boundary: []const u8) []const u8 {
    return "NOT EXISTS(SELECT 1 FROM base " ++
        "WHERE NOT EXISTS(SELECT 1 FROM conversation_entry e WHERE e.session_ref=" ++ session ++ " " ++
        "AND e.entry_kind IN (1,2,4,5) AND e.session_position>base.admission_position AND e.session_position<" ++ boundary ++ ") " ++
        "AND NOT EXISTS(SELECT 1 FROM model_output_item item @index(model_output_history) " ++
        "CROSS JOIN model_call suffix ON suffix.operation_id=item.operation_id " ++
        "WHERE item.session_ref=" ++ session ++ " AND suffix.session_ref=" ++ session ++ " AND suffix.purpose=0 " ++
        "AND item.session_position>base.admission_position AND item.session_position<" ++ boundary ++ "))";
}

const base_columns_sql = "base.admission_position AS base_position," ++
    "base.history_floor AS base_floor," ++ replay_wire.operationBindingAsSql("base_revision", "base") ++ "," ++ compaction_writer.hostWroteSql("base") ++ " AS base_host";
const base_revision_join_sql = " LEFT JOIN session_revision base_revision ON base_revision.session_ref=base.session_ref AND base_revision.revision=base.settings_revision ";

pub const context_changed = rsql.Read(.{
    .loop_debt = true,
    .sql = "WITH context_session AS (SELECT ?1 AS session_ref,?2 AS boundary)," ++ baseCteSql("context.session_ref", "context.boundary") ++ ",since AS (SELECT " ++ changedSinceBaseSql("context.session_ref", "context.boundary") ++ " AS changed FROM context_session context) SELECT since.changed," ++ base_columns_sql ++
        "," ++ replay_wire.operationBindingSql("request_revision") ++ "," ++
        compaction_writer.hostCompactsSql("request_operation.session_ref", "request_operation.settings_revision") ++ " AS host_compacts" ++
        " FROM since LEFT JOIN base ON 1" ++ base_revision_join_sql ++
        " LEFT JOIN model_call request_operation ON request_operation.session_ref=?1 AND request_operation.admission_position=?2" ++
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
    return "SELECT 1 AS disagrees FROM turn active JOIN model_call current ON current.operation_id=active.operation_id " ++
        "WHERE " ++ scope ++ "active.outcome_at=0 AND " ++ continues_flag_sql ++ "<>" ++
        "(CASE WHEN " ++ continues_without_input_sql ++ " THEN 1 ELSE 0 END) LIMIT 1";
}

const Disagrees = struct { disagrees: u64 };

const disagreeing_continuation = rsql.Read(.{
    .loop_debt = true,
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

fn lastOrdinalSql(comptime session: []const u8) []const u8 {
    return "coalesce((SELECT max(e.entry_ordinal) FROM conversation_entry e WHERE e.session_ref=" ++ session ++ "),0)";
}

fn factsColumnsSql(comptime session: []const u8) []const u8 {
    return "s.revision,s.provider,(SELECT r.codec FROM session_revision r WHERE r.session_ref=s.session_ref AND r.revision=s.revision) AS codec,s.model,s.compaction_trigger,s.output_reservation," ++ configuration_domain.reasoningEffortOverrideSql("s") ++ " AS reasoning_effort," ++
        configuration_domain.previousReasoningEffortSql("s") ++ " AS previous_reasoning_effort," ++
        compaction_writer.hostCompactsSql("s.session_ref", "s.revision") ++ " AS host_compacts," ++
        "s.tool_set_id,s.loaded_tool_set_id,offer_lane.app_tool_set_id AS app_tool_set_id," ++ tool_offer.stale_sql ++ " AS offer_stale," ++
        "latest.turn_id AS latest_turn,latest.outcome_code IS NULL AS latest_active,latest.first_admission_id AS latest_first," ++
        "current.operation_id AS latest_operation,current.purpose AS latest_compaction,current.resolution_code AS latest_resolution," ++ replay_wire.operationBindingAsSql("latest_revision", "latest") ++ "," ++
        compaction_writer.hostWroteSql("current") ++ " AS latest_host," ++
        operation_effort.choiceRevisionSql("s") ++ " AS effort_source_revision," ++
        session_facts.instructionsBytesSql("r.session_ref=" ++ session ++ " AND r.revision=1") ++ " AS baseline_instructions_bytes," ++
        "s_state.history_entry_bytes,s_state.history_entry_parts,s_state.history_item_bytes,s_state.history_result_bytes,s_state.history_result_parts," ++
        "s_state.effort_binding,s_state.effort_revision,s_state.effort_first,s_state.effort_last,s_state.effort_override," ++
        "catalog.slot IS NOT NULL AS catalog_known,catalog_fact.context_window AS catalog_context_window,catalog_fact.output_limit AS catalog_output_limit";
}

fn factsJoinsSql(comptime session: []const u8) []const u8 {
    return tool_offer.lane_join_sql ++ "LEFT JOIN turn latest ON latest.turn_id=(SELECT t.turn_id FROM turn t @index(turn_session_latest) " ++
        "WHERE t.session_ref=" ++ session ++ " ORDER BY t.turn_id DESC LIMIT 1) " ++
        "LEFT JOIN model_call current ON current.operation_id=latest.operation_id " ++
        "LEFT JOIN session_revision latest_revision ON latest_revision.session_ref=current.session_ref AND latest_revision.revision=current.settings_revision " ++
        "LEFT JOIN store catalog ON catalog.slot=1 AND catalog.catalog_generation IS NOT NULL " ++
        "LEFT JOIN model_fact catalog_fact ON catalog_fact.generation=catalog.catalog_generation AND catalog_fact.model_id=s.model";
}

fn contextCtesSql(comptime scope: []const u8) []const u8 {
    const session = "context.session_ref";
    const boundary = "context.boundary";
    return "context_session AS (" ++ scope ++ ")," ++ baseCteSql(session, boundary) ++ ",since AS (SELECT " ++ changedSinceBaseSql(session, boundary) ++ " AS changed FROM context_session context),latest_usage AS (" ++ latestUsageSql("(SELECT session_ref FROM context_session)", .{ .provider = "(SELECT provider FROM context_session)", .codec = "(SELECT codec FROM context_session)", .model = "(SELECT model FROM context_session)" }) ++ ")," ++
        "measured AS (SELECT since.changed," ++ base_columns_sql ++
        ",saved.uncached,saved.cache_read,saved.cache_write,saved.output,saved.usage_position,saved.result_admission,saved.usage_floor," ++
        "usage_base.admission_position AS usage_base_position," ++
        "usage_base.history_floor AS usage_base_floor," ++ replay_wire.operationBindingAsSql("usage_revision", "usage_base") ++ "," ++ compaction_writer.hostWroteSql("usage_base") ++ " AS usage_base_host " ++
        "FROM context_session context CROSS JOIN since LEFT JOIN base ON 1" ++ base_revision_join_sql ++
        "LEFT JOIN latest_usage saved ON 1 LEFT JOIN model_call usage_base ON usage_base.operation_id=" ++
        compaction_writer.newestBaseSql(session, "saved.result_admission") ++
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

pub const StoredContext = struct {
    usage: ?Usage = null,
    base: ?Base = null,

    pub const max_bytes = store_schema.session_context_max_bytes;
    pub const Text = Bounded(max_bytes);
    const Model = Bounded(model_capability.max_model_bytes);

    pub const Binding = struct {
        provider: connection.Name,
        codec: provider_name.Codec,
        model: Model,

        fn of(self: *const Binding) replay_binding.Binding {
            return replay_wire.bindingOf(replay_wire.wireOf(self.provider, self.codec), self.model.slice());
        }
    };

    pub const Base = struct { position: u64, floor: u64, binding: Binding, host: bool };

    pub const Usage = struct {
        counts: ?output_format.Usage,
        position: u64,
        result: u64,
        floor: u64,
        binding: Binding,
        base: ?Base,
        totals: ?history_totals.Totals = null,
    };

    const Stored = struct {
        usage: ?struct {
            uncached: ?u64 = null,
            cache_read: ?u64 = null,
            cache_write: ?u64 = null,
            output: ?u64 = null,
            position: u64,
            result: u64,
            floor: u64,
            provider: []const u8,
            codec: []const u8,
            model: []const u8,
            base: ?StoredBase = null,
            totals: ?[5]u64 = null,
        } = null,
        base: ?StoredBase = null,
    };

    const StoredBase = struct { position: u64, floor: u64, provider: []const u8, codec: []const u8, model: []const u8, host: u1 };

    pub fn encode(self: *const StoredContext) Text {
        var out: Text = .{};
        var writer: std.Io.Writer = .fixed(&out.bytes);
        self.write(&writer) catch unreachable;
        out.len = writer.end;
        return out;
    }

    fn write(self: *const StoredContext, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("{");
        if (self.usage) |usage| {
            try w.writeAll("\"usage\":{");
            if (usage.counts) |counts| try w.print("\"uncached\":{d},\"cache_read\":{d},\"cache_write\":{d},\"output\":{d},", .{ counts.uncached, counts.cache_read, counts.cache_write, counts.output });
            try w.print("\"position\":{d},\"result\":{d},\"floor\":{d},", .{ usage.position, usage.result, usage.floor });
            try writeBinding(w, &usage.binding);
            if (usage.base) |*base| {
                try w.writeAll(",\"base\":");
                try writeBase(w, base);
            }
            if (usage.totals) |t| try w.print(",\"totals\":[{d},{d},{d},{d},{d}]", .{ t.entry, t.entry_parts, t.item, t.result, t.result_parts });
            try w.writeAll("}");
        }
        if (self.base) |*base| {
            if (self.usage != null) try w.writeAll(",");
            try w.writeAll("\"base\":");
            try writeBase(w, base);
        }
        try w.writeAll("}");
    }

    fn writeBase(w: *std.Io.Writer, base: *const Base) std.Io.Writer.Error!void {
        try w.print("{{\"position\":{d},\"floor\":{d},\"host\":{d},", .{ base.position, base.floor, @intFromBool(base.host) });
        try writeBinding(w, &base.binding);
        try w.writeAll("}");
    }

    fn writeBinding(w: *std.Io.Writer, binding: *const Binding) std.Io.Writer.Error!void {
        try w.print("\"provider\":\"{s}\",\"codec\":\"{s}\",\"model\":", .{ binding.provider.slice(), @tagName(binding.codec) });
        try std.json.Stringify.encodeJsonString(binding.model.slice(), .{}, w);
    }

    pub fn decode(text: ?[]const u8) error{CorruptStore}!StoredContext {
        const value = text orelse return .{};
        if (value.len == 0) return .{};
        var scratch: [4 * max_bytes]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
        const stored = std.json.parseFromSliceLeaky(Stored, fixed.allocator(), value, .{}) catch return error.CorruptStore;
        var context: StoredContext = .{};
        if (stored.base) |*base| context.base = try baseOf(base);
        if (stored.usage) |*usage| context.usage = .{
            .counts = if (usage.uncached) |uncached| .{
                .uncached = uncached,
                .cache_read = usage.cache_read orelse return error.CorruptStore,
                .cache_write = usage.cache_write orelse return error.CorruptStore,
                .output = usage.output orelse return error.CorruptStore,
            } else null,
            .position = usage.position,
            .result = usage.result,
            .floor = usage.floor,
            .binding = try bindingOf(usage.provider, usage.codec, usage.model),
            .base = if (usage.base) |*base| try baseOf(base) else null,
            .totals = if (usage.totals) |t| .{ .entry = t[0], .entry_parts = t[1], .item = t[2], .result = t[3], .result_parts = t[4] } else null,
        };
        return context;
    }

    fn baseOf(base: *const StoredBase) error{CorruptStore}!Base {
        return .{ .position = base.position, .floor = base.floor, .binding = try bindingOf(base.provider, base.codec, base.model), .host = base.host == 1 };
    }

    fn bindingOf(provider: []const u8, codec: []const u8, model: []const u8) error{CorruptStore}!Binding {
        return .{
            .provider = connection.Name.parse(provider) orelse return error.CorruptStore,
            .codec = std.meta.stringToEnum(provider_name.Codec, codec) orelse return error.CorruptStore,
            .model = Model.from(model) catch return error.CorruptStore,
        };
    }

    pub fn row(self: *const StoredContext, changed: bool, request: replay_binding.Binding) ContextRow {
        var out: ContextRow = .{
            .model = null,
            .changed = changed,
            .base_position = null,
            .base_floor = null,
            .base_provider = null,
            .base_codec = null,
            .base_model = null,
            .base_host = false,
            .uncached = null,
            .cache_read = null,
            .cache_write = null,
            .output = null,
            .usage_position = null,
            .result_admission = null,
            .usage_floor = null,
            .usage_base_position = null,
            .usage_base_floor = null,
            .usage_base_provider = null,
            .usage_base_codec = null,
            .usage_base_model = null,
            .usage_base_host = false,
        };
        if (self.base) |*base| {
            out.base_position = .of(base.position);
            out.base_floor = positive(base.floor);
            out.base_provider = base.binding.provider;
            out.base_codec = base.binding.codec;
            out.base_model = base.binding.model;
            out.base_host = base.host;
        }
        const usage = if (self.usage) |*usage| usage else return out;
        if (!usage.binding.of().eql(request)) return out;
        if (usage.counts) |counts| {
            out.uncached = counts.uncached;
            out.cache_read = counts.cache_read;
            out.cache_write = counts.cache_write;
            out.output = counts.output;
        }
        out.usage_position = .of(usage.position);
        out.result_admission = .of(usage.result);
        out.usage_floor = positive(usage.floor);
        if (usage.base) |*base| {
            out.usage_base_position = .of(base.position);
            out.usage_base_floor = positive(base.floor);
            out.usage_base_provider = base.binding.provider;
            out.usage_base_codec = base.binding.codec;
            out.usage_base_model = base.binding.model;
            out.usage_base_host = base.host;
        }
        return out;
    }

    fn positive(value: u64) ?rsql.Positive {
        return if (value == 0) null else .of(value);
    }
};

const StoredRow = struct { context: ?StoredContext.Text, changed: bool };

const admission_context = rsql.Read(.{
    .sql = "SELECT state.context," ++ session_facts.changedSinceStoredBaseSql("state.session_ref", "state.context_base_position") ++ " AS changed FROM session_state state " ++
        "WHERE state.session_ref=?1 AND EXISTS(SELECT 1 FROM turn latest @index(turn_session_latest) WHERE latest.session_ref=?1)",
    .Args = struct { session: []const u8 },
    .Row = StoredRow,
    .cardinality = .optional,
});

const context_oracle = rsql.Read(.{
    .sql = "WITH " ++ contextCtesSql("SELECT ?1 AS session_ref,?2 AS boundary,?3 AS provider,?4 AS model,?5 AS codec") ++ " SELECT ?4 AS model," ++ context_columns_sql ++ " FROM measured",
    .Args = struct { session: []const u8, boundary: u64, provider: connection.Name, model: []const u8, codec: provider_name.Codec },
    .Row = ContextRow,
    .cardinality = .one,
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
    effort_source_revision: rsql.Positive,
    baseline_instructions_bytes: u64,
    history_entry_bytes: u64,
    history_entry_parts: u64,
    history_item_bytes: u64,
    history_result_bytes: u64,
    history_result_parts: u64,
    effort_binding: ?u64,
    effort_revision: u64,
    effort_first: ?model_capability.ReasoningEffort,
    effort_last: ?model_capability.ReasoningEffort,
    effort_override: ?model_capability.ReasoningEffort,
    catalog_known: bool,
    catalog_context_window: ?u64,
    catalog_output_limit: ?u32,
    context: ?StoredContext.Text,
    waiting_id: ?rsql.Positive,
    waiting_last: ?rsql.Positive,
    waiting_count: u64,
    first_retry: ?rsql.Positive,
    waiting_second: ?rsql.Positive,
};

const no_range_sql = " AS waiting_id,NULL AS waiting_last,0 AS waiting_count,NULL AS first_retry,NULL AS waiting_second";

fn selectedContextSql(comptime with: []const u8, comptime scope: []const u8, comptime waiting: []const u8) []const u8 {
    return "WITH " ++ with ++ "context_session AS (" ++ scope ++ ")" ++
        " SELECT " ++ rsql.session_head_columns ++ "," ++ factsColumnsSql("context.session_ref") ++ "," ++
        "s_state.context," ++ waiting ++
        " FROM context_session context JOIN session s ON s.session_ref=context.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref" ++ factsJoinsSql("context.session_ref");
}

fn SelectedContext(comptime candidate_sql: []const u8) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = selectedContextSql("admission_selection AS (" ++ candidate_sql ++ "),", "SELECT s.session_ref FROM session s JOIN admission_selection chosen ON chosen.session_ref=s.session_ref", "NULL" ++ no_range_sql),
        .Args = struct {},
        .Row = SelectedRow,
        .cardinality = .optional,
    });
}
const selected_context = SelectedContext(runnableCandidateSql(runnable_eligibility_sql, ""));
pub const selected_context_sql = selected_context.sql;
const open_turn_context = SelectedContext(runnableCandidateSql(open_turn_eligibility_sql, ""));
const tool_continuation_context = SelectedContext(tool_continuation_selection.made_from.sql);

fn PickedContext(comptime scope: []const u8, comptime waiting: []const u8) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = selectedContextSql("", scope, waiting),
        .Args = PickedSession,
        .Row = SelectedRow,
        .cardinality = .optional,
    });
}

const picked_continuation = PickedContext("SELECT s.session_ref FROM session s WHERE s.session_ref=?1", "CASE WHEN s_state.queue_first IS NOT NULL THEN " ++ session_facts.first_waiting_sql ++ " END" ++ no_range_sql);
const picked_context = PickedContext(session_facts.waiting_range_sql, "context.waiting_id,context.waiting_last,context.waiting_count,context.first_retry," ++
    "CASE WHEN context.first_retry=context.waiting_id THEN (SELECT min(m.admission_id) FROM admission m @index(admission_session_order) " ++
    "WHERE m.session_ref=context.session_ref AND m.turn_id IS NULL AND m.admission_id>context.waiting_id) END AS waiting_second");

fn queuePicked(reader: anytype, kind: ModelAdmissionKind, session: *const change_ring.Id, facts: *SelectedRow, found: *store_access.Found) void {
    switch (kind) {
        .tool_continuation => reader.readInto(picked_continuation, .{ .session = session }, facts, found),
        .message, .open_turn_message => reader.readInto(picked_context, .{ .session = session }, facts, found),
    }
}

const report_batch = "WITH batch AS (SELECT " ++ batch_end ++ " AS cutoff FROM admission m @index(admission_session_order) " ++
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
    .loop_debt = true,
    .sql = report_batch ++ "SELECT coalesce(max(m.admission_id),0) AS cutoff FROM admission m @index(admission_session_order) WHERE m.session_ref=?1 AND m.turn_id IS NULL AND m.admission_id<=" ++ report_cutoff,
    .Args = struct { session: []const u8 },
    .Row = struct { cutoff: u64 },
    .cardinality = .one,
});

const PressurePart = struct {
    position: u64,
    c_ref: ?rsql.Positive,
    c_length: ?u64,
    c_digest: ?[32]u8,
    c_private: ?bool,
    c_form: ?u8,
    eligible: bool,

    fn weighed(part: *const PressurePart) error{CorruptStore}!?content_domain.Field.Present {
        if (!part.eligible) return null;
        const field = try content_domain.Field.maybe(part, "c") orelse return error.CorruptStore;
        const found = switch (field) {
            .present => |found| found,
            .unavailable => return null,
        };
        if (found.metadata.form == 0) return null;
        return found;
    }
};
const pressure_pending = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT m.admission_id AS position," ++ content_domain.Field.columns("c", "m.content_id") ++ ",(" ++ runnable_eligibility_sql ++ ") AS eligible " ++
        "FROM admission m @index(admission_session_order) " ++ content_domain.Field.join("c", "m.content_id") ++
        "WHERE m.session_ref=?1 AND m.turn_id IS NULL AND m.admission_id>?2 AND m.admission_id<=?3 AND m.source_kind IS NOT NULL ORDER BY m.admission_id LIMIT 16",
    .Args = struct { session: []const u8, after: u64, cutoff: u64 },
    .Row = PressurePart,
    .cardinality = .{ .at_most = 16 },
});
const pressure_history = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT e.session_position AS position," ++ content_domain.Field.columns("c", "e.content_id") ++ ",(e.entry_kind=1 AND e.source_admission_id<=?3) AS eligible " ++
        "FROM conversation_entry e " ++ content_domain.Field.join("c", "e.content_id") ++
        "WHERE e.session_ref=?1 AND e.session_position>?2 AND e.session_position<?4 AND e.entry_kind IN (1,2,3,4,5) ORDER BY e.session_position LIMIT 16",
    .Args = struct { session: []const u8, after: u64, cutoff: u64, boundary: u64 },
    .Row = PressurePart,
    .cardinality = .{ .at_most = 16 },
});

const pressure_results = rsql.Read(.{
    .loop_debt = true,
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
            const found = try row.weighed() orelse {
                self.finishRow(row.position);
                return self.ready;
            };
            if (self.cursor == null) {
                const value = try found.value();
                const mapped = try @import("../../os/pages.zig").Mapped(content_parts.Cursor).map();
                mapped.value.init(value);
                mapped.value.weight.rule = self.rule;
                self.cursor = mapped;
            }
            const cursor = self.cursor.?.value;
            switch (try cursor.step(a)) {
                .raw, .certified => {},
                .rows => try store_access.runAs(a, error.CorruptStore),
                .part, .done => unreachable,
            }
            if (cursor.certified) {
                self.total.manifest_bytes +|= found.metadata.byte_length;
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
    rescan: bool = false,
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
        self.rescan = false;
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

pub const Pressure = turn_policy.Pressure;

const within_pressure = rsql.Write(.{
    .loop_debt = true,
    .sql = "UPDATE session_state SET state_version=state_version WHERE session_ref=@session(?1) AND " ++
        uncoveredBytesUsingSql("@session(?1)", "?2", "?3", "?4", "?6", null, "?7", "?5") ++ "<?5",
    .Args = struct { session: rsql.SessionHead, covered: u64, frontier: u64, results: u64, limit: u64, cutoff: u64, first: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CompactionDue } },
});

const parts_corrected_history_sql = "(" ++ historyBytesSql("@session(?1)", "?2", "coalesce(sum(c.byte_length),0)") ++ "-?6+?7)";

const within_compound_pressure = rsql.Write(.{
    .loop_debt = true,
    .sql = "UPDATE session_state SET state_version=state_version WHERE session_ref=@session(?1) AND " ++
        uncoveredBytesUsingSql("@session(?1)", "?2", "?3", "?4", "?8", parts_corrected_history_sql, "?9", null) ++ "<?5",
    .Args = struct { session: rsql.SessionHead, covered: u64, frontier: u64, results: u64, limit: u64, manifest_bytes: u64, text_bytes: u64, cutoff: u64, first: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CompactionDue } },
});

const pressure_oracle = rsql.Write(.{
    .sql = "UPDATE session_state SET state_version=state_version WHERE session_ref=@session(?1) AND EXISTS(SELECT 1 FROM session touched_oracle WHERE touched_oracle.session_ref=@session(?1)) AND @same(" ++
        uncoveredBytesUsingSql("@session(?1)", "?2", "?3", "?4", "?6", null, "?7", "plain") ++ ",?5)",
    .Args = struct { session: rsql.SessionHead, covered: u64, frontier: u64, results: u64, uncovered: ?u64, cutoff: u64, first: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const PressureGuard = union(enum) {
    plain: within_pressure.Args,
    parts: within_compound_pressure.Args,
    decided: struct { args: within_pressure.Args, uncovered: ?u64 },
};

fn historyTotals(facts: *const SelectedRow) history_totals.Totals {
    return .{
        .entry = facts.history_entry_bytes,
        .entry_parts = facts.history_entry_parts,
        .item = facts.history_item_bytes,
        .result = facts.history_result_bytes,
        .result_parts = facts.history_result_parts,
    };
}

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
    .loop_debt = true,
    .sql = "UPDATE admission SET turn_id=?1 WHERE session_ref=@session(?2) AND admission_id<=?3 AND " ++ rules.render(queuedInput("admission")),
    .Args = struct { turn_id: u64, session: rsql.SessionHead, cutoff: u64 },
    .expect = .{ .counted = .{ .otherwise = error.SelectionChanged } },
});

const entry_columns = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_kind," ++
    "source_revision,source_operation_id,content_id,recorded_at) ";

fn selectedBefore(comptime ahead: []const u8) rules.Expr {
    return rules.of("prior.session_ref={ahead}.session_ref AND prior.turn_id=?2 AND prior.admission_id>=?4 AND prior.admission_id<{ahead}.admission_id", .{ .ahead = ahead });
}

const project_messages = rsql.Write(.{
    .loop_debt = true,
    .sql = entry_columns ++ "SELECT m.session_ref," ++ lastOrdinalSql("@session(?1)") ++ "+row_number() OVER (ORDER BY m.admission_id)+" ++ prior_skills_sql ++ "," ++
        "?3+row_number() OVER (ORDER BY m.admission_id)-1+" ++ prior_skills_sql ++ ",1,?2,m.admission_id,m.source_kind,NULL,NULL,m.content_id,@now " ++
        "FROM admission m WHERE m.session_ref=@session(?1) AND m.turn_id=?2 AND m.admission_id>=?4 AND m.source_kind IS NOT NULL ORDER BY m.admission_id",
    .Args = struct { session: rsql.SessionHead, turn_id: u64, position_base: u64, first_admission: u64 },
    .expect = .{ .counted = .{ .otherwise = error.ProjectionFailed } },
});
const prior_skills_sql = "(SELECT count(*) FROM admission prior JOIN context_capture k ON k.admission_id=prior.admission_id AND k.session_ref=prior.session_ref WHERE " ++ rules.render(selectedBefore("m")) ++ ")";

const project_skills = rsql.Write(.{
    .loop_debt = true,
    .sql = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_skill_admission_id,source_skill_position,content_id,recorded_at) " ++
        "SELECT owner.session_ref,owner.entry_ordinal+k.position,owner.session_position+k.position,4,?2,k.admission_id,k.position,k.content_id,@now " ++
        "FROM admission m JOIN conversation_entry owner ON owner.session_ref=m.session_ref AND owner.source_admission_id=m.admission_id JOIN context_capture k ON k.admission_id=m.admission_id AND k.session_ref=m.session_ref " ++
        "WHERE m.session_ref=@session(?1) AND m.turn_id=?2 AND m.admission_id>=?3 ORDER BY m.admission_id,k.position",
    .Args = struct { session: rsql.SessionHead, turn_id: u64, first_admission: u64 },
    .expect = .{ .counted = .{ .otherwise = error.ProjectionFailed } },
});

const project_agents_md = agents_md_domain.project(lastOrdinalSql("@session(?1)"));

const project_instructions = rsql.Write(.{
    .loop_debt = true,
    .sql = entry_columns ++ "SELECT r.session_ref," ++ lastOrdinalSql("@session(?1)") ++ "+row_number() OVER (ORDER BY r.revision)," ++
        "?3+row_number() OVER (ORDER BY r.revision)-1,2,?2,NULL,NULL,r.revision,NULL,r.instructions_content_id,@now " ++
        "FROM session_revision r WHERE " ++ session_facts.pendingInstructionsSql("@session(?1)", "?4") ++ " ORDER BY r.revision",
    .Args = struct { session: rsql.SessionHead, turn_id: u64, position_base: u64, revision: u64 },
    .expect = .{ .counted = .{ .otherwise = error.InstructionSelectionFailed } },
});

const inserted_effort = operation_effort.Derived("selected_revision", "?6", "?11", "?10");

const prior_on_binding = "FROM model_call first JOIN session_revision first_revision ON first_revision.session_ref=first.session_ref AND first_revision.revision=first.settings_revision " ++
    "WHERE first.session_ref=selected_revision.session_ref AND " ++ replay_wire.sameBindingSql(replay_wire.revisionSide("first_revision"), replay_wire.revisionSide("selected_revision"));

const insert_operation = rsql.Write(.{
    .loop_debt = true,
    .sql = "INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff," ++
        "admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,history_floor,history_level,history_dropped,attempt_ordinal,retry_due_at_ms,attempt_at,tool_set_id,context_window,output_limit,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override,import_ordinal,starting_effort) " ++
        "SELECT ?1,?2,selected_revision.session_ref,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,1,0,@now,?17," ++
        model_facts_domain.contextWindowSql("?14", "?15", "?16") ++ "," ++ model_facts_domain.outputLimitSql("?14", "?18", "?19") ++ "," ++
        inserted_effort.source_revision ++ "," ++ inserted_effort.previous ++ "," ++ inserted_effort.update ++ "," ++ inserted_effort.override ++ ",?20," ++
        "CASE WHEN EXISTS(SELECT 1 " ++ prior_on_binding ++ ") THEN (SELECT first.reasoning_effort " ++ prior_on_binding ++ " ORDER BY first.admission_position LIMIT 1) ELSE ?10 END " ++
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
        import_ordinal: ?u64,
    },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const reseed_effort = rsql.Write(.{
    .loop_debt = true,
    .sql = "UPDATE session_state SET effort_binding=?3,effort_revision=coalesce((SELECT inserted.effort_source_revision FROM model_call inserted WHERE inserted.operation_id=?2 AND inserted.session_ref=@session(?1)),0)," ++
        "effort_last=(SELECT inserted.reasoning_effort FROM model_call inserted WHERE inserted.operation_id=?2 AND inserted.session_ref=@session(?1))," ++
        "effort_override=" ++ operation_effort.sourceOverrideSql("session_state.session_ref", "(SELECT inserted.effort_source_revision FROM model_call inserted WHERE inserted.operation_id=?2 AND inserted.session_ref=@session(?1))") ++ "," ++
        "effort_first=(SELECT inserted.starting_effort FROM model_call inserted WHERE inserted.operation_id=?2 AND inserted.session_ref=@session(?1)) " ++
        "WHERE session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead, operation_id: u64, binding: ?u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const insert_known_operation = rsql.Write(.{
    .sql = "INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff," ++
        "admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,history_floor,history_level,history_dropped,attempt_ordinal,retry_due_at_ms,attempt_at,tool_set_id,context_window,output_limit,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override,import_ordinal,starting_effort) " ++
        "VALUES(?1,?2,@session(?3),?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,1,0,@now,?14,?15,?16,?17,?18,?19,?20,?21,?22)",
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
        tool_set_id: u64,
        context_window: u64,
        output_limit: u32,
        effort_source_revision: u64,
        previous_reasoning_effort: ?model_capability.ReasoningEffort,
        effort_update: bool,
        previous_effort_override: ?model_capability.ReasoningEffort,
        import_ordinal: ?u64,
        starting_effort: ?model_capability.ReasoningEffort,
    },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const imported_opening = rsql.Read(.{
    .sql = "SELECT " ++ rsql.session_head_columns ++ ",s.revision,s.model," ++
        "(SELECT r.codec FROM session_revision r WHERE r.session_ref=s.session_ref AND r.revision=s.revision) AS codec,s.compaction_trigger,s.output_reservation," ++
        compaction_writer.hostCompactsSql("s.session_ref", "s.revision") ++ " AS host_compacts," ++
        "(SELECT count(*) FROM session_revision r WHERE " ++ session_facts.pendingInstructionsSql("s.session_ref", "s.revision") ++ ") AS instructions," ++
        agents_md_domain.pendingCountSql("s.session_ref") ++ " AS agents_md," ++
        "(SELECT min(m.admission_id) FROM admission m WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") AS first_queued," ++
        "(SELECT max(m.admission_id) FROM admission m WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") AS last_queued," ++
        "(SELECT count(*) FROM admission m WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") AS queued," ++
        "(SELECT max(m.admission_id) FROM admission m @index(admission_session_id) WHERE m.session_ref=s.session_ref) AS last_admission," ++
        "(SELECT count(*) FROM admission m JOIN context_capture k ON k.admission_id=m.admission_id AND k.session_ref=m.session_ref WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") AS skills," ++
        "(SELECT coalesce(sum(CASE WHEN m.source_kind IS NOT NULL THEN message.byte_length END),0) FROM admission m " ++ content_domain.Field.join("message", "m.content_id") ++
        "WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") AS message_bytes," ++
        "(SELECT count(*) FROM admission m " ++ content_domain.Field.join("message", "m.content_id") ++
        "WHERE m.session_ref=s.session_ref AND m.source_kind IS NOT NULL AND message.form<>0 AND " ++ queued_input_sql ++ ") AS message_parts," ++
        "(SELECT coalesce(sum(skill.byte_length),0) FROM admission m JOIN context_capture k ON k.admission_id=m.admission_id AND k.session_ref=m.session_ref " ++
        content_domain.Field.join("skill", "k.content_id") ++ "WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") AS skill_bytes," ++
        session_facts.instructionsBytesSql(session_facts.unappliedInstructionsSql("s.session_ref")) ++ " AS instructions_bytes," ++
        agents_md_domain.pendingBytesSql("s.session_ref") ++ " AS agents_md_bytes," ++
        "active.turn_id AS open_turn,active.first_admission_id AS open_first,active.input_cutoff AS open_cutoff," ++
        "coalesce((SELECT CASE WHEN EXISTS(SELECT 1 FROM admission m WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") " ++
        "THEN (CASE WHEN " ++ continues_with_input_sql ++ " THEN 1 ELSE 0 END) " ++
        "WHEN " ++ continues_sql ++ " THEN 1 ELSE 0 END " ++
        "FROM model_call current WHERE current.operation_id=active.operation_id AND current.session_ref=active.session_ref),0) AS open_continues," ++
        "EXISTS(SELECT 1 FROM tool_set offered WHERE offered.tool_set_id=?2) AND NOT EXISTS(SELECT 1 FROM tool_set_member member " ++
        "JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE member.tool_set_id=?2 AND tool.owner<>'imported') AS imported_tools," ++
        "pending.operation_id AS unresolved,pending.turn_id AS unresolved_turn,pending.attempt_ordinal AS unresolved_attempt " ++
        "FROM session s JOIN session_state s_state ON s_state.session_ref=s.session_ref LEFT JOIN turn active ON active.session_ref=s.session_ref AND active.outcome_at=0 " ++
        "LEFT JOIN model_call pending ON pending.resolved_at=0 AND pending.session_ref=s.session_ref WHERE s.session_ref=?1",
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
        last_admission: ?rsql.Positive,
        skills: u64,
        message_bytes: u64,
        message_parts: u64,
        skill_bytes: u64,
        instructions_bytes: u64,
        agents_md_bytes: u64,
        open_turn: ?rsql.Positive,
        open_first: ?rsql.Positive,
        open_cutoff: ?rsql.Positive,
        open_continues: bool,
        imported_tools: bool,
        unresolved: ?rsql.Positive,
        unresolved_turn: ?rsql.Positive,
        unresolved_attempt: ?rsql.Positive,
    },
    .cardinality = .optional,
});

pub const ImportedPurpose = union(enum) { assistant, head: Head };

pub const Head = struct {
    covered: u64 = 0,
    cutoff: ?u64 = null,
    next: ?u64 = null,
    skills: u64 = 0,
    weight: admission_rule.Weight = .{},
    floor: ?u64,
};

const ImportedWindow = struct { first: u64, cutoff: u64, next: ?u64, bound: u64 };

pub fn queueImportedOpen(r: anytype, facts: *const imported_opening.Row, tool_set_id: u64, import_ordinal: u64, purpose: ImportedPurpose) !?Opened {
    if (facts.open_turn != null and !facts.open_continues) return null;
    const window: ImportedWindow = switch (purpose) {
        .assistant => .{
            .first = if (facts.open_turn != null) (facts.first_queued orelse facts.open_first.?).get() else (facts.first_queued orelse return null).get(),
            .cutoff = if (facts.last_queued) |last| last.get() else (facts.open_cutoff orelse return error.CorruptStore).get(),
            .next = null,
            .bound = facts.queued,
        },
        .head => |head| if (head.cutoff) |cutoff| .{
            .first = (facts.first_queued orelse return error.CorruptStore).get(),
            .cutoff = cutoff,
            .next = head.next,
            .bound = head.covered,
        } else if (facts.open_turn != null) .{
            .first = (facts.open_first orelse return error.CorruptStore).get(),
            .cutoff = (facts.open_cutoff orelse return error.CorruptStore).get(),
            .next = null,
            .bound = 0,
        } else window: {
            const newest = (facts.last_admission orelse return null).get();
            break :window .{ .first = newest, .cutoff = newest, .next = null, .bound = 0 };
        },
    };
    const binds = purpose == .assistant;
    const model = facts.model.slice();
    const policy = model_capability.compactionPolicy(model, configuration_domain.compactsWith(facts.codec, facts.host_compacts), if (facts.compaction_trigger) |trigger| trigger.get() else null, facts.output_reservation);
    return try queueOpen(r, &.{
        .session = facts.session,
        .pending = if (binds) .{
            .instructions = facts.instructions,
            .instructions_bytes = facts.instructions_bytes,
            .agents_md = facts.agents_md,
            .agents_md_bytes = facts.agents_md_bytes,
        } else .{},
        .turn = if (facts.open_turn) |turn| turn.get() else null,
        .first_admission = window.first,
        .cutoff = window.cutoff,
        .next = window.next,
        .bound = window.bound,
        .project = true,
        .skills = switch (purpose) {
            .assistant => facts.skills,
            .head => |head| head.skills,
        },
        .weight = switch (purpose) {
            .assistant => .{ .bytes = facts.message_bytes, .parts = facts.message_parts, .skill_bytes = facts.skill_bytes },
            .head => |head| head.weight,
        },
        .operation = .{
            .revision = facts.revision.get(),
            .compaction = purpose == .head,
            .compaction_trigger = policy.compaction_trigger,
            .output_reservation = policy.output_reservation,
            .reasoning_effort = null,
            .history_floor = switch (purpose) {
                .assistant => null,
                .head => |head| head.floor,
            },
            .history_level = null,
            .history_dropped = null,
            .model = model,
            .shipped_context_window = model_capability.contextWindow(model_catalog.shipped, model),
            .tool_set_id = tool_set_id,
            .shipped_output_limit = model_capability.outputLimit(model_catalog.shipped, model),
            .import_ordinal = import_ordinal,
            .effort = .{ .derive = null },
            .limits = null,
        },
    });
}

pub const Opening = struct {
    session: rsql.SessionHead,
    pending: Pending,
    turn: ?u64,
    retry_start: bool = false,
    first_admission: u64,
    cutoff: u64,
    next: ?u64,
    bound: u64,
    project: bool,
    skills: u64,
    weight: admission_rule.Weight,
    operation: OperationValues,
};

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
    import_ordinal: ?u64,
    effort: effort_facts.Plan,
    limits: ?Limits,
};

pub const Limits = struct { context_window: u64, output_limit: u32 };

fn effortPlan(facts: *const SelectedRow) effort_facts.Plan {
    const known: ?effort_facts.Known = if (facts.effort_binding) |binding| .{
        .binding = binding,
        .revision = facts.effort_revision,
        .first = facts.effort_first,
        .last = facts.effort_last,
        .override = facts.effort_override,
    } else null;
    return effort_facts.plan(known, .{
        .binding = effort_facts.binding(facts.provider.slice(), @tagName(codecs.dialect(facts.codec)), facts.model.slice()),
        .revision = facts.effort_source_revision.get(),
        .effort = configuration_domain.effectiveReasoningEffort(facts),
        .override = facts.reasoning_effort,
        .reports_update = facts.codec == .@"openai-responses/2",
    });
}

pub const Opened = struct { binding: AttemptBinding, position: u64 };

pub fn queueOpen(r: anytype, opening: *const Opening) !Opened {
    const session = opening.session;
    const turn_id = opening.turn orelse try r.identity(.turn_id);
    const operation_id = try r.identity(.operation_id);
    const positions = try r.positions(session);
    if (opening.turn == null) {
        r.write(insert_turn, .{ .turn_id = turn_id, .session = session, .first_admission = opening.first_admission, .cutoff = opening.cutoff, .operation_id = operation_id });
        positions.event(.{ .turn_opened = .{ .turn = turn_id, .first_admission = opening.first_admission, .input_cutoff = opening.cutoff, .operation = operation_id, .retry_start = opening.retry_start } });
    } else {
        r.write(continue_turn, .{ .turn_id = turn_id, .cutoff = opening.cutoff, .operation_id = operation_id, .session = session });
        positions.event(.{ .turn_continued = .{ .input_cutoff = opening.cutoff, .operation = operation_id } });
    }
    if (opening.pending.agents_md != 0) {
        r.writeCount(project_agents_md, .{
            .session = session,
            .turn_id = turn_id,
            .position_base = try positions.take(opening.pending.agents_md),
        }, opening.pending.agents_md);
        positions.added(.{ .entry = .{ .bytes = opening.pending.agents_md_bytes } });
    }
    if (opening.bound != 0) {
        r.writeCount(bind_admissions, .{ .turn_id = turn_id, .session = session, .cutoff = opening.cutoff }, opening.bound);
        positions.event(.{ .inputs_taken = .{ .through = opening.cutoff, .next = opening.next, .skills = opening.skills, .weight = opening.weight } });
    }
    if (opening.bound != 0 and opening.project) {
        r.writeCount(project_messages, .{
            .session = session,
            .turn_id = turn_id,
            .position_base = try positions.take(opening.bound + opening.skills),
            .first_admission = opening.first_admission,
        }, opening.bound);
        if (opening.skills != 0) r.writeCount(project_skills, .{ .session = session, .turn_id = turn_id, .first_admission = opening.first_admission }, opening.skills);
        positions.addedInput(opening.weight);
    }
    if (opening.pending.instructions != 0) {
        r.writeCount(project_instructions, .{
            .session = session,
            .turn_id = turn_id,
            .position_base = try positions.take(opening.pending.instructions),
            .revision = opening.operation.revision,
        }, opening.pending.instructions);
        positions.added(.{ .entry = .{ .bytes = opening.pending.instructions_bytes } });
    }
    if (opening.pending.instructions != 0 or opening.pending.agents_md != 0) positions.event(.context_projected);
    const position = try positions.take(1);
    positions.opened_call = operation_id;
    const values = &opening.operation;
    switch (values.effort) {
        .derive => |binding| {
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
                .import_ordinal = values.import_ordinal,
            });
            r.write(reseed_effort, .{ .session = session, .operation_id = operation_id, .binding = binding });
        },
        .known => |known| {
            const limits = values.limits orelse return error.CorruptStore;
            r.write(insert_known_operation, .{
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
                .tool_set_id = values.tool_set_id,
                .context_window = limits.context_window,
                .output_limit = limits.output_limit,
                .effort_source_revision = known.next.revision,
                .previous_reasoning_effort = known.columns.previous,
                .effort_update = known.columns.update,
                .previous_effort_override = known.columns.override,
                .import_ordinal = values.import_ordinal,
                .starting_effort = known.next.first,
            });
            positions.effort = .{ .set = known.next };
        },
    }
    positions.event(.{ .operation_opened = .{ .turn = turn_id, .operation = operation_id, .response = !values.compaction } });
    return .{ .binding = .{ .turn_id = turn_id, .operation_id = operation_id, .attempt_ordinal = 1 }, .position = position };
}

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

const WholeCheck = struct {
    disagrees: ?Disagrees = null,
    blocked: reads_domain.First(blocked_operation.Row) = .{},

    fn queue(check: *WholeCheck, reader: anytype) void {
        reader.read(disagreeing_continuation, .{}, &check.disagrees);
        reader.readEach(blocked_operation, .{}, 1, &check.blocked);
    }

    fn settle(check: *const WholeCheck, reader: anytype) !void {
        if (check.disagrees != null) return error.CorruptStore;
        if (check.blocked.row == null) return;
        var outcomes: reads_domain.ToolOutcomeCheck = .{};
        reader.readEach(blocked_tool_calls, .{}, std.math.maxInt(u64), &outcomes);
        try store_access.runAs(reader, error.CallReadFailed);
        try outcomes.finish();
    }
};

pub const AdmitModel = struct {
    pub const rounds = transition.rounds(.{
        .select = .{ .always, error.RunnableSelectionFailed, .{
            .{ selected_context, error.SessionReadFailed },
            .{ open_turn_context, error.SessionReadFailed },
            .{ tool_continuation_context, error.SessionReadFailed },
            .{ picked_context, error.SessionReadFailed },
            .{ picked_continuation, error.SessionReadFailed },
        } },
        .floor_facts = .{ .branch, error.CorruptStore },
        .floor_page = .{ .paged, error.CorruptStore },
        .dropped = .{ .branch, error.CorruptStore },
        .inherited = .{ .branch, error.CorruptStore },
        .replay = .{ .paged, error.CorruptStore },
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
        check: Check,
        preparation: *AdmissionPreparation,
        faults: Faults,
        start: ?Starting,
        scratch: *Scratch,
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
            replay: replay_assessment.Read,
            offer: tool_offer.Freeze,
        },
    };

    input: Input,
    found: runnable_selection.Result = undefined,
    owed_stop: action_domain.OwedStopOn = null,
    facts_found: store_access.Found = undefined,
    after_prepared: waiting_after_prepared.Result = undefined,
    admitting: Admitting = undefined,
    dropped: history_floor_domain.DroppedEntries = .{},
    room: ?history_floor_domain.Choice = null,
    floor: ?u64 = null,
    offer: u64 = 0,
    binding: AttemptBinding = undefined,
    opened: bool = false,
    missed: bool = false,
    replay_outcome: union(enum) { proceed, recheck: Check, blocked: Store.ReplayStatus } = .proceed,
    probing_window: bool = false,

    pub const Check = enum { initial, configured, capacity };

    const Admitting = struct {
        session: rsql.SessionHead,
        pending: Pending,
        revision: u64,
        policy: model_capability.CompactionPolicy,
        reasoning_effort: ?model_capability.ReasoningEffort,
        shipped_context_window: u64,
        shipped_output_limit: u32,
        tool_set_id: u64,
        loaded_tool_set_id: ?u64,
        app_tool_set_id: ?u64,
        offer_stale: bool,
        compaction: bool,
        codec: provider_name.Codec,
        host_compacts: bool,
        overflow: bool,
        weighed: ?PressureGuard,
        effort: effort_facts.Plan,
        limits: Limits,
    };

    pub fn window(t: *const AdmitModel) ready_set.Window {
        return .{ .model = t.input.scratch.model, .tokens = t.admitting.limits.context_window };
    }

    pub fn selectedSession(t: *const AdmitModel) rsql.SessionHead {
        return t.admitting.session;
    }

    pub fn step(t: *AdmitModel, r: *transition.Round(AdmitModel), ran: ?rounds.At) !transition.Next(AdmitModel) {
        const at = ran orelse {
            t.input.scratch.read = .{ .facts = undefined };
            const facts = &t.input.scratch.read.facts;
            if (t.input.picked) |session| {
                action_domain.queueOwedStopOn(r, t.input.entry.store.links(), session, &t.owed_stop);
                queuePicked(r, t.input.kind, session, facts, &t.facts_found);
            } else queueSelection(r, t.input.kind, &t.found, facts, &t.facts_found);
            const prepared = t.input.preparation;
            if (prepared.phase == .ready) r.read(waiting_after_prepared, .{ .session = &prepared.selection.session.ref, .after = prepared.selection.cutoff.get() }, &t.after_prepared);
            return .{ .round = .select };
        };
        switch (at) {
            .select => {
                const store = t.input.entry.store;
                if (t.input.picked != null) t.found = if (t.owed_stop != null) null else try pickedSelection(store.headsRead(), t.input.kind, .of(store.servedSet(), store.connectionPauses()), &t.input.scratch.read.facts, t.facts_found);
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
            .replay => return t.assessed(r, try t.input.scratch.read.replay.advance(r)),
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
            if (t.input.picked != null) return .{ .done = null };
            t.input.preparation.deinit();
            return .{ .done = null };
        };
        if (selection.cutoff.get() < selection.first_admission.get()) return error.CorruptStore;
        const session_ref: []const u8 = &selection.session.ref;
        const first_admission = selection.first_admission.get();
        if (!t.facts_found.get()) return error.CorruptStore;
        const facts = &t.input.scratch.read.facts;
        const head = t.input.entry.store.headsRead().find(&facts.session.ref) orelse return error.CorruptStore;
        const state = head.state orelse return error.CorruptStore;
        const pending = state.pending;
        t.input.scratch.model = facts.model;
        t.input.scratch.wire = replay_wire.wireOf(facts.provider, facts.codec);
        if (facts.session.next_position != selection.session.next_position) return error.SelectionChanged;
        const compacts = configuration_domain.compactsWith(facts.codec, facts.host_compacts);
        const policy = model_capability.compactionPolicy(facts.model.slice(), compacts, if (facts.compaction_trigger) |trigger| trigger.get() else null, facts.output_reservation);
        const limits: Limits = if (facts.catalog_known) .{
            .context_window = facts.catalog_context_window orelse product_defaults.unlisted_context_window,
            .output_limit = facts.catalog_output_limit orelse product_defaults.unlisted_output_limit,
        } else .{
            .context_window = model_capability.contextWindow(model_catalog.shipped, facts.model.slice()),
            .output_limit = model_capability.outputLimit(model_catalog.shipped, facts.model.slice()),
        };
        t.probing_window = t.input.check == .initial and !facts.host_compacts and
            (policy.compaction_trigger orelse 0) > limits.context_window and
            model_capability.requiresReplayAssessment(facts.provider, facts.codec, facts.model.slice());
        var compaction: turn_policy.CompactionFacts = .{
            .trigger = if (t.input.check == .capacity or t.probing_window) limits.context_window else policy.compaction_trigger,
            .compacts = compacts,
            .context_changed = false,
            .usage_tokens = null,
            .uncovered_bytes = 0,
            .builtin_instruction_bytes = model_catalog.builtinInstructions(facts.model.slice()).bytes().len,
            .output_reservation = policy.output_reservation,
        };
        if (facts.latest_turn != null) {
            const request = replay_wire.bindingOf(replay_wire.wireOf(facts.provider, facts.codec), facts.model.slice());
            const stored: previous_turn.Stored = .{
                .has_operation = facts.latest_operation != null,
                .first_admission = if (facts.latest_first) |first| first.get() else null,
                .compaction = facts.latest_compaction,
                .host = facts.latest_host,
                .resolution = if (facts.latest_resolution) |*code| code.slice() else "",
                .active = facts.latest_active,
                .producer = try replay_wire.optionalBinding(facts.latest_provider, facts.latest_codec, if (facts.latest_model) |*model| model.slice() else null),
            };
            compaction.previous = previous_turn.of(try stored.latest(), first_admission, request);
        }
        var purpose = turn_policy.nextPurpose(compaction);
        var weighed: ?PressureGuard = null;
        const request = replay_wire.bindingOf(replay_wire.wireOf(facts.provider, facts.codec), facts.model.slice());
        const stored = try StoredContext.decode(if (facts.context) |*text| text.slice() else null);
        if (try takeContext(&compaction, &stored.row(!state.at_base, request), request, session_ref)) |coverage| {
            purpose = turn_policy.nextPurpose(compaction);
            const prepared = t.input.preparation;
            switch (turn_policy.Weighing.of(purpose, turn_policy.compactingBytes(compaction), t.input.pressure, .{
                .matching = prepared.matches(t.input.kind, selection, facts, coverage),
                .ready = prepared.phase == .ready,
            })) {
                .unguarded => {},
                .compact => purpose = .compaction,
                .prepared => {
                    selection.cutoff = prepared.selection.cutoff;
                    selection.next_admission = t.after_prepared.next;
                    selection.selected = prepared.selection.selected;
                    selection.skills = prepared.selection.skills;
                    selection.message_bytes = prepared.selection.message_bytes;
                    selection.message_parts = prepared.selection.message_parts;
                    selection.skill_bytes = prepared.selection.skill_bytes;
                    prepared.read.total.apply(&compaction, facts.provider, facts.model.slice());
                    switch (pressure_limit.Prepared.of(turn_policy.compactingBytes(compaction))) {
                        .compact => purpose = .compaction,
                        .parts => |limit| weighed = .{ .parts = .{
                            .session = facts.session,
                            .covered = coverage.covered,
                            .frontier = coverage.frontier,
                            .results = coverage.results,
                            .limit = limit,
                            .manifest_bytes = prepared.read.total.manifest_bytes,
                            .text_bytes = prepared.read.total.text_bytes,
                            .cutoff = selection.cutoff.get(),
                            .first = first_admission,
                        } },
                    }
                },
                .candidate => |limit| {
                    prepared.capture(t.input.kind, selection, facts, coverage);
                    prepared.phase = .candidate;
                    const args: within_pressure.Args = .{
                        .session = facts.session,
                        .covered = coverage.covered,
                        .frontier = coverage.frontier,
                        .results = coverage.results,
                        .limit = limit,
                        .cutoff = selection.cutoff.get(),
                        .first = first_admission,
                    };
                    weighed = switch (history_totals.uncovered(historyTotals(facts), .{
                        .covered = coverage.covered,
                        .frontier = coverage.frontier,
                        .snapshot = if (stored.usage) |*usage| usage.totals else null,
                    }, .{
                        .bytes = selection.message_bytes + selection.skill_bytes + pending.agents_md_bytes + pending.instructions_bytes +
                            (if (coverage.covered == 0) facts.baseline_instructions_bytes else 0),
                        .parts = selection.message_parts,
                    })) {
                        .unknown => .{ .plain = args },
                        .parts => .{ .decided = .{ .args = args, .uncovered = null } },
                        .bytes => |bytes| .{ .decided = .{ .args = args, .uncovered = bytes } },
                    };
                },
            }
        }
        t.admitting = .{
            .pending = if (purpose == .compaction) .{} else pending,
            .session = facts.session,
            .revision = facts.revision.get(),
            .policy = policy,
            .reasoning_effort = configuration_domain.effectiveReasoningEffort(facts),
            .shipped_context_window = model_capability.contextWindow(model_catalog.shipped, facts.model.slice()),
            .shipped_output_limit = model_capability.outputLimit(model_catalog.shipped, facts.model.slice()),
            .limits = limits,
            .tool_set_id = facts.tool_set_id.get(),
            .loaded_tool_set_id = if (facts.loaded_tool_set_id) |id| id.get() else null,
            .app_tool_set_id = if (facts.app_tool_set_id) |id| id.get() else null,
            .offer_stale = facts.offer_stale,
            .compaction = purpose == .compaction,
            .codec = facts.codec,
            .host_compacts = facts.host_compacts,
            .overflow = if (compaction.previous) |prior| prior.turn_active and prior.context_overflow else false,
            .weighed = weighed,
            .effort = effortPlan(facts),
        };
        if (t.input.check == .capacity and purpose == .compaction) return t.block(.context_exhausted);
        switch (compaction_floor.of(purpose, compaction.previous)) {
            .deepen => {
                const latest = (facts.latest_operation orelse return error.CorruptStore).get();
                t.input.preparation.floor_operation = latest;
                const prepared_floor = if (t.input.preparation.floor) |mapped| if (mapped.value.ready) &mapped.value.prepared.? else null else null;
                t.input.scratch.read = .{ .floor = .{ .operation = latest, .prepared = prepared_floor } };
                t.input.scratch.read.floor.start(r);
                return .{ .round = .floor_facts };
            },
            .inherit => {
                if (replay_assessment.needsSelection(t.replayInput())) return t.freeze(r);
                t.input.scratch.read = .{ .inherited = .{} };
                t.input.scratch.read.inherited.queue(r, session_ref, selection.session.next_position.get());
                return .{ .round = .inherited };
            },
            .none => return t.freeze(r),
        }
    }

    fn block(t: *AdmitModel, status: Store.ReplayStatus) transition.Next(AdmitModel) {
        t.replay_outcome = .{ .blocked = status };
        return .{ .done = null };
    }

    fn replayInput(t: *const AdmitModel) replay_assessment.Input {
        const admitting = &t.admitting;
        return .{
            .session = &admitting.session.ref,
            .boundary = admitting.session.next_position.get(),
            .floor = t.floor,
            .binding = replay_wire.bindingOf(t.input.scratch.wire, t.input.scratch.model.slice()),
            .codec = admitting.codec,
            .effort = admitting.reasoning_effort,
            .purpose = if (!admitting.compaction) .reply else if (admitting.host_compacts) .summary else .provider_compaction,
        };
    }

    fn freeze(t: *AdmitModel, r: *transition.Round(AdmitModel)) !transition.Next(AdmitModel) {
        const input = t.replayInput();
        if (!replay_assessment.needsSelection(input)) return t.freezeOffer(r);
        t.input.scratch.read = .{ .replay = .{} };
        return t.assessed(r, try t.input.scratch.read.replay.start(r, input));
    }

    fn assessed(t: *AdmitModel, r: *transition.Round(AdmitModel), decision: ?replay_assessment.Decision) !transition.Next(AdmitModel) {
        const verdict = decision orelse return .{ .round = .replay };
        switch (verdict) {
            .allowed => {
                if (t.admitting.compaction) t.floor = t.input.scratch.read.replay.selected_floor;
                if (!t.probing_window or !t.admitting.compaction or t.admitting.overflow) return t.freezeOffer(r);
                t.replay_outcome = .{ .recheck = .configured };
                return .{ .done = null };
            },
            .incompatible_history => return t.block(.incompatible_history),
            .unverified_history => return t.block(.unverified_history),
            .incompatible_compaction => {
                if (!t.admitting.compaction) return error.CorruptStore;
                if (t.admitting.overflow) return t.block(.overflow);
                if (t.probing_window) return t.block(.context_exhausted);
                t.replay_outcome = .{ .recheck = .capacity };
                return .{ .done = null };
            },
        }
    }

    fn freezeOffer(t: *AdmitModel, r: *transition.Round(AdmitModel)) !transition.Next(AdmitModel) {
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
            .decided => |decided| {
                const fits = if (decided.uncovered) |bytes| bytes < decided.args.limit else false;
                if (comptime @import("builtin").is_test) {
                    const args = decided.args;
                    if (!fits) r.write(within_pressure, args);
                    r.write(pressure_oracle, .{ .session = args.session, .covered = args.covered, .frontier = args.frontier, .results = args.results, .uncovered = decided.uncovered, .cutoff = args.cutoff, .first = args.first });
                } else if (!fits) return error.CompactionDue;
            },
        };
        const opened = try queueOpen(r, &.{
            .session = admitting.session,
            .pending = admitting.pending,
            .turn = if (selection.turn_id) |existing| existing.get() else null,
            .retry_start = selection.session_retry and first_admission == selection.cutoff.get(),
            .first_admission = first_admission,
            .cutoff = selection.cutoff.get(),
            .next = if (selection.next_admission) |next| next.get() else null,
            .bound = selected,
            .project = !selection.session_retry,
            .skills = selection.skills,
            .weight = .{ .bytes = selection.message_bytes, .parts = selection.message_parts, .skill_bytes = selection.skill_bytes },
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
                .import_ordinal = null,
                .effort = admitting.effort,
                .limits = admitting.limits,
            },
        });
        if (t.input.faults.attempt_before_commit) return error.InjectedAttemptCommitFailure;
        t.binding = opened.binding;
        if (t.input.start) |starting| if (starting.start.open(t.binding)) {
            t.opened = true;
            const request = &t.input.scratch.request;
            request.* = .init(starting.start.view, starting.start.settings, starting.selector);
            request.readAhead(starting.start, &admitting.session.ref);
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

pub const Kept = struct {
    message: bool,
    continuation: bool,
    retry: bool,
    retry_waiting: bool,
    core_call: bool,
    mcp: bool,
    bash: bool,

    pub const unknown: Kept = .{ .message = true, .continuation = true, .retry = true, .retry_waiting = true, .core_call = true, .mcp = true, .bash = true };
};

pub const DispatchSurvey = struct {
    actions: action_domain.WorkProbe = .{},
    whole: ?WholeCheck = null,

    pub const named = .{.{ blocked_operation, error.CallReadFailed }};

    pub fn queue(survey: *DispatchSurvey, reader: anytype, whole: bool) void {
        survey.actions.queue(reader);
        if (!whole) return;
        survey.whole = .{};
        survey.whole.?.queue(reader);
    }

    pub fn run(reader: anytype) !void {
        try store_access.runNamed(reader, DispatchSurvey.named, error.TurnReadFailed);
    }

    pub fn conclude(survey: *const DispatchSurvey, reader: anytype, kept: Kept) !DispatchWork {
        survey.actions.settle(reader.store.links());
        if (survey.whole) |*check| try check.settle(reader);
        return survey.work(kept);
    }

    pub fn work(survey: *const DispatchSurvey, kept: Kept) DispatchWork {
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

const due_retries = rsql.Read(.{
    .loop_debt = true,
    .sql = retry_admission_select_text,
    .Args = struct { now_ms: u64, after: u64 },
    .Row = struct {
        turn_id: rsql.Positive,
        operation_id: rsql.Positive,
        attempt_ordinal: rsql.Positive,
        retry_due_at_ms: u64,
        admission_position: rsql.Positive,
        history_floor: ?rsql.Positive,
        purpose: u1,
        host: bool,
        effort: ?model_capability.ReasoningEffort,
        provider: connection.Name,
        codec: provider_name.Codec,
        model: Bounded(model_capability.max_model_bytes),
        session: rsql.SessionHead,
    },
    .cardinality = .each,
});

const retry_call = rsql.Read(.{
    .sql = "SELECT o.turn_id,o.operation_id,o.attempt_ordinal,o.retry_due_at_ms,o.admission_position,o.history_floor,o.purpose," ++
        "o.import_ordinal IS NOT NULL AS imported,o.settings_revision,o.effort_source_revision,o.reasoning_effort,o.previous_reasoning_effort " ++
        "FROM model_call o WHERE o.operation_id=?1 AND " ++ retryDueSql("?2"),
    .Args = struct { operation: u64, now_ms: u64 },
    .Row = struct {
        turn_id: rsql.Positive,
        operation_id: rsql.Positive,
        attempt_ordinal: rsql.Positive,
        retry_due_at_ms: u64,
        admission_position: rsql.Positive,
        history_floor: ?rsql.Positive,
        purpose: u1,
        imported: bool,
        settings_revision: rsql.Positive,
        effort_source_revision: rsql.Positive,
        reasoning_effort: ?model_capability.ReasoningEffort,
        previous_reasoning_effort: ?model_capability.ReasoningEffort,
    },
    .cardinality = .optional,
});

const retry_revision = rsql.Read(.{
    .sql = "SELECT " ++ replay_wire.operationBindingSql("frozen") ++ ",frozen.compaction_instructions_content_id IS NOT NULL AS instructions " ++
        "FROM session_revision frozen WHERE frozen.session_ref=?1 AND frozen.revision=?2",
    .Args = struct { session: []const u8, revision: u64 },
    .Row = struct { provider: connection.Name, codec: provider_name.Codec, model: Bounded(model_capability.max_model_bytes), instructions: bool },
    .cardinality = .optional,
});

const retry_refusal = rsql.Read(.{
    .sql = "SELECT refusal.refused_operation_id FROM session_revision refusal WHERE " ++ operation_effort.refusalMatchSql("?1", "?2", "?3"),
    .Args = struct { session: []const u8, revision: u64, operation: u64 },
    .Row = struct { refused_operation_id: rsql.Positive },
    .cardinality = .optional,
});

const RetryPoint = struct {
    call: retry_call.Result = null,
    head: model_settlement_domain.AttemptSession = .{},
    revision: retry_revision.Result = null,
    refusal: retry_refusal.Result = null,
    session: rsql.SessionHead = undefined,

    fn queueFrozen(point: *RetryPoint, r: anytype, input: AdmitRetry.Input) !bool {
        const call = point.call orelse return false;
        point.session = try point.head.session(.{ .operation_id = call.operation_id.get(), .turn_id = call.turn_id.get(), .attempt_ordinal = call.attempt_ordinal.get() });
        const ref = &point.session.ref;
        const head = input.heads.committed(ref) orelse return false;
        if (head.importing or !input.gate.admits(head.provider.?.slice())) return false;
        r.read(retry_revision, .{ .session = ref, .revision = call.settings_revision.get() }, &point.revision);
        r.read(retry_refusal, .{ .session = ref, .revision = call.effort_source_revision.get(), .operation = call.operation_id.get() }, &point.refusal);
        return true;
    }

    fn visit(point: *const RetryPoint, choice: *RetryChoice) void {
        const frozen = point.revision orelse return;
        const call = point.call.?;
        _ = choice.visit(&.{
            .turn_id = call.turn_id,
            .operation_id = call.operation_id,
            .attempt_ordinal = call.attempt_ordinal,
            .retry_due_at_ms = call.retry_due_at_ms,
            .admission_position = call.admission_position,
            .history_floor = call.history_floor,
            .purpose = call.purpose,
            .host = compaction_writer.hostWrote(call.imported, frozen.codec, frozen.instructions),
            .effort = if (point.refusal != null) call.previous_reasoning_effort else call.reasoning_effort,
            .provider = frozen.provider,
            .codec = frozen.codec,
            .model = frozen.model,
            .session = point.session,
        });
    }
};

const next_scheduled_retry = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT o.retry_due_at_ms FROM model_call o @index(model_call_retry) JOIN session s ON s.session_ref=o.session_ref " ++
        "WHERE o.resolved_at=0 AND " ++ rules.render(store_schema.retryAllowanceOpen("o")) ++ " " ++
        "AND o.retry_due_at_ms>?1 AND " ++ admitsSql("o.session_ref", "s.provider") ++
        " ORDER BY o.retry_due_at_ms LIMIT 1",
    .Args = struct { now_ms: u64 },
    .Row = struct { retry_due_at_ms: u64 },
    .cardinality = .optional,
});

pub const retry_admission_select_sql = due_retries.sql;

const retry_attempt = rsql.Write(.{
    .sql = "UPDATE model_call SET " ++ model_attempt.replacement_sql ++ ",attempt_ordinal=?2,retry_due_at_ms=0,attempt_at=@now,retry_scheduled_at=NULL " ++
        "WHERE operation_id=?1 AND session_ref=@session(?6) AND turn_id=?3 AND resolution_code IS NULL " ++
        "AND attempt_ordinal=?4 AND " ++ rules.render(store_schema.retryAllowanceOpen("")) ++ " AND retry_due_at_ms<=?5",
    .Args = struct { operation_id: u64, replacement: u64, turn_id: u64, attempt_ordinal: u64, now_ms: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.RetryNoLongerDue } },
});

const RetryChoice = struct {
    ready: *const ready_set.ReadySet = &ready_set.ReadySet.empty,
    active: ActiveOperationFilter,
    now_ms: u64,
    scanned: u64 = 0,
    page_rows: u64 = 0,
    after: u64 = 0,
    chosen: ?due_retries.Row = null,
    active_gap: bool = false,
    corrupt: bool = false,

    pub fn visit(choice: *RetryChoice, row: *const due_retries.Row) bool {
        if (retry_policy.isFinal(row.attempt_ordinal.get()) or row.retry_due_at_ms > choice.now_ms) {
            choice.corrupt = true;
            return false;
        }
        choice.scanned += 1;
        choice.page_rows += 1;
        choice.after = row.operation_id.get();
        if (choice.ready.blocked(row.session.ref)) return true;
        if (choice.active.contains(row.operation_id.get())) {
            choice.active_gap = true;
            return true;
        }
        choice.chosen = row.*;
        return false;
    }

    const Next = union(enum) { page, none, chosen: *const due_retries.Row };

    fn next(choice: *const RetryChoice, limit: u64) error{CorruptStore}!Next {
        if (choice.corrupt) return error.CorruptStore;
        if (choice.chosen) |*row| return .{ .chosen = row };
        if (choice.scanned < limit and choice.page_rows >= retry_admission_page_rows) return .page;
        return .none;
    }
};

pub const AdmitRetry = struct {
    pub const rounds = transition.rounds(.{
        .first_page = .{ .always, error.RetrySelectionFailed },
        .next_page = .{ .paged, error.RetrySelectionFailed },
        .replay = .{ .paged, error.RetrySelectionFailed },
    });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = null;
    pub const Cursor = struct {
        after: u64,
        observed: u64,
        next_due: ?u64,

        fn startAfter(cursor: Cursor, now_ms: u64) u64 {
            if (now_ms < cursor.observed) return 0;
            if (cursor.next_due) |due| if (now_ms >= due) return 0;
            return cursor.after;
        }
    };
    pub const Page = struct {
        ids: [retry_admission_page_rows]u64 = undefined,
        count: usize = 0,
        index: usize = 0,

        pub fn visit(page: *Page, row: *const due_retries.Row) bool {
            page.ids[page.count] = row.operation_id.get();
            page.count += 1;
            return page.count < page.ids.len;
        }
    };
    pub const Input = struct { io: std.Io, active: ActiveOperationFilter, scheduled: ?*?u64, ready: *const ready_set.ReadySet, scratch: *Scratch, cursor: ?Cursor, ids: *Page, heads: *const rsql.HeadsRead, gate: connection_pause.Gate };
    pub const Scratch = struct { choice: RetryChoice, point: RetryPoint = .{}, replay: replay_assessment.Read = .{} };
    pub const Result = union(enum) { done: ?AttemptAdmission, blocked: struct { notice: Store.ReplayNotice, cursor: ?Cursor } };
    pub const Ordinary = store_core.Ordinary.none;
    pub const Declined = error{RetryNoLongerDue};
    pub const Guards = Declined;

    input: Input,
    limit: u64 = 0,
    next_scheduled: next_scheduled_retry.Result = null,
    selection: enum { ordinary, ids, point, frozen, exhausted } = .ordinary,

    pub fn step(t: *AdmitRetry, r: *transition.Round(AdmitRetry), ran: ?rounds.At) !transition.Next(AdmitRetry) {
        const page = ran orelse {
            const now_ms = std.math.cast(u64, try store_core.readUnixMilliseconds(t.input.io)) orelse return error.IntegerOutOfRange;
            t.limit = try std.math.add(u64, t.input.active.maximum_exclusions, @as(u64, t.input.ready.replay.count()) + 1);
            t.input.scratch.* = .{ .choice = .{ .active = t.input.active, .now_ms = now_ms, .ready = t.input.ready } };
            if (t.input.cursor) |cursor| t.input.scratch.choice.after = cursor.startAfter(now_ms);
            if (t.input.scratch.choice.after == 0) {
                t.input.ids.count = 0;
                t.input.ids.index = 0;
                t.queuePage(r);
            } else if (t.input.ids.index < t.input.ids.count) {
                t.queuePoint(r);
            } else if (t.input.ids.count != 0 and t.input.ids.count < retry_admission_page_rows) {
                t.selection = .exhausted;
            } else {
                t.selection = .ids;
                t.input.ids.* = .{};
                r.readEach(due_retries, .{ .now_ms = now_ms, .after = t.input.scratch.choice.after }, retry_admission_page_rows, t.input.ids);
            }
            if (t.input.scheduled != null) r.read(next_scheduled_retry, .{ .now_ms = now_ms }, &t.next_scheduled);
            return .{ .round = .first_page };
        };
        if (page == .replay) return t.assessed(r, try t.input.scratch.replay.advance(r));
        if (page == .first_page) if (t.input.scheduled) |out| {
            out.* = if (t.next_scheduled) |row| row.retry_due_at_ms else null;
        };
        switch (t.selection) {
            .ordinary => {},
            .exhausted => return .{ .done = .{ .done = null } },
            .ids => {
                if (t.input.ids.count == 0) return .{ .done = .{ .done = null } };
                t.queuePoint(r);
                return .{ .round = .next_page };
            },
            .point, .frozen => {
                const point = &t.input.scratch.point;
                if (t.selection == .point and try point.queueFrozen(r, t.input)) {
                    t.selection = .frozen;
                    return .{ .round = .next_page };
                }
                const choice = &t.input.scratch.choice;
                if (t.selection == .frozen) point.visit(choice);
                if (choice.corrupt) return error.CorruptStore;
                if (choice.chosen == null) {
                    choice.* = .{ .active = t.input.active, .now_ms = choice.now_ms, .ready = t.input.ready };
                    t.input.ids.* = .{};
                    t.selection = .ordinary;
                    t.queuePage(r);
                    return .{ .round = .next_page };
                }
            },
        }
        const frozen = switch (try t.input.scratch.choice.next(t.limit)) {
            .page => {
                t.queuePage(r);
                return .{ .round = .next_page };
            },
            .none => return .{ .done = .{ .done = null } },
            .chosen => |row| row,
        };
        return t.assessed(r, try t.input.scratch.replay.start(r, .{
            .session = &frozen.session.ref,
            .boundary = frozen.admission_position.get(),
            .floor = if (frozen.history_floor) |floor| floor.get() else null,
            .binding = replay_wire.bindingOf(replay_wire.wireOf(frozen.provider, frozen.codec), frozen.model.slice()),
            .codec = frozen.codec,
            .effort = frozen.effort,
            .purpose = if (frozen.purpose == 0) .reply else if (frozen.host) .summary else .provider_compaction,
        }));
    }

    fn assessed(t: *AdmitRetry, r: *transition.Round(AdmitRetry), decision: ?replay_assessment.Decision) !transition.Next(AdmitRetry) {
        const chosen = &t.input.scratch.choice.chosen.?;
        const verdict = decision orelse return .{ .round = .replay };
        if (verdict != .allowed) return .{ .done = .{ .blocked = .{
            .notice = .{
                .session = chosen.session,
                .status = if (verdict == .unverified_history) .unverified_history else .incompatible_history,
            },
            .cursor = if (t.input.scheduled != null and !t.input.scratch.choice.active_gap) .{
                .after = chosen.operation_id.get(),
                .observed = t.input.scratch.choice.now_ms,
                .next_due = if (t.next_scheduled) |row| row.retry_due_at_ms else null,
            } else null,
        } } };
        r.write(retry_attempt, .{
            .operation_id = chosen.operation_id.get(),
            .replacement = chosen.attempt_ordinal.get() + 1,
            .turn_id = chosen.turn_id.get(),
            .attempt_ordinal = chosen.attempt_ordinal.get(),
            .now_ms = t.input.scratch.choice.now_ms,
            .session = chosen.session,
        });
        (try r.positions(chosen.session)).event(.{ .attempt_started = .{ .operation = chosen.operation_id.get(), .attempt_ordinal = chosen.attempt_ordinal.get() + 1 } });
        if (r.faults().attempt_before_commit) return error.InjectedAttemptCommitFailure;
        return .commit;
    }

    fn queuePoint(t: *AdmitRetry, r: *transition.Round(AdmitRetry)) void {
        const ids = t.input.ids;
        t.selection = .point;
        const op = ids.ids[ids.index];
        const point = &t.input.scratch.point;
        r.read(retry_call, .{ .operation = op, .now_ms = t.input.scratch.choice.now_ms }, &point.call);
        point.head.queueOperation(r, op);
        ids.index += 1;
    }

    fn queuePage(t: *AdmitRetry, r: *transition.Round(AdmitRetry)) void {
        t.input.scratch.choice.page_rows = 0;
        r.readEach(due_retries, .{ .now_ms = t.input.scratch.choice.now_ms, .after = t.input.scratch.choice.after }, t.limit - t.input.scratch.choice.scanned, &t.input.scratch.choice);
    }

    pub fn committed(t: *const AdmitRetry) Result {
        const chosen = &t.input.scratch.choice.chosen.?;
        return .{ .done = .{ .permit = .{ .binding = .{
            .turn_id = chosen.turn_id.get(),
            .operation_id = chosen.operation_id.get(),
            .attempt_ordinal = chosen.attempt_ordinal.get() + 1,
        } } } };
    }

    pub fn declined(_: *const AdmitRetry, _: Declined) Result {
        return .{ .done = null };
    }
};

fn blockedOperationsSql(comptime filter: []const u8) []const u8 {
    return "FROM turn active JOIN model_call operation ON operation.operation_id=active.operation_id " ++
        "WHERE " ++ filter ++ "active.outcome_at=0 AND " ++ store_schema.resolutionIs("operation.resolution_code", .tool_proposals);
}

const blocked_operations_sql = blockedOperationsSql("");

const blocked_operation = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT operation.operation_id " ++ blocked_operations_sql,
    .Args = struct {},
    .Row = struct { operation_id: rsql.Positive },
    .cardinality = .each,
});

const blocked_tool_calls = reads_domain.ToolOutcome("", "SELECT DISTINCT operation.operation_id," ++
    reads_domain.expectedCallsSql("operation.operation_id") ++ " " ++ blocked_operations_sql, struct {}, false);

const blocked_tool_calls_in = reads_domain.ToolOutcome("", "SELECT DISTINCT operation.operation_id," ++
    reads_domain.expectedCallsSql("operation.operation_id") ++ " " ++ blockedOperationsSql("active.session_ref=?1 AND "), struct { session: []const u8 }, false);

pub const idle_statements = .{ disagreeing_continuation, blocked_operation, blocked_tool_calls };

pub const ScopedIdleCheck = if (@import("builtin").is_test) struct {
    disagrees: reads_domain.First(Disagrees) = .{},
    outcomes: reads_domain.ToolOutcomeCheck = .{},

    pub fn queue(check: *ScopedIdleCheck, reader: anytype, session: *const change_ring.Id) void {
        check.* = .{};
        reader.readEach(disagreeing_continuation_in, .{ .session = session }, 1, &check.disagrees);
        reader.readEach(blocked_tool_calls_in, .{ .session = session }, std.math.maxInt(u64), &check.outcomes);
    }

    pub fn consistent(check: *const ScopedIdleCheck) bool {
        var outcomes = check.outcomes;
        outcomes.finish() catch return false;
        return check.disagrees.row == null;
    }
} else struct {};

const session_binding = rsql.Read(.{
    .sql = "SELECT s.provider,(SELECT r.codec FROM session_revision r WHERE r.session_ref=s.session_ref AND r.revision=s.revision) AS codec,s.model FROM session s WHERE s.session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { provider: connection.Name, codec: provider_name.Codec, model: Bounded(model_capability.max_model_bytes) },
    .cardinality = .one,
});

pub fn expectStoredContextForTesting(access: anytype, session: []const u8) !void {
    var binding: session_binding.Result = undefined;
    access.read(session_binding, .{ .session = session }, &binding);
    try store_access.runAs(access, error.CorruptStore);
    var oracle: context_oracle.Result = undefined;
    var stored: StoredRow = undefined;
    var found: store_access.Found = .missing;
    access.read(context_oracle, .{ .session = session, .boundary = std.math.maxInt(i64), .provider = binding.provider, .model = binding.model.slice(), .codec = binding.codec }, &oracle);
    access.readInto(admission_context, .{ .session = session }, &stored, &found);
    try store_access.runAs(access, error.CorruptStore);
    const request = replay_wire.bindingOf(replay_wire.wireOf(binding.provider, binding.codec), binding.model.slice());
    const context = try StoredContext.decode(if (found.get()) if (stored.context) |*text| text.slice() else null else null);
    const row = context.row(if (found.get()) stored.changed else oracle.changed, request);
    try std.testing.expectEqual(oracle.changed, row.changed);
    try expectSameBase(&oracle, &row, "base");
    const measured = if (context.usage) |*usage| usage.binding.of().eql(request) else true;
    if (!measured) return std.testing.expectEqual(@as(?rsql.Positive, null), row.usage_position);
    try std.testing.expectEqual(oracle.uncached, row.uncached);
    try std.testing.expectEqual(oracle.cache_read, row.cache_read);
    try std.testing.expectEqual(oracle.cache_write, row.cache_write);
    try std.testing.expectEqual(oracle.output, row.output);
    try std.testing.expectEqual(oracle.usage_position, row.usage_position);
    try std.testing.expectEqual(oracle.result_admission, row.result_admission);
    try std.testing.expectEqual(oracle.usage_floor, row.usage_floor);
    try expectSameBase(&oracle, &row, "usage_base");
}

fn expectSameBase(want: *const ContextRow, got: *const ContextRow, comptime prefix: []const u8) !void {
    try std.testing.expectEqual(@field(want, prefix ++ "_position"), @field(got, prefix ++ "_position"));
    try std.testing.expectEqual(@field(want, prefix ++ "_floor"), @field(got, prefix ++ "_floor"));
    try std.testing.expectEqual(@field(want, prefix ++ "_codec"), @field(got, prefix ++ "_codec"));
    try std.testing.expectEqual(@field(want, prefix ++ "_host"), @field(got, prefix ++ "_host"));
    const want_provider = if (@field(want, prefix ++ "_provider")) |*name| name.slice() else "";
    const got_provider = if (@field(got, prefix ++ "_provider")) |*name| name.slice() else "";
    try std.testing.expectEqualStrings(want_provider, got_provider);
    const want_model = if (@field(want, prefix ++ "_model")) |*model| model.slice() else "";
    const got_model = if (@field(got, prefix ++ "_model")) |*model| model.slice() else "";
    try std.testing.expectEqualStrings(want_model, got_model);
}

test "a stored context measures a request only with usage of its own binding" {
    const a: StoredContext.Binding = .{ .provider = connection.Name.parse("codex").?, .codec = .@"openai-responses/2", .model = try .from("model-a") };
    const b: StoredContext.Binding = .{ .provider = connection.Name.parse("codex").?, .codec = .@"openai-responses/2", .model = try .from("model-b") };
    const a_dialect: StoredContext.Binding = .{ .provider = connection.Name.parse("codex").?, .codec = .@"openai-responses/1", .model = try .from("model-a") };
    const base: StoredContext.Base = .{ .position = 4, .floor = 2, .binding = b, .host = true };
    const counts: output_format.Usage = .{ .uncached = 10, .cache_read = 20, .cache_write = 30, .output = 40 };
    const cases = [_]struct { usage: ?StoredContext.Binding, request: StoredContext.Binding, measured: bool }{
        .{ .usage = null, .request = a, .measured = false },
        .{ .usage = a, .request = a, .measured = true },
        .{ .usage = a_dialect, .request = a, .measured = true },
        .{ .usage = b, .request = a, .measured = false },
        .{ .usage = a, .request = b, .measured = false },
    };
    for (cases) |case| {
        const stored: StoredContext = .{
            .usage = if (case.usage) |binding| .{ .counts = counts, .position = 9, .result = 7, .floor = 0, .binding = binding, .base = base } else null,
            .base = base,
        };
        const decoded = try StoredContext.decode(stored.encode().slice());
        const row = decoded.row(true, case.request.of());
        try std.testing.expectEqual(@as(?rsql.Positive, .of(4)), row.base_position);
        try std.testing.expectEqual(@as(?rsql.Positive, .of(2)), row.base_floor);
        try std.testing.expect(row.base_host);
        try std.testing.expectEqual(if (case.measured) @as(?u64, 10) else null, row.uncached);
        try std.testing.expectEqual(if (case.measured) @as(?rsql.Positive, .of(9)) else null, row.usage_position);
        try std.testing.expectEqual(if (case.measured) @as(?rsql.Positive, .of(4)) else null, row.usage_base_position);
        try std.testing.expectEqual(@as(?rsql.Positive, null), row.usage_floor);
    }
}

test "a stored context decodes what it encodes and treats no text as no usage and no base" {
    const empty = try StoredContext.decode(null);
    try std.testing.expect(empty.usage == null and empty.base == null);
    try std.testing.expect((try StoredContext.decode("")).usage == null);
    try std.testing.expectError(error.CorruptStore, StoredContext.decode("{\"usage\":{\"position\":1}}"));
    const binding: StoredContext.Binding = .{ .provider = connection.Name.parse("codex").?, .codec = .@"anthropic-messages/1", .model = try .from("m\"odel") };
    const stored: StoredContext = .{ .usage = .{ .counts = null, .position = 3, .result = 2, .floor = 1, .binding = binding, .base = null } };
    const decoded = try StoredContext.decode(stored.encode().slice());
    try std.testing.expectEqualStrings("m\"odel", decoded.usage.?.binding.model.slice());
    try std.testing.expect(decoded.usage.?.counts == null and decoded.base == null);
}

test "queued-input rules render the text the admission statements were built from" {
    try std.testing.expectEqualStrings("m.turn_id IS NULL AND NOT (EXISTS(SELECT 1 FROM command source_stop WHERE source_stop.session_ref=m.session_ref AND m.admission_id<=source_stop.admission_cutoff) OR EXISTS(SELECT 1 FROM session_inbox owed WHERE owed.applied_at=0 AND owed.kind='stop' AND owed.target_ref=m.session_ref))", comptime rules.render(queuedInput("m")));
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

test "a retry scan refuses a corrupt row, takes the row it chose, and pages on only while a full page left budget to scan" {
    var row: due_retries.Row = undefined;
    row.operation_id = .of(7);
    const full = retry_admission_page_rows;
    const Case = struct { corrupt: bool = false, chosen: bool = false, scanned: u64, page_rows: u64, limit: u64, want: ?std.meta.Tag(RetryChoice.Next) };
    for ([_]Case{
        .{ .corrupt = true, .scanned = 0, .page_rows = full, .limit = 300, .want = null },
        .{ .corrupt = true, .chosen = true, .scanned = 1, .page_rows = 1, .limit = 300, .want = null },
        .{ .chosen = true, .scanned = full, .page_rows = full, .limit = 300, .want = .chosen },
        .{ .chosen = true, .scanned = 1, .page_rows = 1, .limit = 300, .want = .chosen },
        .{ .scanned = full, .page_rows = full, .limit = 300, .want = .page },
        .{ .scanned = 2 * full, .page_rows = full, .limit = 2 * full + 1, .want = .page },
        .{ .scanned = 2 * full, .page_rows = full, .limit = 2 * full, .want = .none },
        .{ .scanned = full - 1, .page_rows = full - 1, .limit = 300, .want = .none },
        .{ .scanned = 0, .page_rows = 0, .limit = 300, .want = .none },
    }) |case| {
        const choice: RetryChoice = .{ .active = undefined, .now_ms = 0, .scanned = case.scanned, .page_rows = case.page_rows, .chosen = if (case.chosen) row else null, .corrupt = case.corrupt };
        const next = choice.next(case.limit);
        if (case.want) |want| {
            const got = try next;
            try std.testing.expectEqual(want, std.meta.activeTag(got));
            if (want == .chosen) try std.testing.expectEqual(@as(u64, 7), got.chosen.operation_id.get());
        } else try std.testing.expectError(error.CorruptStore, next);
    }
}

test "a pressure row weighs only eligible content that is present in parts form, and an eligible row without content is corrupt" {
    const parts_form: u8 = 1;
    const digest: [32]u8 = @splat(3);
    const Case = struct { eligible: bool, ref: ?u64, length: ?u64, form: ?u8, private: ?bool = false, want: error{CorruptStore}!?u64 };
    for ([_]Case{
        .{ .eligible = true, .ref = 9, .length = 40, .form = parts_form, .want = 40 },
        .{ .eligible = true, .ref = 9, .length = 40, .form = 0, .want = null },
        .{ .eligible = true, .ref = 9, .length = null, .form = null, .want = null },
        .{ .eligible = true, .ref = null, .length = null, .form = null, .want = error.CorruptStore },
        .{ .eligible = true, .ref = 9, .length = 40, .form = null, .want = error.CorruptStore },
        .{ .eligible = true, .ref = 9, .length = 40, .form = parts_form, .private = null, .want = error.CorruptStore },
        .{ .eligible = false, .ref = 9, .length = 40, .form = parts_form, .want = null },
        .{ .eligible = false, .ref = null, .length = null, .form = null, .want = null },
    }) |case| {
        const part: PressurePart = .{
            .position = 1,
            .c_ref = if (case.ref) |ref| .of(ref) else null,
            .c_length = case.length,
            .c_digest = digest,
            .c_private = case.private,
            .c_form = case.form,
            .eligible = case.eligible,
        };
        const got = part.weighed();
        if (case.want) |want| {
            const found = try got;
            try std.testing.expectEqual(want, if (found) |present| present.metadata.byte_length else null);
        } else |err| try std.testing.expectError(err, got);
    }
}

test "native replay exclusion retry cursor restarts at a crossing or clock rollback" {
    const cursor: AdmitRetry.Cursor = .{ .after = 42, .observed = 20, .next_due = 30 };
    try std.testing.expectEqual(@as(u64, 0), cursor.startAfter(19));
    try std.testing.expectEqual(@as(u64, 42), cursor.startAfter(20));
    try std.testing.expectEqual(@as(u64, 42), cursor.startAfter(29));
    try std.testing.expectEqual(@as(u64, 0), cursor.startAfter(30));
    try std.testing.expectEqual(@as(u64, 0), cursor.startAfter(31));
}
