const ImageCostRule = @import("../../model_binding.zig").ImageCostRule;
const Pending = @import("../../session_state.zig").Pending;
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
const codecs = @import("../../codecs.zig");
const effort_facts = @import("../../effort_facts.zig");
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
const change_ring = @import("../../change_ring.zig");
const ready_set = @import("../../ready_set.zig");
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
fn queuedInputSql(comptime session: []const u8) []const u8 {
    return "m.turn_id IS NULL AND " ++ rules.render(@import("command.zig").admissionAfterStop(rules.of(session, .{}), rules.of("m.admission_id", .{})));
}

pub const queue_boundary = "WITH boundary AS (SELECT coalesce((" ++ @import("command.zig").session_stop_cutoff_sql ++ "),0) AS stopped) ";
pub const queued_input_sql = "m.turn_id IS NULL AND m.admission_id>(SELECT stopped FROM boundary)";

pub fn firstQueuedAfterSql(comptime session: []const u8, comptime after: []const u8) []const u8 {
    return "(SELECT min(n.admission_id) FROM admission n @index(admission_session_order) WHERE n.session_ref=" ++ session ++ " AND n.turn_id IS NULL AND n.admission_id>" ++ after ++ ")";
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
    "(NOT EXISTS(" ++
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
    const index = if (scope.len == 0) " @index(admission_pending)" else " @index(admission_session_order)";
    const queued = queuedInputSql(if (scope.len == 0) "m.session_ref" else "?1");
    return " FROM admission m" ++ index ++ " CROSS JOIN session_state state ON state.session_ref=m.session_ref WHERE " ++ scope ++ queued ++ " AND " ++
        admitsSql("m.session_ref", "(SELECT provider FROM session WHERE session_ref=m.session_ref)") ++ " AND " ++ eligibility ++
        " ORDER BY m.admission_id LIMIT 1";
}

fn RunnableSelection(comptime eligibility: []const u8, comptime scope: []const u8, comptime Args: type) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = "WITH candidate AS (SELECT m.session_ref,m.admission_id AS batch_start," ++ batch_end ++ " AS batch_end" ++ runnableCandidateSql(eligibility, scope) ++ ") " ++
            "SELECT " ++ rsql.session_head_columns ++ ",min(m.admission_id) AS first_admission,max(m.admission_id) AS cutoff," ++
            "(SELECT min(n.admission_id) FROM candidate c CROSS JOIN admission n @index(admission_session_order) ON @range_eq(n.session_ref,c.session_ref) AND n.turn_id IS NULL AND n.admission_id>c.batch_end) AS next_admission," ++
            "count(*) AS selected,max(m.retry_turn_id) IS NOT NULL AS session_retry," ++
            session_facts.waiting_totals_sql ++ "," ++
            "(SELECT active.turn_id FROM turn active JOIN model_call current ON current.operation_id=active.operation_id " ++
            "WHERE active.session_ref=m.session_ref AND active.outcome_at=0 " ++
            "AND " ++ continues_with_input_sql ++ ") AS turn_id " ++
            "FROM candidate chosen CROSS JOIN admission m @index(admission_session_order) " ++
            "ON @range_eq(m.session_ref,chosen.session_ref) AND m.turn_id IS NULL AND m.admission_id>=chosen.batch_start AND m.admission_id<=chosen.batch_end " ++ content_domain.Field.join("message", "m.content_id") ++ "JOIN session s ON s.session_ref=m.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
            "WHERE " ++ runnable_eligibility_sql ++
            " GROUP BY m.session_ref,chosen.session_ref,chosen.batch_end",
        .Args = Args,
        .Row = Selection,
        .cardinality = .optional,
    });
}
const picked_scope = "m.session_ref=?1 AND ";
pub const runnable_selection = RunnableSelection(runnable_eligibility_sql, "", struct {});
pub const open_turn_selection = RunnableSelection(open_turn_takes_input_sql, "", struct {});
const runnable_selection_in = RunnableSelection(runnable_eligibility_sql, picked_scope, PickedSession);
const open_turn_selection_in = RunnableSelection(open_turn_takes_input_sql, picked_scope, PickedSession);
pub const runnable_selection_sql = runnable_selection.sql;

pub fn readyMessageSql(comptime session: []const u8) []const u8 {
    return oldestInputSql(session, runnable_eligibility_sql);
}

pub fn openTurnMessageSql(comptime session: []const u8) []const u8 {
    return oldestInputSql(session, open_turn_takes_input_sql);
}

fn oldestInputSql(comptime session: []const u8, comptime eligibility: []const u8) []const u8 {
    return "(SELECT min(m.admission_id)" ++ waitingFromSql(session) ++ " AND NOT " ++
        history_import_domain.importingSql(session) ++ " AND " ++ eligibility ++ ")";
}

pub fn readyContinuationSql(comptime session: []const u8) []const u8 {
    return "(SELECT min(active.operation_id) FROM turn active @index(turn_open) WHERE active.session_ref=" ++ session ++ " AND " ++ continuation_ready_sql ++
        " AND NOT " ++ history_import_domain.importingSql(session) ++ ")";
}

const continuation_ready_sql = "active.outcome_at=0 AND " ++ continues_sql ++
    " AND NOT " ++ session_facts.active_turn_selected_sql ++
    " AND NOT EXISTS(SELECT 1" ++ waitingFromSql("active.session_ref") ++ " AND " ++ takes_later_input_sql ++ ")";

pub fn retryingSql(comptime session: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM turn active JOIN model_call current ON current.operation_id=active.operation_id " ++
        "WHERE active.session_ref=" ++ session ++ " AND active.outcome_at=0 AND current.resolution_code IS NULL AND current.retry_due_at_ms IS NOT NULL)";
}

pub fn retryWaitSql(comptime column: []const u8, comptime session: []const u8) []const u8 {
    return "(SELECT max(waiting." ++ column ++ ") FROM turn waiting_turn JOIN model_call waiting ON waiting.operation_id=waiting_turn.operation_id " ++
        "WHERE waiting_turn.session_ref=" ++ session ++ " AND waiting_turn.outcome_at=0 AND waiting.resolution_code IS NULL AND " ++
        rules.render(store_schema.retryAllowanceOpen("waiting")) ++ " AND waiting.retry_due_at_ms IS NOT NULL AND NOT " ++ history_import_domain.importingSql(session) ++ ")";
}

const continuation_candidates = continuationCandidateSql("turn active @index(turn_open_operation)", "");
const continuation_columns = "SELECT " ++ rsql.session_head_columns ++ ",active.first_admission_id AS first_admission,active.input_cutoff AS cutoff,NULL AS next_admission,0 AS selected,0 AS session_retry,0 AS skills,0 AS message_bytes,0 AS message_parts,0 AS skill_bytes,active.turn_id";

fn continuationCandidateSql(comptime from: []const u8, comptime where: []const u8) []const u8 {
    return " FROM " ++ from ++ " JOIN session s ON s.session_ref=active.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "WHERE " ++ where ++ continuation_ready_sql ++ " AND " ++ admitsSql("active.session_ref", "s.provider") ++ " ORDER BY active.operation_id LIMIT 1";
}

pub const tool_continuation_selection = rsql.Read(.{
    .loop_debt = true,
    .sql = continuation_columns ++ continuation_candidates,
    .Args = struct {},
    .Row = Selection,
    .cardinality = .optional,
});

const tool_continuation_selection_in = rsql.Read(.{
    .sql = continuation_columns ++ continuationCandidateSql("turn active", "active.session_ref=?1 AND "),
    .Args = PickedSession,
    .Row = Selection,
    .cardinality = .optional,
});

const PickedSession = struct { session: []const u8 };

fn pickedSelection(heads: *const rsql.HeadsRead, kind: ModelAdmissionKind, gate: connection_pause.Gate, context: *const SelectedRow, found: store_access.Found) error{CorruptStore}!?Selection {
    if (!found.get()) return null;
    const head = heads.committed(&context.head.ref) orelse return error.CorruptStore;
    const queue: admission_rule.Queue = .{
        .oldest = if (context.waiting_id) |first| .{ .admission = first.get(), .retry = context.first_retry == first } else null,
        .second = rsql.Positive.optional(context.waiting_second),
        .count = context.waiting_count,
        .newest = rsql.Positive.optional(context.waiting_last) orelse 0,
        .retry = context.first_retry != null,
    };
    const chosen = try session_facts.chosen(.of(kind, &queue, rsql.Positive.optional(context.waiting_id)), gate, head) orelse return null;
    return .{
        .session = context.head,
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
    pub const pressure = pressure_oracle;
    pub const derive = insert_operation;
    pub const messages = project_messages;
    pub const skills = project_skills;
    pub const captures = project_agents_md;
    pub const instructions = project_instructions;

    heads: rsql.HeadsRead = .{},
    decoded: SelectedRow = undefined,
    context_found: store_access.Found = .missing,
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
        var keys: AdmissionRead.Args.Buffer = .{};
        keys.add(.{ .id = 0, .session = session.*, .continuation = kind == .tool_continuation });
        var text: ?StoredContext.Text = null;
        probe.decoded.context = &text;
        reader.readEach(AdmissionRead, keys.args(), 2, probe);
        try reader.run();
    }

    pub fn visit(probe: *Probe, row: *SelectedRow) bool {
        std.debug.assert(row == &probe.decoded and probe.context_found == .missing);
        probe.context_found = .found;
        return true;
    }

    pub fn answers(probe: *const Probe, kind: ModelAdmissionKind, gate: connection_pause.Gate) Answers {
        return .{ .plain = pickedSelection(&probe.heads, kind, gate, &probe.decoded, probe.context_found) catch @panic("the picked Session's head is damaged"), .statement = probe.statement };
    }
} else struct {};

const open_retry_sql = "o.resolved_at=0 AND " ++ rules.render(store_schema.retryAllowanceOpen("o"));

pub const retry_admission_page_rows: usize = 101;
const retry_admission_select_text = std.fmt.comptimePrint(
    "SELECT o.operation_id,o.retry_due_at_ms,@bytes(o.session_ref) AS session " ++
        "FROM model_call o @index(model_call_retry) JOIN session s ON s.session_ref=o.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "WHERE " ++ open_retry_sql ++ " " ++
        "AND o.retry_due_at_ms<=?1 AND o.operation_id>?2 AND " ++ admitsSql("o.session_ref", "s.provider") ++
        " ORDER BY o.operation_id LIMIT {d}",
    .{retry_admission_page_rows},
);
pub const DispatchPermit = attempt.DispatchPermit;

pub const Admissions = struct {
    out: []AttemptAdmission,
    len: usize = 0,

    pub fn add(self: *Admissions, admission: AttemptAdmission) void {
        self.out[self.len] = admission;
        self.len += 1;
    }

    pub fn items(self: Admissions) []AttemptAdmission {
        return self.out[0..self.len];
    }
};

fn messageCutoff(state: @import("../../session_state.zig").State, taken: u64) u64 {
    return if (state.queue) |queue| @max(queue.last, taken) else taken;
}

pub const AttemptAdmission = struct {
    permit: DispatchPermit,
    session: change_ring.Id,
    watch: ?attempt.Watch = null,
    opened_turn: bool = false,
    request_started: bool = false,
};

const latest_turn = rsql.Read(.{
    .sql = "SELECT current.purpose,current.resolution_code,current.operation_id,latest.outcome_code IS NULL AS active,latest.first_admission_id," ++ replay_wire.operationBindingSql("r") ++ "," ++ compaction_writer.hostWroteSql("current", null) ++ " AS host " ++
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
    .sql = "SELECT coalesce(min(m.admission_id),0) AS first FROM admission m @index(admission_session_order) WHERE m.session_ref=?1 AND " ++ queuedInputSql("?1") ++ " AND " ++ runnable_eligibility_sql,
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
    rule: ?ImageCostRule = null,

    pub fn imageCostRule(read: *const CompactionRead) ?ImageCostRule {
        return read.rule;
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
            .bytes => {
                read.rule = a.lane.host.servedSet().binding(read.provider.slice()).imageCostRule(read.model);
                a.read(context_bytes, read.bytes_args, &read.bytes);
            },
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
                if (!prepared.ready or prepared.rule != read.rule or prepared.cutoff != std.math.maxInt(i64) or prepared.boundary != read.boundary or !std.mem.eql(u8, &prepared.session, read.bytes_args.session) or
                    prepared.covered != read.bytes_args.covered or prepared.frontier != read.bytes_args.frontier or
                    prepared.results != read.bytes_args.results) return error.PartsPressureRequired;
                break :stage .compound_bytes;
            },
            .compound_bytes => stage: {
                const parts = pressure.?.total;
                read.facts.uncovered_bytes = try parts.correctedBytes(read.compound_bytes.uncovered_bytes);
                parts.apply(&read.facts, read.rule);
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

fn uncoveredBytesUsingSql(comptime session: []const u8, comptime usage_position: []const u8, comptime frontier: []const u8, comptime result_admission: []const u8, comptime cutoff: []const u8, comptime batch_first: ?[]const u8, comptime classify: bool) []const u8 {
    const pending_prefix = " AND m.admission_id<=" ++ cutoff;
    const pending_rule = if (batch_first) |first| "m.turn_id IS NULL AND m.admission_id>=" ++ first else queued_input_sql ++ " AND " ++ runnable_eligibility_sql;
    const aggregate = if (classify) "CASE WHEN @count_where(c.form<>0)=0 THEN coalesce(sum(c.byte_length),0) END" else "coalesce(sum(c.byte_length),0)";
    const later = "max(" ++ usage_position ++ "," ++ frontier ++ ")";
    const non_indexed_usage_filter = "i.session_position+0>" ++ usage_position;
    const terms = .{
        historyBytesSql(session, usage_position, aggregate),
        "(" ++ history_floor_domain.history_item_bytes_sql ++ " " ++
            "WHERE i.session_ref=" ++ session ++ " AND " ++ non_indexed_usage_filter ++ " AND i.session_position>=max(" ++ usage_position ++ "+1,coalesce((SELECT max(anchor.session_position) " ++
            "FROM model_call b @index(model_call_admission) LEFT JOIN model_output_item anchor @index(model_output_compaction_anchor) ON anchor.operation_id=b.operation_id AND anchor.session_ref=b.session_ref AND anchor.item_kind=" ++ compaction_writer.itemKindSql("b", null) ++ " " ++
            "WHERE b.session_ref=" ++ session ++ " AND b.purpose=1 AND " ++ store_schema.resolutionIs("b.resolution_code", .compacted) ++ " AND b.admission_position=" ++ frontier ++ "),0)))",
        "(SELECT coalesce(sum(c.byte_length),0) FROM model_call o @sqlite_index(model_call_context_history) " ++
            "CROSS JOIN model_output_item tool_call ON tool_call.operation_id=o.operation_id AND tool_call.session_ref=o.session_ref AND tool_call.item_kind=3 " ++
            content_domain.Field.joinStored("c", "tool_call.rejection_content_id") ++ "WHERE o.session_ref=" ++ session ++ " AND o.admission_position>=" ++ result_admission ++ " " ++
            "AND " ++ store_schema.oneOf("o.resolution_code", &accepted_resolutions) ++ " AND tool_call.acceptance_position>" ++ later ++ ")",
        "((SELECT " ++ aggregate ++ " FROM action_operation a " ++ content_domain.Field.joinStored("c", "a.background_content_id") ++
            "WHERE a.session_ref=" ++ session ++ " AND a.background_position>" ++ later ++ ") + " ++
            "(SELECT " ++ aggregate ++ " FROM action_operation a " ++ content_domain.Field.joinStored("c", "a.resolution_content_id") ++
            "WHERE a.session_ref=" ++ session ++ " AND a.background_position IS NULL AND a.acceptance_position>" ++ later ++ "))",
        "(SELECT " ++ aggregate ++ " FROM admission m @index(admission_session_order) " ++ content_domain.Field.joinStored("c", "m.content_id") ++
            "WHERE m.session_ref=" ++ session ++ pending_prefix ++ " AND m.source_kind IS NOT NULL AND " ++ pending_rule ++ ")",
        "(SELECT coalesce(sum(c.byte_length),0) FROM admission m @index(admission_session_order) CROSS JOIN context_capture k ON k.admission_id=m.admission_id AND k.session_ref=m.session_ref " ++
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
    "base.history_floor AS base_floor," ++ replay_wire.operationBindingAsSql("base_revision", "base") ++ "," ++ compaction_writer.hostWroteSql("base", null) ++ " AS base_host";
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
    return "SELECT active.session_ref AS session FROM turn active JOIN model_call current ON current.operation_id=active.operation_id " ++
        "WHERE " ++ scope ++ "active.outcome_at=0 AND " ++ continues_flag_sql ++ "<>" ++
        "(CASE WHEN " ++ continues_without_input_sql ++ " THEN 1 ELSE 0 END) LIMIT 1";
}

const Disagrees = struct { session: change_ring.Id };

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

const projection_base = "WITH bases AS (SELECT DISTINCT batch.session AS session,batch.turn_id AS turn_id,batch.position_base AS position_base," ++
    "coalesce((SELECT e.entry_ordinal FROM conversation_entry e WHERE e.session_ref=batch.session ORDER BY e.session_ref DESC,e.entry_ordinal DESC LIMIT 1),0) AS last_ordinal,";

const catalog_provider_sql = "@catalog_provider(s.provider)";
const catalog_columns_sql = model_facts_domain.coversSql("catalog", catalog_provider_sql) ++ " AS catalog_known," ++
    "catalog_fact.context_window AS catalog_context_window,catalog_fact.output_limit AS catalog_output_limit";
const catalog_join_sql = "LEFT JOIN store catalog ON catalog.slot=1 " ++
    "LEFT JOIN provider_model_fact catalog_fact ON catalog_fact.provider=" ++ catalog_provider_sql ++
    " AND catalog_fact.model_id=s.model AND catalog_fact.generation=catalog.catalog_generation";

fn factsColumnsSql(comptime session: []const u8) []const u8 {
    return "s.revision,s.provider,(SELECT r.codec FROM session_revision r WHERE r.session_ref=s.session_ref AND r.revision=s.revision) AS codec,s.model,s.compaction_trigger,s.output_reservation," ++ configuration_domain.reasoningEffortOverrideSql("s") ++ " AS reasoning_effort," ++
        configuration_domain.previousReasoningEffortSql("s") ++ " AS previous_reasoning_effort," ++
        compaction_writer.hostCompactsSql("s.session_ref", "s.revision") ++ " AS host_compacts," ++
        @import("tool_set.zig").modeSql("s") ++ " AS tool_mode,s.tool_set_id,s.loaded_tool_set_id,offer_lane.app_tool_set_id AS app_tool_set_id,coalesce(catalog.host_tool_set_id,0) AS host_tool_set_id,s_state.offer_key,s_state.offer_set," ++
        (if (@import("builtin").is_test) tool_offer.stale_sql else "0") ++ " AS offer_stale," ++
        "latest.turn_id AS latest_turn,latest.outcome_code IS NULL AS latest_active,latest.first_admission_id AS latest_first," ++
        "current.operation_id AS latest_operation,current.purpose AS latest_compaction,current.resolution_code AS latest_resolution," ++ replay_wire.operationBindingAsSql("latest_revision", "latest") ++ "," ++
        compaction_writer.hostWroteSql("current", null) ++ " AS latest_host," ++
        operation_effort.choiceRevisionSql("s") ++ " AS effort_source_revision," ++
        session_facts.instructionsBytesSql("r.session_ref=" ++ session ++ " AND r.revision=1") ++ " AS baseline_instructions_bytes," ++
        "s_state.history_entry_bytes,s_state.history_entry_parts,s_state.history_item_bytes,s_state.history_result_bytes,s_state.history_result_parts," ++
        "s_state.effort_binding,s_state.effort_revision,s_state.effort_first,s_state.effort_last,s_state.effort_override," ++
        catalog_columns_sql;
}

fn factsJoinsSql(comptime session: []const u8) []const u8 {
    return tool_offer.lane_join_sql ++ "LEFT JOIN turn latest ON latest.session_ref=" ++ session ++ " AND latest.turn_id=(SELECT t.turn_id FROM turn t @index(turn_session_latest) " ++
        "WHERE t.session_ref=" ++ session ++ " ORDER BY t.session_ref,t.turn_id DESC LIMIT 1) " ++
        "LEFT JOIN model_call current ON current.session_ref=" ++ session ++ " AND current.operation_id=latest.operation_id " ++
        "LEFT JOIN session_revision latest_revision ON latest_revision.session_ref=current.session_ref AND latest_revision.revision=current.settings_revision " ++
        catalog_join_sql ++ history_floor_domain.inherited_joins_sql;
}

fn contextCtesSql(comptime scope: []const u8) []const u8 {
    const session = "context.session_ref";
    const boundary = "context.boundary";
    return "context_session AS (" ++ scope ++ ")," ++ baseCteSql(session, boundary) ++ ",since AS (SELECT " ++ changedSinceBaseSql(session, boundary) ++ " AS changed FROM context_session context),latest_usage AS (" ++ latestUsageSql("(SELECT session_ref FROM context_session)", .{ .provider = "(SELECT provider FROM context_session)", .codec = "(SELECT codec FROM context_session)", .model = "(SELECT model FROM context_session)" }) ++ ")," ++
        "measured AS (SELECT since.changed," ++ base_columns_sql ++
        ",saved.uncached,saved.cache_read,saved.cache_write,saved.output,saved.usage_position,saved.result_admission,saved.usage_floor," ++
        "usage_base.admission_position AS usage_base_position," ++
        "usage_base.history_floor AS usage_base_floor," ++ replay_wire.operationBindingAsSql("usage_revision", "usage_base") ++ "," ++ compaction_writer.hostWroteSql("usage_base", null) ++ " AS usage_base_host " ++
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
    .sql = "WITH " ++ contextCtesSql("SELECT @operand(session.session_ref,?1) AS session_ref,?2 AS boundary,@operand(session.provider,?3) AS provider,@operand(session.model,?4) AS model,@operand(session_revision.codec,?5) AS codec") ++ " SELECT ?4 AS model," ++ context_columns_sql ++ " FROM measured",
    .Args = struct { session: []const u8, boundary: u64, provider: connection.Name, model: []const u8, codec: provider_name.Codec },
    .Row = ContextRow,
    .cardinality = .one,
});

const SelectedRow = struct {
    id: u64,
    head: rsql.SessionHead,
    revision: rsql.Positive,
    provider: connection.Name,
    codec: provider_name.Codec,
    model: Bounded(model_capability.max_model_bytes),
    compaction_trigger: ?rsql.Positive,
    output_reservation: ?u64,
    reasoning_effort: ?model_capability.ReasoningEffort,
    previous_reasoning_effort: ?model_capability.ReasoningEffort,
    host_compacts: bool,
    tool_mode: u8,
    tool_set_id: rsql.Positive,
    loaded_tool_set_id: ?rsql.Positive,
    app_tool_set_id: ?rsql.Positive,
    host_tool_set_id: u64,
    offer_key: u64,
    offer_set: u64,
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
    context: *?StoredContext.Text,
    waiting_id: ?rsql.Positive,
    waiting_last: ?rsql.Positive,
    waiting_count: u64,
    first_retry: ?rsql.Positive,
    waiting_second: ?rsql.Positive,
    waiting_skills: u64,
    after_prepared: ?rsql.Positive,
    history_floor: ?rsql.Positive,
    inherited_provider: ?connection.Name,
    inherited_codec: ?provider_name.Codec,
    inherited_model: ?Bounded(model_capability.max_model_bytes),
    inherited_host: bool,

    fn inheritedFloor(row: *const SelectedRow, request: replay_binding.Binding) ?u64 {
        const floor = row.history_floor orelse return null;
        const producer = replay_wire.bindingOf(replay_wire.wireOf(row.inherited_provider.?, row.inherited_codec.?), row.inherited_model.?.slice());
        if (!replay_recipe.Base.replays(if (row.inherited_host) .host else .provider, producer, request)) return null;
        return floor.get();
    }
};

test "admission inherits only a floor the request can replay" {
    const producer: StoredContext.Binding = .{ .provider = connection.Name.parse("codex").?, .codec = .@"openai-responses/2", .model = try .from("model-a") };
    var other = producer;
    other.model = try .from("model-b");
    var row: SelectedRow = undefined;
    row.history_floor = null;
    try std.testing.expectEqual(null, row.inheritedFloor(producer.of()));
    row.history_floor = .of(7);
    row.inherited_provider = producer.provider;
    row.inherited_codec = producer.codec;
    row.inherited_model = producer.model;
    row.inherited_host = false;
    try std.testing.expectEqual(@as(?u64, 7), row.inheritedFloor(producer.of()));
    try std.testing.expectEqual(null, row.inheritedFloor(other.of()));
    row.inherited_host = true;
    try std.testing.expectEqual(@as(?u64, 7), row.inheritedFloor(other.of()));
}

fn selectedColumnsSql(comptime session: []const u8, comptime waiting: []const u8, comptime after: []const u8) []const u8 {
    return rsql.session_head_columns ++ "," ++ factsColumnsSql(session) ++ ",s_state.context," ++ waiting ++ "," ++
        after ++ " AS after_prepared," ++ history_floor_domain.inherited_columns_sql;
}

fn waitingFromSql(comptime session: []const u8) []const u8 {
    return " FROM session_state q CROSS JOIN admission m @index(admission_session_order) ON @range_eq(m.session_ref,q.session_ref) AND m.turn_id IS NULL AND m.admission_id>=q.queue_first WHERE q.session_ref=" ++ session;
}

const waiting_from_sql = waitingFromSql("s_state.session_ref");
const keyed_waiting_sql = "queued.admission_id AS waiting_id," ++
    "CASE WHEN next_input.admission_id IS NULL THEN queued.admission_id ELSE (SELECT max(m.admission_id)" ++ waiting_from_sql ++ ") END AS waiting_last," ++
    "CASE WHEN queued.admission_id IS NULL THEN 0 WHEN next_input.admission_id IS NULL THEN 1 ELSE (SELECT count(m.admission_id)" ++ waiting_from_sql ++ ") END AS waiting_count," ++
    "CASE WHEN queued.retry_turn_id IS NOT NULL THEN queued.admission_id WHEN next_input.admission_id IS NOT NULL THEN (SELECT min(m.admission_id)" ++ waiting_from_sql ++ " AND m.retry_turn_id IS NOT NULL) END AS first_retry," ++
    "next_input.admission_id AS waiting_second," ++
    "(SELECT coalesce(sum((SELECT count(*) FROM context_capture captured WHERE captured.admission_id=m.admission_id AND captured.session_ref=m.session_ref)),0)" ++ waiting_from_sql ++ ") AS waiting_skills";

const AdmissionRead = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT k.id," ++ selectedColumnsSql("s.session_ref", keyed_waiting_sql, "CASE WHEN k.prepared_cutoff IS NOT NULL THEN (SELECT min(m.admission_id)" ++ waiting_from_sql ++ " AND m.admission_id>k.prepared_cutoff) END") ++
        " FROM @rows(?1) k JOIN session s ON s.session_ref=k.session JOIN session_state s_state ON s_state.session_ref=s.session_ref" ++
        " LEFT JOIN admission queued ON queued.session_ref=s.session_ref AND queued.admission_id=(SELECT m.admission_id" ++ waiting_from_sql ++ " ORDER BY m.admission_id LIMIT 1)" ++
        " LEFT JOIN admission next_input ON next_input.session_ref=s.session_ref AND next_input.admission_id=(SELECT m.admission_id" ++ waiting_from_sql ++ " AND m.admission_id>queued.admission_id AND k.continuation=0 ORDER BY m.admission_id LIMIT 1)" ++ factsJoinsSql("s.session_ref"),
    .Args = rsql.RowList(struct { id: u64, session: change_ring.Id, prepared_cutoff: ?u64 = null, continuation: bool = false }),
    .Row = SelectedRow,
    .cardinality = .each,
});

const report_batch = queue_boundary ++ ", batch AS (SELECT " ++ batch_end ++ " AS cutoff FROM admission m @index(admission_session_order) " ++
    "WHERE m.session_ref=?1 AND " ++ queued_input_sql ++ " ORDER BY m.admission_id LIMIT 1) ";
const report_cutoff = "(SELECT cutoff FROM batch)";

const context_bytes = rsql.Read(.{
    .sql = report_batch ++ "SELECT " ++ uncoveredBytesUsingSql("?1", "?2", "?3", "?4", report_cutoff, null, true) ++ " AS uncovered_bytes",
    .Args = struct { session: []const u8, covered: u64, frontier: u64, results: u64 },
    .Row = struct { uncovered_bytes: ?u64 },
    .cardinality = .one,
});
pub const context_bytes_sql = context_bytes.sql;

const context_compound_bytes = rsql.Read(.{
    .sql = report_batch ++ "SELECT " ++ uncoveredBytesUsingSql("?1", "?2", "?3", "?4", report_cutoff, null, false) ++ " AS uncovered_bytes",
    .Args = context_bytes.Args,
    .Row = struct { uncovered_bytes: u64 },
    .cardinality = .one,
});
pub const context_compound_bytes_sql = context_compound_bytes.sql;

const pressure_pending_bound = rsql.Read(.{
    .loop_debt = true,
    .sql = report_batch ++ "SELECT coalesce(max(m.admission_id),0) AS cutoff FROM admission m @index(admission_session_order) WHERE m.session_ref=?1 AND " ++ queued_input_sql ++ " AND m.admission_id<=" ++ report_cutoff,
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
        "WHERE m.session_ref=?1 AND m.turn_id IS NULL AND m.admission_id>max(?2,coalesce((" ++ @import("command.zig").session_stop_cutoff_sql ++ "),0)) AND m.admission_id<=?3 AND m.source_kind IS NOT NULL ORDER BY m.admission_id LIMIT 16",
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

    fn correctedBytes(self: PartsPressure, raw: u64) error{CorruptStore}!u64 {
        if (raw < self.manifest_bytes) return error.CorruptStore;
        return raw - self.manifest_bytes +| self.text_bytes;
    }

    fn apply(self: PartsPressure, facts: *turn_policy.CompactionFacts, image_rule: ?ImageCostRule) void {
        facts.unknown_images = self.unknown_images;
        if (image_rule) |rule| switch (rule) {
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
        rule: ?ImageCostRule = null,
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

        pub fn initReport(self: *Read, span: Coverage, boundary: u64, rule: ?ImageCostRule) void {
            self.deinit();
            self.init(span.session, span.covered, span.frontier, span.results, std.math.maxInt(i64));
            self.boundary = boundary;
            self.rule = rule;
        }

        pub fn deinit(self: *Read) void {
            if (self.cursor) |mapped| mapped.unmap();
            self.cursor = null;
        }

        pub fn coverage(self: *const Read) Coverage {
            return .{ .session = &self.session, .covered = self.covered, .frontier = self.frontier, .results = self.results };
        }

        pub fn step(self: *Read, a: anytype) !bool {
            const next = try self.queueStep(a);
            switch (next) {
                .bound, .page, .rows => try store_access.runAs(a, error.CorruptStore),
                .raw, .local => {},
            }
            self.received(next);
            return self.ready;
        }

        pub const Step = enum { bound, page, rows, raw, local };

        pub fn received(self: *Read, next: Step) void {
            switch (next) {
                .bound => self.pending_cutoff = self.bound.cutoff,
                .page => {
                    self.row = 0;
                    self.loaded = true;
                    if (self.rows.len == 0) self.finishPage();
                },
                .raw, .rows, .local => {},
            }
        }

        pub fn queueStep(self: *Read, a: anytype) !Step {
            if (self.ready) return .local;
            if (self.pending_cutoff == null) {
                a.read(pressure_pending_bound, .{ .session = &self.session }, &self.bound);
                return .bound;
            }
            if (!self.loaded) {
                switch (self.stream) {
                    .history => a.read(pressure_history, .{ .session = &self.session, .after = self.after, .cutoff = self.cutoff, .boundary = self.boundary }, &self.rows),
                    .results => a.read(pressure_results, .{ .session = &self.session, .after = self.after, .boundary = self.boundary }, &self.rows),
                    .pending => a.read(pressure_pending, .{ .session = &self.session, .after = self.after, .cutoff = self.pending_cutoff.? }, &self.rows),
                }
                return .page;
            }
            const row = &self.rows.items[self.row];
            const found = try row.weighed() orelse {
                self.finishRow(row.position);
                return .local;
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
                .raw => return .raw,
                .rows => return .rows,
                .certified => {},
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
            return .local;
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

        pub fn owner(read: *const Read) *const change_ring.Id {
            return &read.session;
        }
    };
};

pub const AdmissionPreparation = struct {
    kind: ?ModelAdmissionKind = null,
    phase: enum { idle, weighing, ready } = .idle,
    read: PartsPressure.Read = undefined,
    selection: Selection = undefined,
    revision: u64 = 0,
    latest_operation: ?u64 = null,
    latest_active: bool = false,
    resolution: ?Bounded(outcome_code.max_bytes) = null,
    floor: ?@import("../../os/pages.zig").Mapped(history_floor_domain.Preparation) = null,
    floor_operation: u64 = 0,
    floor_session: change_ring.Id = undefined,
    measuring: ?PressureKey = null,
    freezing: ?tool_offer.Offered = null,
    target: ?change_ring.Id = null,
    measurement: ?Measurement = null,
    chosen: ?AdmitModel.ChosenFloor = null,
    floor_revision: u64 = 0,
    offer: tool_offer.Stored = .{},

    pub fn next(self: *const AdmissionPreparation) enum { idle, pressure, floor, dropped, measure, freeze } {
        if (self.freezing != null) return .freeze;
        if (self.measuring != null) return .measure;
        if (self.phase == .weighing) return .pressure;
        if (self.floor) |floor| if (self.chosen == null) return if (floor.value.ready) .dropped else .floor;
        return .idle;
    }

    pub fn frozen(self: *AdmissionPreparation, result: anyerror!tool_offer.Stored) !void {
        self.offer = try result;
        self.freezing = null;
    }

    pub fn prepareFloor(self: *AdmissionPreparation, operation: u64) !void {
        if (self.floor) |mapped| mapped.value.deinit() else self.floor = try @import("../../os/pages.zig").Mapped(history_floor_domain.Preparation).map();
        self.floor.?.value.init(operation);
        self.chosen = null;
    }

    pub fn deferPick(self: *AdmissionPreparation, member: *AdmitModel.Input, answer: *const AdmitModel.Group.Answer, entry: ?*const store_core.Entry) !?AdmitModel.Pass {
        if (self.target) |target| if (!std.mem.eql(u8, &target, &member.session)) self.deinit();
        switch (answer.verdict.deferred) {
            .pressure => |candidate| self.capture(member.kind, candidate),
            .floor => |key| {
                const operation = key.operation;
                self.floor_operation = operation;
                self.floor_revision = key.revision;
                self.floor_session = member.session;
                if (entry) |e| {
                    member.floor = try AdmitModel.chooseFloor(e, operation, self);
                    return null;
                }
                try self.prepareFloor(operation);
            },
            .measure => |key| if (entry) |e| {
                self.measurement = try key.read(e);
                member.measurement = &self.measurement.?;
                return null;
            } else {
                self.measuring = key;
            },
            .offer => |offered| {
                if (entry != null) return .{ .next = .{ .freeze = .{ .session = member.session, .offered = offered } } };
                self.freezing = offered;
            },
        }
        self.target = member.session;
        self.kind = member.kind;
        return .{ .done = 0 };
    }

    pub const Query = struct {
        pub const rounds = transition.rounds(.{ .fields = .{ .branch, error.CorruptStore }, .window = .{.raw} });
        pub const round_budget = 0;
        pub const begin: ?rounds.At = null;
        pub const commit: transition.Commit = .none;
        pub const Result = void;
        pub const Ordinary = store_core.Ordinary.none;

        prep: *AdmissionPreparation,
        pending: history_floor_domain.ReadStep = .local,
        pressure: PartsPressure.Read.Step = .local,
        measured: context_bytes.Result = undefined,
        dropped: history_floor_domain.DroppedEntries = .{},

        pub fn step(q: *Query, r: *transition.Round(Query), ran: ?rounds.At) !transition.Next(Query) {
            const prep = q.prep;
            const work = prep.next();
            if (ran == null) {
                q.pending = switch (work) {
                    .pressure => blk: {
                        q.pressure = try prep.read.queueStep(r);
                        break :blk switch (q.pressure) {
                            .raw => .raw,
                            .local => .local,
                            else => .rows,
                        };
                    },
                    .floor => try prep.floor.?.value.queue(r),
                    .dropped => blk: {
                        const room = prep.floor.?.value.prepared.?.room orelse return error.CorruptStore;
                        q.dropped.queue(r, prep.floor_operation, room);
                        break :blk .rows;
                    },
                    .measure => blk: {
                        prep.measuring.?.queue(r, &q.measured);
                        break :blk .rows;
                    },
                    else => unreachable,
                };
                switch (q.pending) {
                    .raw => return .{ .round = .window },
                    .local => {},
                    else => return .{ .round = .fields },
                }
            }
            switch (work) {
                .pressure => {
                    prep.read.received(q.pressure);
                    if (prep.read.ready) prep.phase = .ready;
                },
                .floor => {
                    const floor = prep.floor.?.value;
                    floor.accept(q.pending);
                },
                .dropped => {
                    prep.chosen = .{ .operation = prep.floor_operation, .choice = prep.floor.?.value.prepared.?.room.?.choice, .dropped = q.dropped.dropped() };
                },
                .measure => {
                    prep.measurement = .{ .key = prep.measuring.?, .bytes = q.measured.uncovered_bytes };
                    prep.measuring = null;
                },
                else => unreachable,
            }
            return .{ .done = {} };
        }
    };

    pub fn owner(self: *const AdmissionPreparation) change_ring.Id {
        if (self.target) |target| return target;
        std.debug.assert(self.pending());
        return if (self.floor != null) self.floor_session else self.read.session;
    }

    pub fn init(self: *AdmissionPreparation) void {
        self.kind = null;
        self.phase = .idle;
        self.floor = null;
        self.floor_operation = 0;
        self.target = null;
        self.measuring = null;
        self.freezing = null;
        self.measurement = null;
        self.chosen = null;
        self.offer = .{};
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
        return self.phase != .idle or self.floor != null;
    }

    pub fn pendingReady(self: *const AdmissionPreparation) bool {
        return self.pending() and switch (self.next()) {
            .idle, .dropped => true,
            else => false,
        };
    }

    fn capture(self: *AdmissionPreparation, kind: ModelAdmissionKind, candidate: AdmitModel.Candidate) void {
        self.deinit();
        self.kind = kind;
        self.selection = candidate.selection;
        self.revision = candidate.revision;
        self.latest_operation = candidate.latest_operation;
        self.latest_active = candidate.latest_active;
        self.resolution = candidate.resolution;
        self.read.init(&self.selection.session.ref, candidate.covered, candidate.frontier, candidate.results, self.selection.cutoff.get());
        self.read.boundary = self.selection.session.next_position.get();
        self.read.rule = candidate.rule;
        self.phase = .weighing;
    }

    fn matches(self: *const AdmissionPreparation, kind: ModelAdmissionKind, selection: *const Selection, facts: *const SelectedRow, coverage: PartsPressure.Coverage, rule: ?ImageCostRule) bool {
        if (self.phase == .idle or self.kind != kind or self.read.rule != rule) return false;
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

const PressureKey = struct {
    session: change_ring.Id,
    covered: u64,
    frontier: u64,
    results: u64,
    cutoff: u64,
    first: u64,
    prepared: bool = false,

    fn queue(key: *const PressureKey, reader: anytype, result: *context_bytes.Result) void {
        const args: candidate_bytes.Args = .{ .session = &key.session, .covered = key.covered, .frontier = key.frontier, .results = key.results, .cutoff = key.cutoff, .first = key.first };
        if (key.prepared) reader.read(prepared_bytes, args, result) else reader.read(candidate_bytes, args, result);
    }

    fn read(key: *const PressureKey, entry: *const store_core.Entry) !Measurement {
        var reader = store_access.Access(.read, error{}).open(entry);
        defer reader.deinit();
        var result: context_bytes.Result = undefined;
        key.queue(&reader, &result);
        try reader.run();
        return .{ .key = key.*, .bytes = result.uncovered_bytes };
    }
};

const Measurement = struct { key: PressureKey, bytes: ?u64 };

const candidate_bytes = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ uncoveredBytesUsingSql("?1", "?2", "?3", "?4", "?5", "?6", true) ++ " AS uncovered_bytes",
    .Args = struct { session: []const u8, covered: u64, frontier: u64, results: u64, cutoff: u64, first: u64 },
    .Row = context_bytes.Row,
    .cardinality = .one,
});

const prepared_bytes = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ uncoveredBytesUsingSql("?1", "?2", "?3", "?4", "?5", "?6", false) ++ " AS uncovered_bytes",
    .Args = candidate_bytes.Args,
    .Row = context_bytes.Row,
    .cardinality = .one,
});

const pressure_oracle = rsql.Write(.{
    .sql = "UPDATE session_state SET state_version=state_version FROM @rows(?1) batch WHERE session_state.session_ref=batch.session AND EXISTS(SELECT 1 FROM session touched_oracle WHERE touched_oracle.session_ref=batch.session) AND @same(" ++
        uncoveredBytesUsingSql("batch.session", "batch.covered", "batch.frontier", "batch.results", "batch.cutoff", "batch.first", true) ++ ",batch.uncovered)",
    .Args = rsql.RowList(struct { session: change_ring.Id, covered: u64, frontier: u64, results: u64, uncovered: ?u64, cutoff: u64, first: u64 }),
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

test "pressure checks seek the compaction base by Session and admission position on MySQL" {
    inline for (.{ context_bytes, context_compound_bytes, candidate_bytes, prepared_bytes, pressure_oracle }) |S| {
        const sql = comptime S.mysql.prepared();
        try std.testing.expect(std.mem.indexOf(u8, sql, "FROM model_call b FORCE INDEX (model_call_admission)") != null);
    }
}

fn historyTotals(facts: *const SelectedRow) history_totals.Totals {
    return .{
        .entry = facts.history_entry_bytes,
        .entry_parts = facts.history_entry_parts,
        .item = facts.history_item_bytes,
        .result = facts.history_result_bytes,
        .result_parts = facts.history_result_parts,
    };
}

pub const candidate_bytes_sql = candidate_bytes.sql;

const insert_turn = rsql.Write(.{
    .sql = "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_content_id) " ++
        "SELECT batch.turn_id,batch.session,batch.first_admission,batch.cutoff,batch.operation_id,NULL,NULL FROM @rows(?1) batch",
    .Args = rsql.RowList(struct { turn_id: u64, session: change_ring.Id, first_admission: u64, cutoff: u64, operation_id: u64 }),
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const continue_turn = rsql.Write(.{
    .sql = "UPDATE turn SET input_cutoff=batch.cutoff,operation_id=batch.operation_id FROM @rows(?1) batch WHERE turn.turn_id=batch.turn_id AND turn.session_ref=batch.session AND outcome_code IS NULL",
    .Args = rsql.RowList(struct { turn_id: u64, cutoff: u64, operation_id: u64, session: change_ring.Id }),
    .expect = .{ .counted = .{ .otherwise = error.SelectionChanged } },
});

pub const bind_admissions = rsql.Write(.{
    .loop_debt = true,
    .sql = "UPDATE admission @index(admission_session_order) SET turn_id=batch.turn_id FROM @rows(?1) batch WHERE @range_eq(admission.session_ref,batch.session) AND admission.turn_id IS NULL AND admission_id>=batch.first_admission AND admission_id<=batch.cutoff",
    .Args = rsql.RowList(struct { turn_id: u64, session: change_ring.Id, first_admission: u64, cutoff: u64 }),
    .expect = .{ .counted = .{ .otherwise = error.SelectionChanged } },
});

const entry_columns = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_kind," ++
    "source_revision,source_operation_id,content_id,recorded_at) ";

const project_messages = rsql.Write(.{
    .loop_debt = true,
    .sql = entry_columns ++ projection_base ++ "batch.first_admission AS first_admission FROM @rows(?1) batch)," ++
        "numbered AS (SELECT b.session AS session,b.turn_id,b.position_base,b.last_ordinal,m.admission_id,m.source_kind,m.content_id," ++
        "coalesce(sum(1+(SELECT @count_where(k.session_ref=m.session_ref) FROM context_capture k WHERE k.admission_id=m.admission_id)) " ++
        "OVER (PARTITION BY b.session ORDER BY m.admission_id ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING),0) AS prior_entries " ++
        "FROM bases b CROSS JOIN admission m ON m.session_ref=b.session AND m.turn_id=b.turn_id AND m.admission_id>=b.first_admission AND m.source_kind IS NOT NULL) " ++
        "SELECT n.session,n.last_ordinal+1+n.prior_entries,n.position_base+n.prior_entries,1,n.turn_id,n.admission_id,n.source_kind,NULL,NULL,n.content_id,@now FROM numbered n",
    .Args = rsql.RowList(struct { session: change_ring.Id, turn_id: u64, position_base: u64, first_admission: u64 }),
    .expect = .{ .counted = .{ .otherwise = error.ProjectionFailed } },
});

test "SQL for a single admission binds the same Session and position as the set" {
    const turn = comptime rsql.sqliteOne(insert_turn).?;
    try std.testing.expect(std.mem.indexOf(u8, turn, "VALUES( ?1,?2,?3,?4,?5,NULL,NULL") != null);
    const messages = comptime rsql.sqliteOne(project_messages).?;
    try std.testing.expect(std.mem.indexOf(u8, messages, "FROM (SELECT CAST(?1 AS TEXT) AS session,?2 AS turn_id,?3 AS position_base,") != null);
    try std.testing.expect(std.mem.indexOf(u8, project_messages.sql, "CAST(json_extract(value,'$[0]') AS TEXT) AS session") != null);
    try std.testing.expect(std.mem.indexOf(u8, messages, "?4 AS first_admission) batch") != null);
    try std.testing.expect(comptime rsql.sqliteOne(project_skills) == null);
}

/// MySQL: with stale statistics, reading k.content_id here scans all captures per owner.
/// The admission index covers the primary key used to fetch each matching body.
const project_skills = rsql.Write(.{
    .loop_debt = true,
    .sql = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_skill_admission_id,source_skill_position,content_id,recorded_at) " ++
        "SELECT batch.session,owner.entry_ordinal+k.position,owner.session_position+k.position,4,batch.turn_id,k.admission_id,k.position,(SELECT body.content_id FROM context_capture body WHERE body.session_ref=k.session_ref AND body.sequence=k.sequence),@now " ++
        "FROM @rows(?1) batch CROSS JOIN admission m ON m.session_ref=batch.session CROSS JOIN conversation_entry owner ON owner.session_ref=m.session_ref AND owner.source_admission_id=m.admission_id CROSS JOIN context_capture k ON k.admission_id=m.admission_id AND coalesce(k.session_ref=m.session_ref,0) " ++
        "WHERE m.turn_id=batch.turn_id AND m.admission_id>=batch.first_admission ORDER BY m.admission_id,k.position",
    .Args = rsql.RowList(struct { session: change_ring.Id, turn_id: u64, first_admission: u64 }),
    .expect = .{ .counted = .{ .otherwise = error.ProjectionFailed } },
});

const project_agents_md = agents_md_domain.project(projection_base);

const project_instructions = rsql.Write(.{
    .loop_debt = true,
    .sql = entry_columns ++ projection_base ++ "batch.revision AS revision," ++
        "coalesce((SELECT e.source_revision FROM conversation_entry e WHERE e.session_ref=batch.session ORDER BY e.session_ref DESC,e.source_revision DESC LIMIT 1),1) AS applied FROM @rows(?1) batch) " ++
        "SELECT b.session,b.last_ordinal+row_number() OVER (PARTITION BY b.session ORDER BY r.revision)," ++
        "b.position_base+row_number() OVER (PARTITION BY b.session ORDER BY r.revision)-1,2,b.turn_id,NULL,NULL,r.revision,NULL,r.instructions_content_id,@now " ++
        "FROM bases b CROSS JOIN session_revision r ON " ++ session_facts.instructionsAfterSql("b.session", "b.applied") ++ " AND r.revision<=b.revision ORDER BY r.revision",
    .Args = rsql.RowList(struct { session: change_ring.Id, turn_id: u64, position_base: u64, revision: u64 }),
    .expect = .{ .counted = .{ .otherwise = error.InstructionSelectionFailed } },
});

const inserted_effort = operation_effort.Derived("selected_revision", "batch.position", "batch.history_floor", "batch.reasoning_effort");

const insert_operation = rsql.Write(.{
    .loop_debt = true,
    .sql = "INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff," ++
        "admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,history_floor,history_level,history_dropped,attempt_ordinal,retry_due_at_ms,attempt_at,tool_set_id,context_window,output_limit,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override,import_ordinal,starting_effort) " ++
        "SELECT batch.operation_id,batch.turn_id,batch.session,batch.revision,batch.cutoff,batch.position,batch.compaction,batch.compaction_trigger,batch.output_reservation,batch.reasoning_effort,batch.history_floor,batch.history_level,batch.history_dropped,1,0,@now,batch.tool_set_id," ++
        "batch.context_window,batch.output_limit," ++
        inserted_effort.source_revision ++ "," ++ inserted_effort.previous ++ "," ++ inserted_effort.openingUpdate("batch.import_ordinal", "selected_state.context_base_operation") ++ "," ++ inserted_effort.override ++ ",batch.import_ordinal," ++
        inserted_effort.starting ++ " " ++
        "FROM @rows(?1) batch JOIN session_revision selected_revision ON selected_revision.session_ref=batch.session AND selected_revision.revision=batch.revision " ++
        "JOIN session_state selected_state ON selected_state.session_ref=selected_revision.session_ref",
    .Args = rsql.RowList(struct {
        operation_id: u64,
        turn_id: u64,
        session: change_ring.Id,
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
        import_ordinal: ?u64,
    }),
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const reseed_effort = rsql.Write(.{
    .loop_debt = true,
    .sql = "UPDATE session_state SET effort_binding=batch.binding,effort_revision=coalesce((SELECT inserted.effort_source_revision FROM model_call inserted WHERE inserted.operation_id=batch.operation_id AND inserted.session_ref=batch.session),0)," ++
        "effort_last=(SELECT inserted.reasoning_effort FROM model_call inserted WHERE inserted.operation_id=batch.operation_id AND inserted.session_ref=batch.session)," ++
        "effort_override=" ++ operation_effort.sourceOverrideSql("session_state.session_ref", "(SELECT inserted.effort_source_revision FROM model_call inserted WHERE inserted.operation_id=batch.operation_id AND inserted.session_ref=batch.session)") ++ "," ++
        "effort_first=(SELECT inserted.starting_effort FROM model_call inserted WHERE inserted.operation_id=batch.operation_id AND inserted.session_ref=batch.session) " ++
        "FROM @rows(?1) batch WHERE session_state.session_ref=batch.session",
    .Args = rsql.RowList(struct { session: change_ring.Id, operation_id: u64, binding: ?u64 }),
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const insert_known_operation = rsql.Write(.{
    .sql = "INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff," ++
        "admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,history_floor,history_level,history_dropped,attempt_ordinal,retry_due_at_ms,attempt_at,tool_set_id,context_window,output_limit,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override,import_ordinal,starting_effort) " ++
        "SELECT batch.operation_id,batch.turn_id,batch.session,batch.revision,batch.cutoff,batch.position,batch.compaction,batch.compaction_trigger,batch.output_reservation,batch.reasoning_effort,batch.history_floor,batch.history_level,batch.history_dropped,1,0,@now,batch.tool_set_id,batch.context_window,batch.output_limit,batch.effort_source_revision,batch.previous_reasoning_effort,batch.effort_update,batch.previous_effort_override,batch.import_ordinal,batch.starting_effort FROM @rows(?1) batch",
    .Args = rsql.RowList(struct {
        operation_id: u64,
        turn_id: u64,
        session: change_ring.Id,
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
    }),
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

pub const imported_opening = rsql.Read(.{
    .sql = queue_boundary ++ "SELECT " ++ rsql.session_head_columns ++ ",s.revision,s.model," ++
        "(SELECT r.codec FROM session_revision r WHERE r.session_ref=s.session_ref AND r.revision=s.revision) AS codec,s.compaction_trigger,s.output_reservation," ++
        compaction_writer.hostCompactsSql("s.session_ref", "s.revision") ++ " AS host_compacts," ++
        "(SELECT count(*) FROM session_revision r WHERE " ++ session_facts.pendingInstructionsSql("s.session_ref", "s.revision") ++ ") AS instructions," ++
        agents_md_domain.pendingCountSql("s.session_ref") ++ " AS agents_md," ++
        "(SELECT min(m.admission_id) FROM admission m @index(admission_session_order) WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") AS first_queued," ++
        "(SELECT max(m.admission_id) FROM admission m @index(admission_session_order) WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") AS last_queued," ++
        "(SELECT count(*) FROM admission m @index(admission_session_order) WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") AS queued," ++
        "(SELECT max(m.admission_id) FROM admission m @index(admission_session_id) WHERE m.session_ref=s.session_ref) AS last_admission," ++
        "(SELECT count(*) FROM admission m @index(admission_session_order) CROSS JOIN context_capture k ON k.admission_id=m.admission_id AND k.session_ref=m.session_ref WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") AS skills," ++
        "(SELECT coalesce(sum(CASE WHEN m.source_kind IS NOT NULL THEN message.byte_length END),0) FROM admission m @index(admission_session_order) " ++ content_domain.Field.join("message", "m.content_id") ++
        "WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") AS message_bytes," ++
        "(SELECT count(*) FROM admission m @index(admission_session_order) " ++ content_domain.Field.join("message", "m.content_id") ++
        "WHERE m.session_ref=s.session_ref AND m.source_kind IS NOT NULL AND message.form<>0 AND " ++ queued_input_sql ++ ") AS message_parts," ++
        "(SELECT coalesce(sum(skill.byte_length),0) FROM admission m @index(admission_session_order) CROSS JOIN context_capture k ON k.admission_id=m.admission_id AND k.session_ref=m.session_ref " ++
        content_domain.Field.join("skill", "k.content_id") ++ "WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") AS skill_bytes," ++
        session_facts.instructionsBytesSql(session_facts.unappliedInstructionsSql("s.session_ref")) ++ " AS instructions_bytes," ++
        agents_md_domain.pendingBytesSql("s.session_ref") ++ " AS agents_md_bytes," ++
        "active.turn_id AS open_turn,active.first_admission_id AS open_first,active.input_cutoff AS open_cutoff," ++
        "coalesce((SELECT CASE WHEN EXISTS(SELECT 1 FROM admission m @index(admission_session_order) WHERE m.session_ref=s.session_ref AND " ++ queued_input_sql ++ ") " ++
        "THEN (CASE WHEN " ++ continues_with_input_sql ++ " THEN 1 ELSE 0 END) " ++
        "WHEN " ++ continues_sql ++ " THEN 1 ELSE 0 END " ++
        "FROM model_call current WHERE current.operation_id=active.operation_id AND current.session_ref=active.session_ref),0) AS open_continues," ++
        "EXISTS(SELECT 1 FROM tool_set offered WHERE offered.tool_set_id=?2) AND NOT EXISTS(SELECT 1 FROM tool_set_member member " ++
        "JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE member.tool_set_id=?2 AND tool.owner<>'imported') AS imported_tools," ++
        "pending.operation_id AS unresolved,pending.turn_id AS unresolved_turn,pending.attempt_ordinal AS unresolved_attempt," ++
        "s.provider," ++ catalog_columns_sql ++ " " ++
        "FROM session s JOIN session_state s_state ON s_state.session_ref=s.session_ref LEFT JOIN turn active ON active.session_ref=s.session_ref AND active.outcome_at=0 " ++
        "LEFT JOIN model_call pending ON pending.resolved_at=0 AND pending.session_ref=s.session_ref " ++ catalog_join_sql ++ " WHERE s.session_ref=?1",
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
        provider: connection.Name,
        catalog_known: bool,
        catalog_context_window: ?u64,
        catalog_output_limit: ?u32,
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

pub fn queueImportedOpen(r: anytype, facts: *const imported_opening.Row, tool_set_id: u64, import_ordinal: u64, purpose: ImportedPurpose, lists: *ImportLists, served: *const @import("../../provider_route.zig").Served) !?Opened {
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
    const opening: Opening = .{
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
            .tool_set_id = tool_set_id,
            .import_ordinal = import_ordinal,
            .effort = .{ .derive = null },
            .limits = modelLimits(facts, served.binding(facts.provider.slice()).provider),
        },
    };
    const turn_id = opening.turn orelse try r.identity(.turn_id);
    const operation_id = try r.identity(.operation_id);
    var writes = OpeningWrites.init();
    const opened = try queueOpen(&writes, &opening, try r.positions(opening.session), turn_id, operation_id);
    inline for (OpeningWrites.open, 0..) |S, i| {
        const slot = comptime OpeningWrites.index(S);
        if (writes.rows[slot]) |row| {
            lists[i] = .{};
            lists[i].add(row);
            r.writeCount(S, .{ .rows = lists[i].args().rows }, writes.counts[slot]);
        }
    }
    return opened;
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
    offer: ?OfferRecord = null,
};

pub const OfferRecord = struct { stored_key: u64, stored_set: u64, key: u64, set: u64 };

pub const OperationValues = struct {
    revision: u64,
    compaction: bool,
    compaction_trigger: ?u64,
    output_reservation: u64,
    reasoning_effort: ?model_capability.ReasoningEffort,
    history_floor: ?u64,
    history_level: ?u8,
    history_dropped: ?u64,
    tool_set_id: u64,
    import_ordinal: ?u64,
    effort: effort_facts.Plan,
    limits: Limits,
};

pub const Limits = model_capability.Limits;

fn modelLimits(facts: anytype, provider: ?[]const u8) Limits {
    if (facts.catalog_known) return .fromCatalog(facts.catalog_context_window, facts.catalog_output_limit);
    return model_capability.limits(model_catalog.forProvider(model_catalog.shipped, provider), facts.model.slice());
}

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
        .reports_update = codecs.carriesEffort(facts.codec),
    });
}

pub const Opened = struct { binding: AttemptBinding, position: u64 };

pub const ImportLists = blk: {
    var buffers: [OpeningWrites.open.len]type = undefined;
    for (OpeningWrites.open, &buffers) |S, *Buffer| Buffer.* = rsql.RowListOf(S.Args.Row, 1).Buffer;
    break :blk @Tuple(&buffers);
};

const OpeningWrites = struct {
    const open = .{
        insert_turn,    continue_turn,        project_agents_md, bind_admissions, project_messages,
        project_skills, project_instructions, insert_operation,  reseed_effort,   insert_known_operation,
    };
    const oracle = if (@import("builtin").is_test) .{pressure_oracle} else .{};
    pub const writes = oracle ++ open ++ .{store_access.HeadChange.AdmissionStatement};

    opened: Opened = undefined,
    rows: transition.WriteRows(writes) = undefined,
    counts: [writes.len]u64 = @splat(0),

    fn init() OpeningWrites {
        var result: OpeningWrites = .{};
        inline for (0..writes.len) |i| result.rows[i] = null;
        return result;
    }

    fn index(comptime S: type) usize {
        inline for (writes, 0..) |W, i| if (W == S) return i;
        @compileError("missing admission statement " ++ S.text);
    }

    fn write(self: *OpeningWrites, comptime S: type, row: S.Args.Row) void {
        self.writeCount(S, row, 1);
    }

    fn writeCount(self: *OpeningWrites, comptime S: type, row: S.Args.Row, count: u64) void {
        const i = comptime index(S);
        std.debug.assert(self.rows[i] == null);
        self.rows[i] = row;
        self.counts[i] = count;
    }

    pub fn collect(opening: *const Opening, weighed: ?pressure_oracle.Args.Row, head: ?rsql.HeadsRead.Found, turn_id: ?u64, operation_id: u64) !OpeningWrites {
        var result = init();
        if (comptime @import("builtin").is_test) if (weighed) |row| result.write(pressure_oracle, row);
        var positions = store_access.Positions.of(opening.session, head);
        result.opened = try queueOpen(&result, opening, &positions, opening.turn orelse turn_id orelse return error.CorruptStore, operation_id);
        result.rows[writes.len - 1] = try store_access.HeadChange.of(&positions) orelse return error.CorruptStore;
        result.counts[writes.len - 1] = 1;
        return result;
    }
};

fn queueOpen(r: *OpeningWrites, opening: *const Opening, positions: *store_access.Positions, turn_id: u64, operation_id: u64) !Opened {
    const session = opening.session.ref;
    if (opening.offer) |offer| positions.writeOffer(offer.stored_key, offer.stored_set, offer.key, offer.set);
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
        r.writeCount(bind_admissions, .{ .turn_id = turn_id, .session = session, .first_admission = opening.first_admission, .cutoff = opening.cutoff }, opening.bound);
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
                .tool_set_id = values.tool_set_id,
                .context_window = values.limits.context_window,
                .output_limit = values.limits.output_limit,
                .import_ordinal = values.import_ordinal,
            });
            r.write(reseed_effort, .{ .session = session, .operation_id = operation_id, .binding = binding });
        },
        .known => |known| {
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
                .context_window = values.limits.context_window,
                .output_limit = values.limits.output_limit,
                .effort_source_revision = known.next.revision,
                .previous_reasoning_effort = known.columns.previous,
                .effort_update = known.columns.update,
                .previous_effort_override = known.columns.override,
                .import_ordinal = values.import_ordinal,
                .starting_effort = known.next.first,
            });
        },
    }
    positions.operationOpened(turn_id, operation_id, !values.compaction, values.effort);
    return .{ .binding = .{ .session = session, .turn_id = turn_id, .operation_id = operation_id, .attempt_ordinal = 1 }, .position = position };
}

const SurveyKey = struct { session: Bounded(change_ring.id_bytes) };

fn SurveyRead(comptime sql: []const u8) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = sql,
        .Args = struct {},
        .Row = SurveyKey,
        .cardinality = .optional,
    });
}

const message_key = SurveyRead("SELECT m.session_ref AS session" ++ runnableCandidateSql(runnable_eligibility_sql, ""));
const open_turn_key = SurveyRead("SELECT m.session_ref AS session" ++ runnableCandidateSql(open_turn_takes_input_sql, ""));
pub const continuation_key = SurveyRead("SELECT active.session_ref AS session" ++ continuation_candidates);

const WholeCheck = struct {
    disagrees: ?Disagrees = null,
    blocked: reads_domain.First(blocked_operation.Row) = .{},

    fn queue(check: *WholeCheck, reader: anytype) void {
        reader.read(disagreeing_continuation, .{}, &check.disagrees);
        reader.readEach(blocked_operation, .{}, 1, &check.blocked);
    }

    fn damaged(check: *const WholeCheck, reader: anytype) !?change_ring.Id {
        if (check.disagrees) |found| return found.session;
        if (check.blocked.row == null) return null;
        var calls: BlockedCalls = .{};
        reader.readEach(blocked_tool_calls, .{}, std.math.maxInt(u64), &calls);
        try store_access.runAs(reader, error.CallReadFailed);
        calls.outcomes.finish() catch {
            var owner: turn_session.Result = null;
            reader.read(turn_session, .{ .operation = calls.outcomes.operation }, &owner);
            try store_access.runAs(reader, error.CallReadFailed);
            return (owner orelse return error.CorruptStore).session;
        };
        return null;
    }
};

const BlockedCalls = struct {
    decoded: reads_domain.ToolOutcomeRow = undefined,
    outcomes: reads_domain.ToolOutcomeCheck = .{},

    pub fn visit(calls: *BlockedCalls, row: *const reads_domain.ToolOutcomeRow) bool {
        return calls.outcomes.visit(row);
    }

    pub fn unreadable(calls: *BlockedCalls) bool {
        calls.outcomes.operation = calls.decoded.scope_operation.get();
        calls.outcomes.failed = true;
        return false;
    }
};

const turn_session = rsql.Read(.{
    .sql = "SELECT active.session_ref AS session FROM turn active WHERE active.operation_id=?1 AND active.outcome_at=0 LIMIT 1",
    .Args = struct { operation: u64 },
    .Row = Disagrees,
    .cardinality = .optional,
});

pub const AdmitModel = struct {
    const Self = @This();
    pub const Group = transition.Plan(Self);
    pub const Read = AdmissionRead;
    pub const Reconcile = @import("session_obligation.zig").ReconcileSet;
    pub const writes = OpeningWrites.writes;
    pub const Guards = error{ SelectionChanged, ProjectionFailed, InstructionSelectionFailed, CorruptStore };
    pub const Failure = Guards || error{SessionPositionExhausted};
    pub const Result = AttemptAdmission;
    pub const Identities = struct { turn_id: ?u64, operation_id: u64 };
    pub const Deferred = union(enum) { floor: struct { operation: u64, revision: u64 }, offer: tool_offer.Offered, pressure: Candidate, measure: PressureKey };
    pub const ReadBuffer = ?StoredContext.Text;
    pub const Context = error{CorruptStore}!Summary;
    const Summary = struct {
        snapshot: ?history_totals.Totals,
        usage_tokens: ?u64,
        coverage: ?struct { covered: u64, frontier: u64, results: u64 },

        fn decode(row: *const SelectedRow, heads: *const rsql.HeadsRead) Context {
            const head = heads.find(&row.head.ref) orelse return error.CorruptStore;
            const state = head.state orelse return error.CorruptStore;
            const stored = try StoredContext.decode(if (row.context.*) |*text| text.slice() else null);
            const request = replay_wire.bindingOf(replay_wire.wireOf(row.provider, row.codec), row.model.slice());
            var compaction: turn_policy.CompactionFacts = .{
                .trigger = null,
                .compacts = false,
                .context_changed = false,
                .usage_tokens = null,
                .uncovered_bytes = 0,
                .output_reservation = 0,
            };
            const coverage = try takeContext(&compaction, &stored.row(!state.at_base, request), request, &row.head.ref);
            return .{
                .snapshot = if (stored.usage) |*usage| usage.totals else null,
                .usage_tokens = compaction.usage_tokens,
                .coverage = if (coverage) |value| .{ .covered = value.covered, .frontier = value.frontier, .results = value.results } else null,
            };
        }
    };

    pub fn decodeInto(row: *Read.Row, buffer: *ReadBuffer) void {
        row.context = buffer;
    }

    pub fn retain(row: *Read.Row, member: Input) void {
        member.context.* = Summary.decode(row, member.heads);
        row.context = undefined;
    }

    const ChosenFloor = struct { operation: u64, choice: history_floor_domain.Choice, dropped: u64 };
    pub const Input = struct {
        id: u64,
        session: change_ring.Id,
        kind: ModelAdmissionKind,
        heads: *const rsql.HeadsRead,
        gate: connection_pause.Gate,
        continuation: bool,
        preparation: ?*const AdmissionPreparation,
        context: *Context,
        prepared_cutoff: ?u64,
        measurement: ?*const Measurement = null,
        floor: ?ChosenFloor = null,
        offer: tool_offer.Stored = .{},
        starting: ?*Starting = null,

        pub fn cohort(lane: *store_core.Lane, kind: ModelAdmissionKind, skip: ?change_ring.Id, preparation: ?*const AdmissionPreparation, starting: ?*Starting, picks: []ready_set.Pick, inputs: []Input, contexts: []Context) []Input {
            const run = lane.oldestAdmissionPicks(kind, skip, picks);
            for (run, 0..) |pick, i| inputs[i] = input(lane, kind, pick.session, i, if (i == 0 and skip == null) preparation else null, &contexts[i]);
            if (run.len != 0) {
                inputs[0].starting = starting;
                if (inputs[0].preparation) |prep| if (prep.target) |target| {
                    if (std.mem.eql(u8, &target, &inputs[0].session)) {
                        inputs[0].floor = prep.chosen;
                        inputs[0].offer = prep.offer;
                        if (prep.measurement) |*measurement| inputs[0].measurement = measurement;
                    }
                };
            }
            return inputs[0..run.len];
        }

        pub fn usePauses(inputs: []Input, snapshot: *const connection_pause.Pauses) void {
            for (inputs) |*member| member.gate.pauses = snapshot;
        }

        pub fn options(inputs: []const Input, faults: Faults) Group.Options {
            return .{
                .stop_on_first_deferred = inputs[0].preparation != null,
                .faults = faults,
                .before_commit = if (faults.attempt_before_commit) error.InjectedAttemptCommitFailure else null,
            };
        }

        pub fn gather(lane: *store_core.Lane, inputs: []const Input, answers: []const Group.Answer, selected: transition.Selection, batch: *Admissions, stale: *Stale) !usize {
            var failure: ?@FieldType(@FieldType(Group.Answer, "verdict"), "failed") = null;
            for (selected.slice()) |i| switch (answers[i].verdict) {
                .committed => |admission| batch.add(admission),
                .failed => |err| {
                    if (store_core.sessionDamaged(store_core.Ordinary.none, err)) {
                        lane.dropDamaged(inputs[i].session, err, "AdmitModel");
                        stale.damaged[stale.damaged_len] = inputs[i].session;
                        stale.damaged_len += 1;
                    } else if (failure == null) {
                        failure = err;
                    }
                },
                .gone, .declined => {
                    stale.sessions[stale.len] = inputs[i].session;
                    if (answers[i].verdict == .declined) stale.stopped.set(stale.len);
                    stale.len += 1;
                },
                .deferred => {},
            };
            if (failure) |err| return err;
            return batch.len;
        }

        pub fn oldestDeferred(answers: []const Group.Answer, selected: transition.Selection) bool {
            return std.mem.indexOfScalar(usize, selected.slice(), 0) != null and answers[0].verdict == .deferred;
        }
    };

    pub const Starting = struct {
        start: historical_domain.RequestStart,
        selector: *const @FieldType(Store, "selector"),
        request: historical_domain.SettingsRead = undefined,
    };

    pub const Effect = void;
    const Candidate = struct {
        selection: Selection,
        revision: u64,
        latest_operation: ?u64,
        latest_active: bool,
        resolution: ?Bounded(outcome_code.max_bytes),
        covered: u64,
        frontier: u64,
        results: u64,
        rule: ?ImageCostRule,

        fn of(selection: Selection, facts: *const SelectedRow, coverage: PartsPressure.Coverage, rule: ?ImageCostRule) Candidate {
            return .{
                .selection = selection,
                .revision = facts.revision.get(),
                .latest_operation = rsql.Positive.optional(facts.latest_operation),
                .latest_active = facts.latest_active,
                .resolution = facts.latest_resolution,
                .covered = coverage.covered,
                .frontier = coverage.frontier,
                .results = coverage.results,
                .rule = rule,
            };
        }
    };
    pub const Values = struct { message_cutoff: u64, opening: Opening, weighed: ?pressure_oracle.Args.Row };

    pub fn input(lane: *store_core.Lane, kind: ModelAdmissionKind, session: change_ring.Id, id: u64, preparation: ?*const AdmissionPreparation, context: *Context) Input {
        return .{
            .id = id,
            .session = session,
            .kind = kind,
            .gate = lane.admissionGate(),
            .heads = lane.admissionHeads(),
            .continuation = kind == .tool_continuation,
            .preparation = preparation,
            .context = context,
            .prepared_cutoff = if (preparation) |slot| if (slot.phase == .ready) slot.selection.cutoff.get() else null else null,
        };
    }

    pub fn decide(facts: *const SelectedRow, member: Input, found: ?rsql.HeadsRead.Found) Group.Decision {
        return choose(facts, member, found) catch |err| .{ .failed = err };
    }

    fn choose(facts: *const SelectedRow, member: Input, found: ?rsql.HeadsRead.Found) !Group.Decision {
        var selected = (try pickedSelection(member.heads, member.kind, member.gate, facts, .found)) orelse return .gone;
        const selection = &selected;
        if (selection.cutoff.get() < selection.first_admission.get()) return error.CorruptStore;
        const session_ref = &facts.head.ref;
        const first_admission = selection.first_admission.get();
        const head = found orelse return error.CorruptStore;
        const state = head.state orelse return error.CorruptStore;
        if (selection.skills != 0 and (state.queue orelse return error.CorruptStore).skills != facts.waiting_skills) return error.CorruptStore;
        const pending = state.pending;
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
        var weighed: ?pressure_oracle.Args.Row = null;
        const request = replay_wire.bindingOf(replay_wire.wireOf(facts.provider, facts.codec), facts.model.slice());
        const stored = try member.context.*;
        if (stored.coverage) |value| {
            const coverage: PartsPressure.Coverage = .{ .session = session_ref, .covered = value.covered, .frontier = value.frontier, .results = value.results };
            compaction.context_changed = true;
            compaction.usage_tokens = stored.usage_tokens;
            purpose = turn_policy.nextPurpose(compaction);
            const slot = member.preparation;
            const rule = member.gate.served.binding(facts.provider.slice()).imageCostRule(facts.model.slice());
            var key: PressureKey = .{ .session = facts.head.ref, .covered = coverage.covered, .frontier = coverage.frontier, .results = coverage.results, .cutoff = selection.cutoff.get(), .first = first_admission };
            const measured = member.measurement;
            switch (turn_policy.Weighing.of(purpose, turn_policy.compactingBytes(compaction), .{
                .matching = if (slot) |prepared| prepared.matches(member.kind, selection, facts, coverage, rule) else false,
                .ready = slot != null and slot.?.phase == .ready,
            })) {
                .unguarded => {},
                .prepared => {
                    const prepared = slot.?;
                    selection.cutoff = prepared.selection.cutoff;
                    selection.next_admission = facts.after_prepared;
                    selection.selected = prepared.selection.selected;
                    selection.skills = prepared.selection.skills;
                    selection.message_bytes = prepared.selection.message_bytes;
                    selection.message_parts = prepared.selection.message_parts;
                    selection.skill_bytes = prepared.selection.skill_bytes;
                    prepared.read.total.apply(&compaction, rule);
                    switch (pressure_limit.Prepared.of(turn_policy.compactingBytes(compaction))) {
                        .compact => purpose = .compaction,
                        .parts => |limit| {
                            key.cutoff = selection.cutoff.get();
                            key.prepared = true;
                            if (measured == null or !std.meta.eql(measured.?.key, key)) return .{ .deferred = .{ .measure = key } };
                            if (try prepared.read.total.correctedBytes(measured.?.bytes orelse return error.CorruptStore) >= limit) purpose = .compaction;
                        },
                    }
                },
                .candidate => |limit| {
                    const uncovered = history_totals.uncovered(historyTotals(facts), .{
                        .covered = coverage.covered,
                        .frontier = coverage.frontier,
                        .snapshot = stored.snapshot,
                    }, .{
                        .bytes = selection.message_bytes + selection.skill_bytes + pending.agents_md_bytes + pending.instructions_bytes +
                            (if (coverage.covered == 0) facts.baseline_instructions_bytes else 0),
                        .parts = selection.message_parts,
                    });
                    const amount: ?u64 = switch (uncovered) {
                        .unknown => if (measured != null and std.meta.eql(measured.?.key, key)) measured.?.bytes else return .{ .deferred = .{ .measure = key } },
                        .parts => null,
                        .bytes => |bytes| bytes,
                    };
                    if (amount == null or amount.? >= limit) return .{ .deferred = .{ .pressure = Candidate.of(selection.*, facts, coverage, rule) } };
                    if (@import("builtin").is_test and uncovered == .bytes) weighed = .{ .session = key.session, .covered = key.covered, .frontier = key.frontier, .results = key.results, .uncovered = amount, .cutoff = key.cutoff, .first = key.first };
                },
            }
        }
        var floor: ?u64 = null;
        var deeper: ?ChosenFloor = null;
        switch (compaction_floor.of(purpose, compaction.previous)) {
            .deepen => {
                const latest = (facts.latest_operation orelse return error.CorruptStore).get();
                const revision = facts.revision.get();
                if (member.floor == null or member.floor.?.operation != latest or member.preparation.?.floor_revision != revision)
                    return .{ .deferred = .{ .floor = .{ .operation = latest, .revision = revision } } };
                deeper = member.floor;
                floor = deeper.?.choice.floor;
            },
            .inherit => floor = facts.inheritedFloor(request),
            .none => {},
        }
        const offered: tool_offer.Offered = .{
            .allowed = facts.tool_set_id.get(),
            .mode = facts.tool_mode,
            .loaded = rsql.Positive.optional(facts.loaded_tool_set_id),
            .host = facts.host_tool_set_id,
            .app = rsql.Positive.optional(facts.app_tool_set_id) orelse 0,
        };
        const offer = try offered.decided(facts.offer_key, facts.offer_set, facts.offer_stale) orelse
            if (member.offer.key == offered.key()) member.offer.set else return .{ .deferred = .{ .offer = offered } };
        const compact = purpose == .compaction;
        return .{ .proceed = .{ .message_cutoff = messageCutoff(state, selection.cutoff.get()), .weighed = weighed, .opening = .{
            .offer = .{ .stored_key = facts.offer_key, .stored_set = facts.offer_set, .key = offered.key(), .set = offer },
            .session = facts.head,
            .pending = if (compact) .{} else pending,
            .turn = rsql.Positive.optional(selection.turn_id),
            .retry_start = selection.session_retry and first_admission == selection.cutoff.get(),
            .first_admission = first_admission,
            .cutoff = selection.cutoff.get(),
            .next = rsql.Positive.optional(selection.next_admission),
            .bound = if (compact and !selection.session_retry) 0 else selection.selected,
            .project = !selection.session_retry,
            .skills = selection.skills,
            .weight = .{ .bytes = selection.message_bytes, .parts = selection.message_parts, .skill_bytes = selection.skill_bytes },
            .operation = .{
                .revision = facts.revision.get(),
                .compaction = compact,
                .compaction_trigger = policy.compaction_trigger,
                .output_reservation = policy.output_reservation,
                .reasoning_effort = configuration_domain.effectiveReasoningEffort(facts),
                .history_floor = floor,
                .history_level = if (deeper) |chosen| chosen.choice.level else null,
                .history_dropped = if (deeper) |chosen| chosen.dropped else null,
                .tool_set_id = offer,
                .import_ordinal = null,
                .effort = effortPlan(facts),
                .limits = modelLimits(facts, member.gate.served.binding(facts.provider.slice()).provider),
            },
        } } };
    }

    pub fn needsIdentity(values: *const Values, comptime name: []const u8) bool {
        comptime std.debug.assert(std.mem.eql(u8, name, "turn_id"));
        return values.opening.turn == null;
    }

    pub fn collect(values: *const Values, ids: Identities, head: ?rsql.HeadsRead.Found) !struct { rows: Group.Writes, counts: [writes.len]u64, result: Result, effect: Effect } {
        const batch = try OpeningWrites.collect(&values.opening, values.weighed, head, ids.turn_id, ids.operation_id);
        return .{ .rows = batch.rows, .counts = batch.counts, .effect = {}, .result = .{
            .permit = .{ .binding = batch.opened.binding },
            .opened_turn = ids.turn_id != null,
            .session = values.opening.session.ref,
            .watch = .{ .session = values.opening.session.ref, .cutoff = values.message_cutoff },
        } };
    }

    pub fn follow(member: Input, answer: *const Group.Answer) ?*historical_domain.SettingsRead {
        const starting = member.starting orelse return null;
        if (starting.start.opened) {
            if (!starting.start.unasked()) return null;
        } else {
            if (answer.verdict != .committed or !starting.start.open(answer.verdict.committed.permit.binding)) return null;
            starting.start.resumeFor(&member.session);
        }
        starting.request = .init(starting.start.view, starting.start.settings, starting.selector);
        return &starting.request;
    }

    pub fn followed(maybe: ?*historical_domain.SettingsRead, answer: ?*Group.Answer) void {
        const read = maybe orelse return;
        const starting: *Starting = @fieldParentPtr("request", read);
        if (starting.start.opened) return read.keepUnanswered();
        const started = read.finishStart(answer != null);
        if (answer) |saved| saved.verdict.committed.request_started = started;
    }

    pub fn survey(entry: *const store_core.Entry, kind: ModelAdmissionKind) !?change_ring.Id {
        var reader = store_access.Access(.read, error{}).open(entry);
        defer reader.deinit();
        var key: ?SurveyKey = null;
        switch (kind) {
            .message => reader.read(message_key, .{}, &key),
            .open_turn_message => reader.read(open_turn_key, .{}, &key),
            .tool_continuation => reader.read(continuation_key, .{}, &key),
        }
        try store_access.runAs(&reader, error.RunnableSelectionFailed);
        const found = key orelse return null;
        if (found.session.len != change_ring.id_bytes) return error.CorruptStore;
        return found.session.bytes;
    }

    fn chooseFloor(entry: *const store_core.Entry, operation: u64, slot: *AdmissionPreparation) !ChosenFloor {
        const search = entry.lane.reportScratch(history_floor_domain.FloorSearch);
        search.* = .{ .operation = operation, .prepared = if (slot.floor) |mapped| if (mapped.value.ready) &mapped.value.prepared.? else null else null };
        var reader = store_access.Access(.read, error{}).open(entry);
        defer reader.deinit();
        search.start(&reader);
        try store_access.runAs(&reader, error.CorruptStore);
        while (try search.next(&reader)) try store_access.runAs(&reader, error.CorruptStore);
        const room = search.room() orelse return error.CorruptStore;
        var dropped: history_floor_domain.DroppedEntries = .{};
        dropped.queue(&reader, operation, room);
        try store_access.runAs(&reader, error.CorruptStore);
        return .{ .operation = operation, .choice = room.choice, .dropped = dropped.dropped() };
    }

    pub const Work = union(enum) {
        select: struct { target: ?change_ring.Id = null, skip: ?change_ring.Id = null, offer: tool_offer.Stored = .{} },
        freeze: struct { session: change_ring.Id, offered: tool_offer.Offered },
    };
    pub const Pass = union(enum) { done: usize, next: Work };

    pub const FreezeOffer = struct {
        pub fn run(entry: *const store_core.Entry, offered: tool_offer.Offered, faults: Faults) !tool_offer.Stored {
            var task: InsertOffer = .{ .input = InsertOffer.inputFor(entry.lane, offered) };
            return transition.run(entry, InsertOffer, &task, faults);
        }
    };

    pub const InsertOffer = struct {
        pub const pass: transition.Pass = .wide;
        pub const rounds = transition.rounds(.{ .project = .{.always}, .lookup = .{.always}, .claim = .{.branch} });
        pub const begin: ?InsertOffer.rounds.At = .claim;
        pub const round_budget = 3;
        pub const commit: transition.Commit = .transaction;
        pub const Guards = error{CorruptStore};
        pub const Declined = error{};
        pub const Ordinary = store_core.Ordinary.none;
        pub const Result = tool_offer.Stored;
        pub const Input = struct { freeze: *tool_offer.Freeze, offered: tool_offer.Offered, concurrent: bool };
        input: InsertOffer.Input,
        set: u64 = undefined,

        pub fn owner(_: *const InsertOffer) transition.Owner {
            return .host;
        }

        pub fn inputFor(lane: *store_core.Lane, offered: tool_offer.Offered) InsertOffer.Input {
            return .{ .freeze = lane.reportScratch(tool_offer.Freeze), .offered = offered, .concurrent = lane.count > 1 };
        }

        pub fn step(plan: *InsertOffer, r: *transition.Round(InsertOffer), ran: ?InsertOffer.rounds.At) !transition.Next(InsertOffer) {
            const freeze = plan.input.freeze;
            const offered = plan.input.offered;
            switch (ran orelse {
                freeze.project(r, offered.allowed, offered.loaded, offered.app, offered.mode);
                return .{ .round = .project };
            }) {
                .project => {
                    try freeze.intern(r);
                    return .{ .round = .lookup };
                },
                .lookup, .claim => {
                    if (freeze.interning.saved) |saved| {
                        plan.set = saved.tool_set_id.get();
                        return .{ .done = plan.committed() };
                    }
                    plan.set = try freeze.save(r, plan.input.concurrent) orelse return .{ .round = .claim };
                    return .commit;
                },
            }
        }

        pub fn committed(plan: *const InsertOffer) InsertOffer.Result {
            return .{ .key = plan.input.offered.key(), .set = plan.set };
        }
    };

    pub const Stale = struct {
        sessions: [rsql.HeadsRead.capacity]change_ring.Id = undefined,
        stopped: std.StaticBitSet(rsql.HeadsRead.capacity) = .empty,
        len: usize = 0,
        damaged: [rsql.HeadsRead.capacity]change_ring.Id = undefined,
        damaged_len: usize = 0,
    };

    pub fn admit(entry: *const store_core.Entry, inputs: []Input, slot: *AdmissionPreparation, faults: Faults, batch: *Admissions, stale: *Stale) !Pass {
        var answers: [rsql.HeadsRead.capacity]Group.Answer = undefined;
        var options = Input.options(inputs, faults);
        const oldest = &inputs[0];
        while (true) {
            const selected = try Group.run(entry, inputs, &answers, options);
            options.cap = 1;
            if (options.stop_on_first_deferred and answers[0].verdict == .deferred) {
                const deferred = slot.deferPick(oldest, &answers[0], entry) catch |err| {
                    if (!store_core.sessionDamaged(store_core.Ordinary.none, err)) return err;
                    entry.lane.dropDamaged(oldest.session, err, "AdmitModel");
                    stale.damaged[0] = oldest.session;
                    stale.damaged_len = 1;
                    slot.deinit();
                    return .{ .done = 0 };
                };
                if (deferred) |pass| return pass;
                continue;
            }
            return .{ .done = try Input.gather(entry.lane, inputs, &answers, selected, batch, stale) };
        }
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

    pub fn merge(self: DispatchWork, other: DispatchWork) DispatchWork {
        return .{
            .core = self.core or other.core,
            .mcp = self.mcp or other.mcp,
            .bash = self.bash or other.bash,
            .message = self.message or other.message,
            .tool_continuation = self.tool_continuation or other.tool_continuation,
            .retry = self.retry or other.retry,
            .retry_waiting = self.retry_waiting or other.retry_waiting,
        };
    }
};

test "L1 S4a dispatch answers merge by ORing each field, and all-false is the identity" {
    const none: DispatchWork = DispatchWork{ .core = false, .mcp = false, .bash = false, .message = false, .tool_continuation = false, .retry = false, .retry_waiting = false };
    try std.testing.expectEqual(none, none.merge(none));
    try std.testing.expectEqual(DispatchWork.unknown, DispatchWork.unknown.merge(none));
    try std.testing.expectEqual(DispatchWork.unknown, none.merge(DispatchWork.unknown));
    var folded = none;
    inline for (@typeInfo(DispatchWork).@"struct".field_names) |field_name| {
        var single = DispatchWork{ .core = false, .mcp = false, .bash = false, .message = false, .tool_continuation = false, .retry = false, .retry_waiting = false };
        @field(single, field_name) = true;
        try std.testing.expectEqual(single, none.merge(single));
        try std.testing.expectEqual(single, single.merge(none));
        try std.testing.expectEqual(single, single.merge(single));
        folded = folded.merge(single);
    }
    try std.testing.expectEqual(DispatchWork.unknown, folded);
}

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
    whole: ?WholeCheck = null,

    pub const named = .{.{ blocked_operation, error.CallReadFailed }};

    pub fn queue(survey: *DispatchSurvey, reader: anytype, whole: bool) void {
        if (!whole) return;
        survey.whole = .{};
        survey.whole.?.queue(reader);
    }

    pub fn run(reader: anytype) !void {
        try store_access.runNamed(reader, DispatchSurvey.named, error.TurnReadFailed);
    }

    pub fn damaged(survey: *const DispatchSurvey, reader: anytype) !?change_ring.Id {
        return if (survey.whole) |*check| try check.damaged(reader) else null;
    }

    pub fn work(kept: Kept) DispatchWork {
        return .{
            .core = kept.core_call,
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
    .Row = struct { operation_id: rsql.Positive, retry_due_at_ms: u64, session: change_ring.Id },
    .cardinality = .each,
});

const next_scheduled_retry = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT o.retry_due_at_ms FROM model_call o @index(model_call_retry) JOIN session s ON s.session_ref=o.session_ref " ++
        "JOIN session_state state ON state.session_ref=s.session_ref WHERE " ++ open_retry_sql ++ " " ++
        "AND o.retry_due_at_ms>?1 AND " ++ admitsSql("o.session_ref", "s.provider") ++
        " ORDER BY o.retry_due_at_ms LIMIT 1",
    .Args = struct { now_ms: u64 },
    .Row = struct { retry_due_at_ms: u64 },
    .cardinality = .optional,
});

pub const retry_admission_select_sql = due_retries.sql;

const RetrySurvey = struct {
    active: ActiveOperationFilter,
    now_ms: u64,
    found: []ready_set.DueRetry,
    count: usize = 0,
    scanned: u64 = 0,
    page_rows: u64 = 0,
    after: u64 = 0,
    corrupt: bool = false,

    pub fn visit(survey: *RetrySurvey, row: *const due_retries.Row) bool {
        if (row.retry_due_at_ms > survey.now_ms) {
            survey.corrupt = true;
            return false;
        }
        survey.scanned += 1;
        survey.page_rows += 1;
        survey.after = row.operation_id.get();
        if (survey.active.contains(row.operation_id.get())) return true;
        survey.found[survey.count] = .{ .session = row.session, .operation = row.operation_id.get() };
        survey.count += 1;
        return survey.count < survey.found.len;
    }

    const Next = enum { page, done };

    fn next(survey: *const RetrySurvey, limit: u64) error{CorruptStore}!Next {
        if (survey.corrupt) return error.CorruptStore;
        if (survey.count == survey.found.len) return .done;
        if (survey.scanned < limit and survey.page_rows >= retry_admission_page_rows) return .page;
        return .done;
    }
};

pub fn surveyDueRetries(a: anytype, active: ActiveOperationFilter, now_ms: u64, scheduled: ?*?u64, into: []ready_set.DueRetry) ![]ready_set.DueRetry {
    const limit = try std.math.add(u64, active.maximum_exclusions, into.len);
    var survey: RetrySurvey = .{ .active = active, .now_ms = now_ms, .found = into };
    var next_scheduled: next_scheduled_retry.Result = null;
    if (scheduled != null) a.read(next_scheduled_retry, .{ .now_ms = now_ms }, &next_scheduled);
    while (true) {
        survey.page_rows = 0;
        a.readEach(due_retries, .{ .now_ms = now_ms, .after = survey.after }, limit - survey.scanned, &survey);
        try store_access.runAs(a, error.RetrySelectionFailed);
        if (try survey.next(limit) == .done) break;
    }
    if (scheduled) |out| out.* = if (next_scheduled) |row| row.retry_due_at_ms else null;
    return into[0..survey.count];
}

pub const AdmitRetry = struct {
    const facts_writer = @import("diagnostic.zig");
    pub const Read = rsql.Read(.{
        .sql = "SELECT k.id,o.turn_id,o.attempt_ordinal,o.retry_due_at_ms,s.created_seq,o.input_cutoff," ++
            open_retry_sql ++ " AS open," ++ rsql.session_head_columns ++
            " FROM @rows(?1) k JOIN model_call o ON o.operation_id=k.id AND o.session_ref=k.session " ++
            "JOIN session s ON s.session_ref=k.session JOIN session_state s_state ON s_state.session_ref=s.session_ref",
        .Args = rsql.RowList(struct { id: u64, session: change_ring.Id }),
        .Row = struct { id: u64, turn_id: rsql.Positive, attempt_ordinal: rsql.Positive, retry_due_at_ms: ?u64, created_seq: rsql.Positive, input_cutoff: u64, open: bool, head: rsql.SessionHead },
        .cardinality = .each,
    });
    const Started = struct { id: u64, session: change_ring.Id, turn_id: u64, attempt_ordinal: u64, replacement: u64, now_ms: u64 };
    pub const writes = .{
        rsql.Write(.{
            .sql = "UPDATE model_call SET " ++ model_attempt.replacement_sql ++ ",attempt_ordinal=r.replacement,retry_due_at_ms=0,attempt_at=@now,retry_scheduled_at=NULL FROM @rows(?1) r " ++
                "WHERE model_call.operation_id=r.id AND model_call.session_ref=r.session AND model_call.turn_id=r.turn_id AND model_call.resolution_code IS NULL " ++
                "AND model_call.attempt_ordinal=r.attempt_ordinal AND " ++ rules.render(store_schema.retryAllowanceOpen("model_call")) ++ " AND model_call.retry_due_at_ms<=r.now_ms",
            .Args = rsql.RowList(Started),
            .expect = .{ .counted = .{ .otherwise = error.SetCountMiss } },
        }),
        facts_writer.displaced,
        store_access.HeadChange.Statement,
    };
    pub const Input = struct { id: u64, session: change_ring.Id, now_ms: u64 };
    pub const Identities = struct {};
    pub const Guards = error{CorruptStore};
    pub const Failure = error{ CorruptStore, SessionPositionExhausted };
    pub const Effect = void;
    pub const Result = AttemptAdmission;
    pub const Values = struct { started: Started, displaced: ?facts_writer.displaced.Args.Row, change: ?store_access.HeadChange, admission: AttemptAdmission };

    pub fn decide(row: *const Read.Row, input: Input, found: ?rsql.HeadsRead.Found) transition.Plan(@This()).Decision {
        const due = row.retry_due_at_ms orelse return .declined;
        const head = found orelse return .{ .failed = error.CorruptStore };
        const state = head.state orelse return .{ .failed = error.CorruptStore };
        if (!row.open or due > input.now_ms) return .declined;
        const operation = row.id;
        const ordinal = row.attempt_ordinal.get();
        var positions = store_access.Positions.of(row.head, found);
        positions.event(.{ .attempt_started = .{ .operation = operation, .attempt_ordinal = ordinal + 1 } });
        const turn = row.turn_id.get();
        return .{ .proceed = .{
            .started = .{ .id = operation, .session = input.session, .turn_id = turn, .attempt_ordinal = ordinal, .replacement = ordinal + 1, .now_ms = input.now_ms },
            .displaced = if (due == 0) .{
                .session = input.session,
                .created_seq = row.created_seq.get(),
                .operation_id = operation,
                .attempt_ordinal = ordinal,
                .payload = facts_writer.interrupted.encode(),
            } else null,
            .change = store_access.HeadChange.of(&positions) catch |err| return .{ .failed = err },
            .admission = .{ .session = input.session, .watch = .{ .session = input.session, .cutoff = messageCutoff(state, row.input_cutoff) }, .permit = .{ .binding = .{ .session = input.session, .turn_id = turn, .operation_id = operation, .attempt_ordinal = ordinal + 1 } } },
        } };
    }

    pub fn rows(values: *const Values, _: Identities) transition.Plan(@This()).Writes {
        return .{ values.started, values.displaced, values.change };
    }

    pub fn result(values: Values) Result {
        return values.admission;
    }

    pub fn effect(_: Input, _: Identities) Effect {}
};

fn blockedOperationsSql(comptime filter: []const u8) []const u8 {
    return "FROM turn active JOIN model_call operation ON operation.operation_id=active.operation_id " ++
        "JOIN session_state state ON state.session_ref=active.session_ref WHERE " ++ filter ++ "active.outcome_at=0 AND " ++ store_schema.resolutionIs("operation.resolution_code", .tool_proposals);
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
    try std.testing.expectEqualStrings("m.turn_id IS NULL AND m.admission_id>coalesce((SELECT admission_cutoff FROM command @index(command_stop_exclusion) WHERE session_ref=?1 ORDER BY session_ref DESC,admission_cutoff DESC LIMIT 1),0)", comptime queuedInputSql("?1"));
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

test "a retry survey refuses a corrupt row, stops once it found enough, and pages on only while a full page left budget to scan" {
    const full = retry_admission_page_rows;
    const Case = struct { corrupt: bool = false, found: usize = 0, scanned: u64, page_rows: u64, limit: u64, want: ?RetrySurvey.Next };
    var into: [2]ready_set.DueRetry = undefined;
    for ([_]Case{
        .{ .corrupt = true, .scanned = 0, .page_rows = full, .limit = 300, .want = null },
        .{ .corrupt = true, .found = 2, .scanned = 2, .page_rows = 2, .limit = 300, .want = null },
        .{ .found = 2, .scanned = full, .page_rows = full, .limit = 300, .want = .done },
        .{ .found = 1, .scanned = full, .page_rows = full, .limit = 300, .want = .page },
        .{ .found = 1, .scanned = 1, .page_rows = 1, .limit = 300, .want = .done },
        .{ .scanned = full, .page_rows = full, .limit = 300, .want = .page },
        .{ .scanned = 2 * full, .page_rows = full, .limit = 2 * full + 1, .want = .page },
        .{ .scanned = 2 * full, .page_rows = full, .limit = 2 * full, .want = .done },
        .{ .scanned = full - 1, .page_rows = full - 1, .limit = 300, .want = .done },
        .{ .scanned = 0, .page_rows = 0, .limit = 300, .want = .done },
    }) |case| {
        const survey: RetrySurvey = .{ .active = undefined, .now_ms = 0, .found = &into, .count = case.found, .scanned = case.scanned, .page_rows = case.page_rows, .corrupt = case.corrupt };
        const next = survey.next(case.limit);
        if (case.want) |want| try std.testing.expectEqual(want, try next) else try std.testing.expectError(error.CorruptStore, next);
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
