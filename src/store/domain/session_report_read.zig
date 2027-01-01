const std = @import("std");
const provider_route = @import("../../provider_route.zig");
const tool_fulfillment = @import("tool_fulfillment.zig");
const session_id = @import("../../session_id.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const first_line = @import("../../first_line.zig");
const cli_value = @import("../../cli_value.zig");
const content_string = @import("../../content_string.zig");
const idempotency_key = @import("../../idempotency_key.zig");
const model_capability = @import("../../model_capability.zig");
const codecs = @import("../../codecs.zig");
const outcome_code = @import("../../outcome_code.zig");
const session_report = @import("../../session_report.zig");
const tool_presentation = @import("../../tool_presentation.zig");
const tool_proposal = @import("../../tool_proposal.zig");
const tool_defs = @import("../../tool_record.zig");
const turn_policy = @import("../../turn_policy.zig");
const store_core = @import("../Store.zig");
const rsql = @import("../rsql.zig");
const store_access = @import("../access.zig");
const action_domain = @import("action.zig");
const rules = @import("../rules/rule.zig");
const configuration_domain = @import("configuration.zig");
const content_domain = @import("content.zig");
const content_parts = @import("content_parts.zig");
const model_admission_domain = @import("model_admission.zig");
const reads_domain = @import("reads.zig");
const report_domain = @import("report.zig");
const tool_set = @import("tool_set.zig");
const app_tools = @import("../../tool_record.zig").app_tools;
const CurrentConfiguration = configuration_domain.CurrentConfiguration;
const EdgeReadAccess = reads_domain.EdgeReadAccess;
const SessionCounts = report_domain.SessionCounts;
const WorkRead = report_domain.WorkRead;
const session_metadata = report_domain.session_metadata;
const Code = Bounded(outcome_code.max_bytes);

pub const Watched = report_domain.Watched;

const PressureRead = model_admission_domain.PartsPressure.Read;

pub const Pressure = struct {
    read: ?*const PressureRead = null,
    needed: ?model_admission_domain.PartsPressure.Coverage = null,
    needed_boundary: u64 = std.math.maxInt(i64),
    needed_rule: ?@import("../../model_binding.zig").ImageCostRule = null,

    pub fn prepare(self: *Pressure, read: *PressureRead) !void {
        read.initReport(self.needed orelse return error.CorruptStore, self.needed_boundary, self.needed_rule);
    }

    pub fn resolve(self: *Pressure, store: anytype, read: *PressureRead) !void {
        try self.prepare(read);
        while (!try store.advancePartsPressure(read)) {}
        self.complete(read);
    }

    fn complete(self: *Pressure, read: *const PressureRead) void {
        std.debug.assert(read.ready);
        self.read = read;
    }

    pub fn hasRead(self: *const Pressure) bool {
        return self.read != null;
    }

    fn advance(self: *Pressure, read: *model_admission_domain.CompactionRead) !void {
        read.advance(self.read) catch |err| {
            if (err == error.PartsPressureRequired) {
                self.needed = read.bytes_args;
                self.needed_boundary = read.boundary;
                self.needed_rule = read.imageCostRule();
            }
            return err;
        };
    }
};

pub fn readSessionReport(a: *EdgeReadAccess, session_ref: []const u8, profile: cli_value.ReportProfile, watched: anytype) !void {
    var pressure: Pressure = .{};
    return readSessionReportWithPressure(a, session_ref, profile, watched, &pressure);
}

pub fn readSessionReportWithPressure(a: *EdgeReadAccess, session_ref: []const u8, profile: cli_value.ReportProfile, watched: anytype, pressure: *Pressure) !void {
    if (!try readHeadWithPressure(a, session_ref, profile, watched, pressure)) return;
    if (profile == .full) return report_domain.readFull(a, session_ref, watched);
    try watched.call("tail", .{});
}

pub noinline fn readHead(a: *EdgeReadAccess, session_ref: []const u8, profile: cli_value.ReportProfile, watched: anytype) !bool {
    var pressure: Pressure = .{};
    return readHeadWithPressure(a, session_ref, profile, watched, &pressure);
}

fn readHeadWithPressure(a: *EdgeReadAccess, session_ref: []const u8, profile: cli_value.ReportProfile, watched: anytype, pressure: *Pressure) !bool {
    var current: CurrentConfiguration = .{};
    var found: store_access.Found = undefined;
    configuration_domain.readSaved(a, session_ref, &current, &found);
    try a.run();
    if (!found.get()) {
        try watched.call("missing", .{profile});
        return false;
    }
    try current.checkForReport();
    try readCurrent(a, session_ref, profile, &current, watched, pressure);
    return true;
}

const selected_active = rsql.Read(.{
    .sql = "SELECT CASE WHEN first.retry_turn_id IS NULL THEN first.command_key ELSE " ++
        "(SELECT m.command_key FROM admission m @index(admission_session_order) " ++
        "WHERE m.session_ref=t.session_ref AND m.turn_id=t.turn_id AND m.retry_turn_id IS NULL ORDER BY m.admission_id LIMIT 1) END AS command_key " ++
        "FROM turn t @index(turn_open) JOIN admission first ON first.admission_id=t.first_admission_id " ++
        "WHERE t.outcome_at IS NULL AND t.session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = SelectedRow,
    .cardinality = .each,
});

const SelectedRow = struct { command_key: ?Bounded(idempotency_key.max_bytes) };

const selected_queued = rsql.Read(.{
    .sql = "SELECT CASE WHEN retry_turn_id IS NULL THEN command_key END AS command_key FROM admission @index(admission_session_order) " ++
        "WHERE session_ref=?1 AND turn_id IS NULL AND admission_id>?2 ORDER BY admission_id LIMIT 1",
    .Args = struct { session: []const u8, cutoff: u64 },
    .Row = SelectedRow,
    .cardinality = .each,
});

const recent_outcome = "(SELECT t.outcome_code FROM turn t WHERE t.session_ref=m.session_ref AND t.turn_id=m.turn_id)";

pub const recent_messages = rsql.Read(.{
    .sql = "SELECT m.turn_id,m.command_key," ++ recent_outcome ++ " AS outcome_code FROM admission m @index(admission_session_order) " ++
        "WHERE m.session_ref=?1 AND m.turn_id<=(" ++
        "SELECT latest.turn_id FROM turn latest @index(turn_session_latest) " ++
        "WHERE latest.session_ref=?1 AND latest.outcome_code IS NOT NULL ORDER BY latest.turn_id DESC LIMIT 1) " ++
        "AND m.retry_turn_id IS NULL AND " ++ recent_outcome ++ " IS NOT NULL " ++
        "ORDER BY m.turn_id DESC,m.admission_id DESC LIMIT 10",
    .Args = struct { session: []const u8 },
    .Row = struct { turn_id: rsql.Positive, command_key: Bounded(idempotency_key.max_bytes), outcome_code: Code },
    .cardinality = .each,
});

const call_name_columns = content_domain.Field.bytes("call_name") ++ " AS tool_name,call_name.private AS name_private";

const call_offer_join = "LEFT JOIN tool_record offered ON offered.tool_record_id=(" ++
    action_domain.offeredCallSelectSql("a", "operation", "tool.tool_record_id") ++ ") ";

const background_actions = rsql.Read(.{
    .sql = "SELECT a.action_id,a.authorized,a.background_position,a.background_at,a.attempt_at," ++ call_name_columns ++ "," ++
        "offered.owner AS tool_owner,offered.server AS server," ++ reads_domain.call_line_columns("tool_call", "call_name", "call_subject", "call_") ++ "," ++
        "latest.ordinal AS latest_ordinal,latest.published_at AS latest_at," ++ content_domain.Field.columns("value", "latest.content_id") ++ "," ++ content_domain.Field.head("value", latest_head_bytes) ++ " AS latest_head " ++
        "FROM action_operation a @index(action_operation_open) " ++
        "JOIN model_call operation ON operation.operation_id=a.parent_operation_id " ++
        "CROSS JOIN model_output_item tool_call ON tool_call.operation_id=a.parent_operation_id AND tool_call.call_ordinal=a.call_ordinal " ++
        reads_domain.call_line_joins("tool_call", "call_name", "call_subject") ++ " " ++ call_offer_join ++
        "LEFT JOIN action_value latest ON latest.action_id=a.action_id AND latest.ordinal=(SELECT max(v.ordinal) FROM action_value v WHERE v.action_id=a.action_id) " ++
        content_domain.Field.join("value", "latest.content_id") ++
        "WHERE a.resolved_at IS NULL AND a.session_ref=?1 AND a.background_position IS NOT NULL ORDER BY a.background_position",
    .Args = struct { session: []const u8 },
    .Row = struct {
        action_id: rsql.Positive,
        authorized: bool,
        background_position: rsql.Positive,
        background_at: rsql.Positive,
        attempt_at: ?rsql.Positive,
        tool_name: ?Bounded(tool_defs.max_name_bytes),
        name_private: ?bool,
        tool_owner: ?tool_defs.Owner,
        server: ?Bounded(tool_defs.max_server_bytes),
        call_tool: ?reads_domain.CallTool,
        call_gone_name: ?[32]u8,
        call_rejection: ?tool_proposal.Rejection,
        call_label: ?Description,
        call_subject: ?reads_domain.CallSubject,
        call_subject_label: ?Bounded(tool_presentation.max_label_bytes),
        latest_ordinal: ?rsql.Positive,
        latest_at: ?rsql.Positive,
        value_ref: ?rsql.Positive,
        value_length: ?u64,
        value_digest: ?[32]u8,
        value_private: ?bool,
        value_form: ?u8,
        latest_head: ?Bounded(latest_head_bytes),
    },
    .cardinality = .each,
});

pub const unresolved_actions = rsql.Read(.{
    .sql = "SELECT a.action_id,a.parent_operation_id,a.call_ordinal,a.permission_revision,a.authorized,revision.permission_mode," ++ call_name_columns ++ "," ++
        content_domain.Field.textColumns("call_id", "tool_call.call_id_content_id") ++ "," ++ content_domain.Field.textColumns("arguments", "tool_call.arguments_content_id") ++ "," ++
        "offered.owner AS tool_owner,offered.server AS server," ++ reads_domain.call_line_columns("tool_call", "call_name", "call_subject", "call_") ++ " FROM action_operation a @index(action_operation_open) " ++
        "JOIN model_call operation ON operation.operation_id=a.parent_operation_id " ++
        "JOIN turn active ON active.turn_id=operation.turn_id " ++
        "CROSS JOIN session_revision revision ON revision.session_ref=a.session_ref AND revision.revision=a.permission_revision " ++
        "CROSS JOIN model_output_item tool_call ON tool_call.operation_id=a.parent_operation_id AND tool_call.call_ordinal=a.call_ordinal " ++
        content_domain.Field.join("call_id", "tool_call.call_id_content_id") ++ content_domain.Field.join("arguments", "tool_call.arguments_content_id") ++
        reads_domain.call_line_joins("tool_call", "call_name", "call_subject") ++ " " ++ call_offer_join ++
        "WHERE " ++ rules.render(action_domain.unresolved("a")) ++ " AND a.session_ref=?1 ORDER BY a.action_id",
    .Args = struct { session: []const u8 },
    .Row = struct {
        action_id: rsql.Positive,
        parent_operation_id: rsql.Positive,
        call_ordinal: u64,
        permission_revision: rsql.Positive,
        authorized: bool,
        permission_mode: u1,
        tool_name: ?Bounded(tool_defs.max_name_bytes),
        name_private: ?bool,
        call_id_ref: rsql.Positive,
        call_id_length: ?u64,
        call_id_digest: ?[32]u8,
        call_id_private: ?bool,
        arguments_ref: rsql.Positive,
        arguments_length: ?u64,
        arguments_digest: ?[32]u8,
        arguments_private: ?bool,
        tool_owner: ?tool_defs.Owner,
        server: ?Bounded(tool_defs.max_server_bytes),
        call_tool: ?reads_domain.CallTool,
        call_gone_name: ?[32]u8,
        call_rejection: ?tool_proposal.Rejection,
        call_label: ?Description,
        call_subject: ?reads_domain.CallSubject,
        call_subject_label: ?Bounded(tool_presentation.max_label_bytes),
    },
    .cardinality = .each,
});

const Description = Bounded(tool_presentation.max_description_bytes);
const latest_head_bytes = 4 * first_line.max_line_bytes;

const publications_sql = "WITH publications AS (SELECT operation.operation_id," ++
    "CASE WHEN count(*)=count(" ++ rules.render(tool_fulfillment.position("sibling", "sibling_action")) ++ ") " ++
    "THEN max(" ++ rules.render(tool_fulfillment.position("sibling", "sibling_action")) ++ ") END AS publication " ++
    "FROM turn active @index(turn_open) " ++
    "CROSS JOIN model_call operation @index(model_call_turn_history) ON operation.turn_id=active.turn_id " ++
    "CROSS JOIN model_output_item sibling ON sibling.operation_id=operation.operation_id AND sibling.item_kind=3 " ++
    "LEFT JOIN action_operation sibling_action ON sibling_action.parent_operation_id=sibling.operation_id AND sibling_action.call_ordinal=sibling.call_ordinal " ++
    "WHERE active.outcome_at IS NULL AND active.session_ref=?1 GROUP BY operation.operation_id) ";

const resolved_actions = rsql.Read(.{
    .sql = publications_sql ++ "SELECT a.action_id,a.parent_operation_id,a.call_ordinal,a.resolution_code,a.acceptance_position," ++
        content_domain.Field.columns("result", "a.resolution_content_id") ++ "," ++ reads_domain.call_line_columns("tool_call", "call_name", "call_subject", "call_") ++ "," ++ reads_domain.outcome_columns ++ "," ++ rules.render(tool_fulfillment.resolutionPublication("a", rules.of("publications.publication", .{}))) ++ " AS publication " ++
        "FROM turn active @index(turn_open) " ++
        "CROSS JOIN model_call operation @index(model_call_turn_history) ON operation.turn_id=active.turn_id " ++
        "CROSS JOIN action_operation a ON a.parent_operation_id=operation.operation_id " ++
        "CROSS JOIN model_output_item tool_call ON tool_call.operation_id=a.parent_operation_id AND tool_call.call_ordinal=a.call_ordinal " ++
        content_domain.Field.join("result", "a.resolution_content_id") ++
        reads_domain.call_line_joins("tool_call", "call_name", "call_subject") ++ " " ++
        reads_domain.outcome_join ++ " LEFT JOIN publications ON publications.operation_id=operation.operation_id " ++
        "WHERE active.outcome_at IS NULL AND active.session_ref=?1 AND a.resolution_code IS NOT NULL ORDER BY a.action_id",
    .Args = struct { session: []const u8 },
    .Row = struct {
        action_id: rsql.Positive,
        parent_operation_id: rsql.Positive,
        call_ordinal: u64,
        resolution_code: Bounded(32),
        acceptance_position: rsql.Positive,
        result_ref: rsql.Positive,
        result_length: ?u64,
        result_digest: ?[32]u8,
        result_private: ?bool,
        result_form: ?u8,
        call_tool: ?reads_domain.CallTool,
        call_gone_name: ?[32]u8,
        call_rejection: ?tool_proposal.Rejection,
        call_label: ?Description,
        call_subject: ?reads_domain.CallSubject,
        call_subject_label: ?Bounded(tool_presentation.max_label_bytes),
        outcome_text: ?Bounded(tool_presentation.max_description_bytes),
        outcome_link_at: ?u64,
        outcome_link_session: ?Bounded(session_id.max_reference_bytes),
        outcome_label: ?Bounded(tool_presentation.max_label_bytes),
        outcome_completion: ?u8,
        publication: ?rsql.Positive,
    },
    .cardinality = .each,
});

const rejected_calls = rsql.Read(.{
    .sql = publications_sql ++ "SELECT tool_call.operation_id,tool_call.call_ordinal,tool_call.rejection_code,tool_call.acceptance_position," ++
        content_domain.Field.textColumns("rejection", "tool_call.rejection_content_id") ++ "," ++ content_domain.Field.textColumns("name", "tool_call.name_content_id") ++ "," ++
        content_domain.Field.textColumns("call_id", "tool_call.call_id_content_id") ++ "," ++ content_domain.Field.textColumns("arguments", "tool_call.arguments_content_id") ++ "," ++
        "publications.publication " ++
        "FROM turn active @index(turn_open) " ++
        "CROSS JOIN model_call operation @index(model_call_turn_history) ON operation.turn_id=active.turn_id " ++
        "CROSS JOIN model_output_item tool_call ON tool_call.operation_id=operation.operation_id " ++
        content_domain.Field.join("name", "tool_call.name_content_id") ++ content_domain.Field.join("call_id", "tool_call.call_id_content_id") ++
        content_domain.Field.join("arguments", "tool_call.arguments_content_id") ++ content_domain.Field.join("rejection", "tool_call.rejection_content_id") ++
        "LEFT JOIN publications ON publications.operation_id=operation.operation_id " ++
        "WHERE active.outcome_at IS NULL AND active.session_ref=?1 AND tool_call.rejection_code IS NOT NULL " ++
        "ORDER BY tool_call.operation_id,tool_call.call_ordinal",
    .Args = struct { session: []const u8 },
    .Row = struct {
        operation_id: rsql.Positive,
        call_ordinal: u64,
        rejection_code: Bounded(32),
        acceptance_position: rsql.Positive,
        rejection_ref: rsql.Positive,
        rejection_length: ?u64,
        rejection_digest: ?[32]u8,
        rejection_private: ?bool,
        name_ref: rsql.Positive,
        name_length: ?u64,
        name_digest: ?[32]u8,
        name_private: ?bool,
        call_id_ref: rsql.Positive,
        call_id_length: ?u64,
        call_id_digest: ?[32]u8,
        call_id_private: ?bool,
        arguments_ref: rsql.Positive,
        arguments_length: ?u64,
        arguments_digest: ?[32]u8,
        arguments_private: ?bool,
        publication: ?rsql.Positive,
    },
    .cardinality = .each,
});

const actionable_permissions = rsql.Read(.{
    .sql = "SELECT action_id,permission_revision FROM action_operation WHERE action_id=(" ++ action_domain.firstApprovalSql("?1") ++ ")",
    .Args = struct { session: []const u8 },
    .Row = struct { action_id: rsql.Positive, permission_revision: rsql.Positive },
    .cardinality = .each,
});

pub const current_failures = .{
    .{ session_metadata, error.SessionReadFailed },
    .{ selected_active, error.TurnReadFailed },
    .{ selected_queued, error.MessageAdmissionReadFailed },
    .{ recent_messages, error.TurnReadFailed },
    .{ unresolved_actions, error.ActionReadFailed },
    .{ background_actions, error.ActionReadFailed },
    .{ resolved_actions, error.ActionReadFailed },
    .{ rejected_calls, error.CallReadFailed },
    .{ actionable_permissions, error.ActionReadFailed },
} ++ report_domain.session_count_failures ++ model_admission_domain.compaction_failures ++ report_domain.report_failures;

fn runCurrent(a: *EdgeReadAccess) !void {
    return store_access.runNamed(a, current_failures, error.CorruptStore);
}

const CurrentFacts = struct {
    archive: session_metadata.Row = undefined,
    archive_found: store_access.Found = .missing,
    instructions: content_domain.content_field.Result = null,
    output_schema: content_domain.content_field.Result = null,
    compaction_instructions: content_domain.content_field.Result = null,
    metadata: content_domain.content_field.Result = null,
    counts: SessionCounts,
    compaction: model_admission_domain.CompactionRead,
    work: WorkRead,
    person: report_domain.person_message.Result = null,
    first_row: report_domain.first_message.Result = null,
    active: reads_domain.First(SelectedRow) = .{},
    queued: reads_domain.First(SelectedRow) = .{},
    outcome: content_domain.content_field.Result = null,
    tools: *ToolNames,
    tools_found: store_access.Found = undefined,
};

const ToolNames = struct {
    row: set_names.Row,
    tools: [tool_defs.max_tools][]const u8,
    loaded: [tool_defs.max_tools][]const u8,
    app_row: app_names.Row = undefined,
    app_found: store_access.Found = undefined,
    app: [app_tools.max_records][]const u8 = undefined,
};

const app_names = rsql.Read(.{
    .sql = "SELECT head.app_tool_set_id AS set_id," ++ tool_set.namesSql("head.app_tool_set_id") ++ " AS names FROM session lane" ++ rsql.headRevisionSql("lane", "head") ++ "WHERE lane.session_ref=?1",
    .Args = struct { lane: []const u8 },
    .Row = struct { set_id: ?u64, names: ?Bounded(app_tools.max_names_bytes) },
    .cardinality = .optional,
});

const set_names = rsql.Read(.{
    .compound = true,
    .sql = "SELECT " ++ tool_set.currentNamesSql("s", "head", false) ++ " AS names,CASE WHEN head.loaded_tool_set_id IS NULL THEN NULL ELSE " ++ tool_set.currentNamesSql("s", "head", true) ++ " END AS loaded_names FROM session s" ++ rsql.headRevisionSql("s", "head") ++ "WHERE s.session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { names: ?Bounded(tool_set.max_names_bytes), loaded_names: ?Bounded(tool_set.max_names_bytes) },
    .cardinality = .optional,
});

fn publicAvailable(content_id: u64, metadata: content_domain.content_field.Result) error{CorruptStore}!@import("../../content_value.zig").Available {
    return content_parts.publicAvailable(.ofMetadata(content_id, metadata), null);
}

const CurrentScratch = struct { facts: CurrentFacts, tools: ToolNames };

noinline fn readCurrent(a: *EdgeReadAccess, session_ref: []const u8, profile: cli_value.ReportProfile, current: *const CurrentConfiguration, watched: anytype, pressure: *Pressure) !void {
    const scratch = a.lane.reportScratch(CurrentScratch);
    initFacts(scratch, session_ref, current);
    const facts = &scratch.facts;
    queueMetadata(a, session_ref, current, facts);
    queueHead(a, facts);
    try queueSources(a, session_ref, current, facts);
    try runCurrentReads(a, session_ref, facts, pressure);
    const counted = try facts.counts.judge();
    const values = try valuesNow(a.lane.host.io, session_ref, current, facts, counted);
    try watched.call("current", .{ profile, &values });
    var lists: ListStream(@TypeOf(watched)) = undefined;
    lists.queue(a, watched, listsFor(counted), session_ref);
    try runCurrent(a);
    try lists.finish();
    try watched.call("end", .{});
}

fn initFacts(scratch: *CurrentScratch, session_ref: []const u8, current: *const CurrentConfiguration) void {
    const compacts = configuration_domain.compacts(current);
    const policy = model_capability.compactionPolicy(current.model.slice(), compacts, current.compaction_trigger, current.output_reservation);
    const facts = &scratch.facts;
    facts.* = .{
        .counts = .{ .session = session_ref },
        .compaction = .init(session_ref, current.next_position, current.provider, current.codec, current.model.slice(), compacts, policy),
        .work = .{ .session = session_ref },
        .tools = &scratch.tools,
    };
}

fn valuesNow(io: std.Io, session_ref: []const u8, current: *const CurrentConfiguration, facts: *CurrentFacts, counted: SessionCounts.Counted) !session_report.Current {
    const compacts = configuration_domain.compacts(current);
    const policy = model_capability.compactionPolicy(current.model.slice(), compacts, current.compaction_trigger, current.output_reservation);
    const now_ms = std.math.cast(u64, try store_core.readUnixMilliseconds(io)) orelse return error.IntegerOutOfRange;
    return currentValues(session_ref, current, policy, facts, counted, now_ms);
}

fn queueMetadata(a: anytype, session_ref: []const u8, current: *const CurrentConfiguration, facts: *CurrentFacts) void {
    const metadata = content_domain.content_field;
    a.read(metadata, .{ .content_id = current.instructions_id.? }, &facts.instructions);
    if (current.output_schema_id) |content_id| a.read(metadata, .{ .content_id = content_id }, &facts.output_schema);
    if (current.compaction_instructions_id) |content_id| a.read(metadata, .{ .content_id = content_id }, &facts.compaction_instructions);
    if (current.metadata_id) |content_id| a.read(metadata, .{ .content_id = content_id }, &facts.metadata);
    a.readInto(session_metadata, .{ .session = session_ref }, &facts.archive, &facts.archive_found);
}

fn queueHead(a: anytype, facts: *CurrentFacts) void {
    facts.counts.queue(a);
    _ = facts.compaction.queue(a);
    _ = facts.work.queue(a);
}

fn queueSources(a: anytype, session_ref: []const u8, current: *const CurrentConfiguration, facts: *CurrentFacts) !void {
    a.read(report_domain.person_message, .{ .session = session_ref }, &facts.person);
    a.readInto(set_names, .{ .session = session_ref }, &facts.tools.row, &facts.tools_found);
    if (current.app_lane == null) return error.CorruptStore;
    a.readInto(app_names, .{ .lane = current.app_lane.?.slice() }, &facts.tools.app_row, &facts.tools.app_found);
    a.read(report_domain.first_message, .{ .session = session_ref }, &facts.first_row);
    a.readEach(selected_active, .{ .session = session_ref }, 1, &facts.active);
}

fn queuePending(a: anytype, session_ref: []const u8, facts: *CurrentFacts, pressure: *Pressure) !void {
    const metadata = content_domain.content_field;
    try pressure.advance(&facts.compaction);
    try facts.work.advance();

    facts.counts.queuePending(a);
    if (facts.active.row == null) a.readEach(selected_queued, .{ .session = session_ref, .cutoff = facts.counts.stopCutoff() }, 1, &facts.queued);
    if (facts.work.outcome()) |found| if (found.content_id) |content_id| a.read(metadata, .{ .content_id = content_id }, &facts.outcome);
}

fn continueCurrent(a: anytype, session_ref: []const u8, facts: *CurrentFacts, pressure: *Pressure, phase: enum { head, pending }) !bool {
    if (phase == .head) {
        try queuePending(a, session_ref, facts, pressure);
    } else {
        if (facts.work.stage != .done) try facts.work.advance();
        if (facts.compaction.stage != .done) try pressure.advance(&facts.compaction);
    }
    const work = facts.work.queue(a);
    const compaction = facts.compaction.queue(a);
    return phase == .head or work or compaction;
}

fn runCurrentReads(a: *EdgeReadAccess, session_ref: []const u8, facts: *CurrentFacts, pressure: *Pressure) !void {
    try runCurrent(a);
    _ = try continueCurrent(a, session_ref, facts, pressure, .head);
    while (true) {
        try runCurrent(a);
        if (!try continueCurrent(a, session_ref, facts, pressure, .pending)) break;
    }
}

fn currentValues(session_ref: []const u8, current: *const CurrentConfiguration, policy: model_capability.CompactionPolicy, facts: *CurrentFacts, counted: report_domain.SessionCounts.Counted, now_ms: u64) !session_report.Current {
    const outcome = facts.work.outcome();

    if (!facts.tools_found.get()) return error.CorruptStore;
    const names = facts.tools;
    const tools = try report_domain.sortedToolNames(if (names.row.names) |*joined| joined.slice() else null, &names.tools);
    const loaded_tools = if (current.loaded_tool_set_id == null)
        tools
    else
        try report_domain.sortedToolNames(if (names.row.loaded_names) |*joined| joined.slice() else null, &names.loaded);
    const declared = if (!facts.tools.app_found.get() or names.app_row.set_id == null) &.{} else try report_domain.sortedToolNames(if (names.app_row.names) |*joined| joined.slice() else null, &names.app);
    const permission_mode = try configuration_domain.permissionMode(current.permission_mode);
    const work = try facts.work.work(current.created_at, now_ms);
    const first_message = if (facts.first_row) |*found| try report_domain.firstMessage(found) else null;
    const selected = if (facts.active.row) |*row| &row.command_key else if (facts.queued.row) |*row| &row.command_key else null;
    return .{
        .reference = session_ref,
        .parent = if (current.parent_ref) |*parent| parent.slice() else null,
        .workspace = if (facts.archive_found.get()) facts.archive.workspace.slice() else "",
        .provider = current.provider,
        .model = current.model.slice(),
        .compaction_trigger = policy.compaction_trigger,
        .context_estimate = if (turn_policy.comparedPressure(facts.compaction.facts)) |value| @min(value, std.math.maxInt(i64)) else null,
        .output_reservation = policy.output_reservation,
        .compaction_trigger_override = current.compaction_trigger,
        .output_reservation_override = current.output_reservation,
        .reasoning_effort = configuration_domain.effectiveReasoningEffort(current),
        .reasoning_effort_override = current.reasoning_effort,
        .revision = current.revision,
        .tools = tools,
        .loaded_tools = loaded_tools,
        .app_tools = declared,
        .permission_mode = permission_mode,
        .instructions = try publicAvailable(current.instructions_id.?, facts.instructions),
        .output_schema = if (current.output_schema_id) |content_id| try publicAvailable(content_id, facts.output_schema) else null,
        .label = if (current.label) |*label| label.slice() else null,
        .compaction_instructions = if (current.compaction_instructions_id) |content_id| try publicAvailable(content_id, facts.compaction_instructions) else null,
        .metadata = if (current.metadata_id) |content_id| try publicAvailable(content_id, facts.metadata) else null,
        .created_at = current.created_at,
        .archive_state = if (facts.archive_found.get()) facts.archive.archive_state else .active,
        .pending_messages = counted.pending,
        .work = work,
        .latest_outcome = if (outcome) |found| .{
            .code = found.code,
            .content = if (found.content_id) |content_id| try publicAvailable(content_id, facts.outcome) else null,
        } else null,
        .peers = .{ .from_person_at = if (facts.person) |found| found.admitted_at.get() else null },
        .first_message = first_message,
        .selected_message = if (selected) |key| if (key.*) |*bytes| bytes.slice() else null else null,
        .actions = counted.actions,
        .rejected_calls = counted.rejected,
    };
}

fn List(comptime list: session_report.List, comptime S: type, comptime values: fn (*const S.Row) ValuesError!session_report.Row) type {
    return struct {
        pub const tag = list;
        pub const Statement = S;
        pub const value = values;
        limit: u64,
        read: bool,
    };
}

const current_lists = [_]type{
    List(.recent_messages, recent_messages, recentRow),
    List(.unresolved_actions, unresolved_actions, unresolvedRow),
    List(.resolved_actions, resolved_actions, resolvedRow),
    List(.rejected_calls, rejected_calls, rejectedRow),
    List(.actionable_permissions, actionable_permissions, actionableRow),
    List(.background_actions, background_actions, backgroundRow),
};

fn listsFor(counted: SessionCounts.Counted) @Tuple(&current_lists) {
    var lists: @Tuple(&current_lists) = undefined;
    inline for (current_lists, 0..) |L, i| lists[i] = .{
        .limit = if (L.tag == .recent_messages) 10 else std.math.maxInt(u64),
        .read = switch (L.tag) {
            .recent_messages => true,
            .rejected_calls => counted.rejected != 0,
            else => counted.actions != 0,
        },
    };
    return lists;
}

const Stream = struct {
    const Event = union(enum) { restart, missing, current: *const session_report.Current, open: session_report.List, row: *const session_report.Row, end, tail };
    context: *anyopaque,
    send: *const fn (*anyopaque, Event) anyerror!void,
    failed: bool = false,

    fn init(visitor: anytype, comptime profile: cli_value.ReportProfile) Stream {
        const Adapter = struct {
            fn send(context: *anyopaque, event: Event) !void {
                const target: @TypeOf(visitor) = @ptrCast(@alignCast(context));
                switch (event) {
                    .restart => if (@hasDecl(@TypeOf(target.*), "restartCurrent")) try target.restartCurrent() else return error.StoreConnectionLost,
                    .missing => try target.missing(profile),
                    .current => |values| try target.current(profile, values),
                    .open => |list| try target.open(list),
                    .row => |value| try target.row(value),
                    .end => try target.end(),
                    .tail => try target.tail(),
                }
            }
        };
        return .{ .context = visitor, .send = Adapter.send };
    }

    fn Result(comptime _: []const u8) type {
        return anyerror!void;
    }

    fn call(self: *Stream, comptime name: []const u8, args: anytype) anyerror!void {
        self.send(self.context, @unionInit(Event, name, if (args.len == 0) {} else args[0])) catch |err| {
            self.failed = true;
            return err;
        };
    }
};

pub const CurrentPage = struct {
    loan: store_core.LaneLoan = .{ .kind = .report },
    session: []const u8,
    current: CurrentConfiguration = .{},
    found: store_access.Found = undefined,
    scratch: CurrentScratch = undefined,
    stream: Stream = undefined,
    failed: ?report_domain.FailedBinding = null,
    full: ?*report_domain.ReportReply = null,
    lists: ListStream(*Stream) = undefined,
    pressure: Pressure = .{},
    weighing: ?@import("../../os/pages.zig").Mapped(PressureRead) = null,
    stage: Stage = .settings,
    step: PressureRead.Step = .local,

    const Stage = enum { settings, metadata, sources, head, pending, pressure, lists, full };

    pub fn init(self: *CurrentPage, session: []const u8, visitor: anytype) void {
        self.* = .{ .session = session, .stream = .init(visitor, .current) };
    }

    pub fn deinit(self: *CurrentPage) void {
        if (self.weighing) |mapped| {
            mapped.value.deinit();
            mapped.unmap();
        }
    }

    pub fn visitorFailed(self: *const CurrentPage) bool {
        return self.failed == null and self.stream.failed;
    }

    pub fn advance(self: *CurrentPage, a: anytype, loan: anytype, comptime event: enum { start, reply }) !bool {
        if (event == .start) {
            if (self.failed) |*read| {
                read.queue(a);
                return false;
            }
            if (self.full) |reply| self.stream = .init(reply, .full);
            if (self.stage == .lists or self.stage == .full) try self.stream.call("restart", .{});
            self.deinit();
            self.weighing = null;
            self.pressure = .{};
            self.stage = .settings;
            configuration_domain.readSaved(a, self.session, &self.current, &self.found);
            return false;
        }
        const answer = loan.receiveAnswer();
        if (self.stage != .full) answer catch |err| {
            if (store_access.statementRefused(err) and self.failed != null) return error.OperationReadFailed;
            if (store_access.statementRefused(err) and self.stage != .settings) if (store_access.failedName(a, current_failures)) |name| {
                if (name != error.StatementFailed) return name;
            };
            return err;
        };
        if (self.failed != null) return true;
        const facts = &self.scratch.facts;
        const current = &self.current;
        switch (self.stage) {
            .settings => {
                if (!self.found.get()) {
                    try self.stream.call("missing", .{});
                    return true;
                }
                try current.checkForReport();
                initFacts(&self.scratch, self.session, current);
                queueMetadata(a, self.session, current, facts);
                self.stage = .metadata;
            },
            .metadata => {
                try queueSources(a, self.session, current, facts);
                self.stage = .sources;
            },
            .sources => {
                queueHead(a, facts);
                self.stage = .head;
            },
            .head, .pending => {
                const more = continueCurrent(a, self.session, facts, &self.pressure, if (self.stage == .head) .head else .pending) catch |err| {
                    if (err != error.PartsPressureRequired) return err;
                    if (self.weighing == null) self.weighing = try @import("../../os/pages.zig").Mapped(PressureRead).map();
                    try self.pressure.prepare(self.weighing.?.value);
                    self.stage = try self.weigh(a, loan);
                    return false;
                };
                if (more) {
                    self.stage = .pending;
                } else {
                    const counted = try facts.counts.judge();
                    const values = try valuesNow(a.lane.host.io, self.session, current, facts, counted);
                    try self.stream.call("current", .{&values});
                    self.lists.queue(a, &self.stream, listsFor(counted), self.session);
                    self.stage = .lists;
                }
            },
            .pressure => {
                self.weighing.?.value.received(self.step);
                self.stage = try self.weigh(a, loan);
            },
            .lists => {
                try self.lists.finish();
                try self.stream.call("end", .{});
                if (loan.full) |*pages| {
                    self.stage = .full;
                    defer self.stream.failed = pages.visitorFailed();
                    try pages.start(a);
                    return false;
                }
                try self.stream.call("tail", .{});
                return true;
            },
            .full => {
                const pages = &loan.full.?;
                defer self.stream.failed = pages.visitorFailed();
                return pages.receive(a, loan, answer);
            },
        }
        return false;
    }

    fn weigh(self: *CurrentPage, a: anytype, loan: anytype) !Stage {
        const read = self.weighing.?.value;
        while (!read.ready) {
            self.step = try read.queueStep(loan);
            if (self.step != .local) return .pressure;
        }
        self.pressure.complete(read);
        configuration_domain.readSaved(a, self.session, &self.current, &self.found);
        return .settings;
    }
};

fn ListStream(comptime Watcher: type) type {
    const tags = comptime blk: {
        var result: [current_lists.len]session_report.List = undefined;
        for (current_lists, 0..) |L, i| result[i] = L.tag;
        break :blk result;
    };
    const Reads = comptime blk: {
        var types: [current_lists.len]type = undefined;
        for (current_lists, 0..) |L, i| types[i] = ListRead(L.Statement.Row, L.value, Watcher);
        const result = types;
        break :blk @Tuple(&result);
    };
    return struct {
        opener: ListOpener(Watcher),
        reads: Reads,

        fn queue(self: *@This(), a: anytype, watched: Watcher, lists: @Tuple(&current_lists), session: []const u8) void {
            self.opener = .{ .watched = watched, .lists = &tags };
            inline for (current_lists, 0..) |L, i| {
                self.reads[i] = .{ .opener = &self.opener, .index = i };
                if (lists[i].read) a.readEach(L.Statement, .{ .session = session }, lists[i].limit, &self.reads[i]);
            }
        }

        fn finish(self: *@This()) !void {
            inline for (&self.reads) |*read| if (read.failure) |err| return err;
            try self.opener.through(current_lists.len);
        }
    };
}

fn ListOpener(comptime Watcher: type) type {
    return struct {
        watched: Watcher,
        lists: []const session_report.List,
        opened: usize = 0,

        fn through(opener: *@This(), end: usize) !void {
            while (opener.opened < end) : (opener.opened += 1) try opener.watched.call("open", .{opener.lists[opener.opened]});
        }
    };
}

const ValuesError = error{CorruptStore};

fn ListRead(comptime Row: type, comptime values: anytype, comptime Watcher: type) type {
    const Errors = @typeInfo(@typeInfo(Watcher).pointer.child.Result("row")).error_union.error_set ||
        @typeInfo(@typeInfo(Watcher).pointer.child.Result("open")).error_union.error_set;
    return struct {
        opener: *ListOpener(Watcher),
        index: usize,
        decoded: Row = undefined,
        failure: ?(ValuesError || Errors) = null,

        pub fn visit(read: *@This(), row: *const Row) bool {
            read.visitOne(row) catch |err| {
                read.failure = err;
                return false;
            };
            return true;
        }

        fn visitOne(read: *@This(), row: *const Row) (ValuesError || Errors)!void {
            const value = try values(row);
            try read.opener.through(read.index + 1);
            try read.opener.watched.call("row", .{&value});
        }
    };
}

fn recentRow(row: *const recent_messages.Row) ValuesError!session_report.Row {
    return .{ .recent_messages = .{ .turn = row.turn_id.get(), .message = row.command_key.slice(), .outcome = row.outcome_code.slice() } };
}

fn reportedTool(row: anytype) ValuesError!struct { name: ?[]const u8, server: ?[]const u8, built_in: ?*const tool_defs.Record } {
    const server: ?[]const u8 = if (row.server) |*server| server.slice() else null;
    const tool = if (row.tool_name) |*name| name.slice() else {
        const certified = row.call_gone_name orelse return error.CorruptStore;
        if (row.name_private != null or server != null) return error.CorruptStore;
        return .{ .name = null, .server = null, .built_in = tool_defs.storedBuiltIn(&certified) };
    };
    if (row.name_private orelse return error.CorruptStore) return error.CorruptStore;
    if (row.tool_owner) |owner| {
        const record: tool_defs.Record = .{ .name = tool, .owner = owner, .server = server orelse return error.CorruptStore };
        if (!record.validMetadata()) return error.CorruptStore;
        return switch (owner) {
            .rui => .{ .name = tool, .server = null, .built_in = tool_defs.storedBuiltIn(&content_string.digest(tool)) },
            .app, .mcp => .{ .name = tool, .server = if (owner == .mcp) server else null, .built_in = null },
            .provider, .imported => error.CorruptStore,
        };
    }
    const built_in = tool_defs.storedBuiltIn(&content_string.digest(tool));
    return .{ .name = (built_in orelse return error.CorruptStore).name, .server = null, .built_in = built_in };
}

fn backgroundRow(row: *const background_actions.Row) ValuesError!session_report.Row {
    const head = row.latest_head orelse Bounded(latest_head_bytes){};
    const tool = try reportedTool(row);
    const latest: ?session_report.Background.Value = if (row.latest_ordinal) |ordinal| .{
        .ordinal = ordinal.get(),
        .published_at = (row.latest_at orelse return error.CorruptStore).get(),
        .text = try content_parts.publicAvailable(try content_domain.Field.maybe(row, "value") orelse return error.CorruptStore, null),
        .line = first_line.cut(first_line.max_line_bytes, first_line.firstTextLine(head.slice())),
    } else null;
    return .{
        .background_actions = .{
            .action = row.action_id.get(),
            .tool = tool.name,
            .server = tool.server,
            .presentation = try reads_domain.presentationOf(.of(row, "call_"), .{}, null, row.authorized, null),
            .attempted_at = if (row.attempt_at) |at| at.get() else null,
            .background_at = row.background_at.get(),
            .values = if (latest) |value| value.ordinal else 0,
            .latest_value = latest,
        },
    };
}

fn unresolvedRow(row: *const unresolved_actions.Row) ValuesError!session_report.Row {
    if (row.permission_mode == 1 and !row.authorized) return error.CorruptStore;
    const tool = try reportedTool(row);
    const core = if (tool.built_in) |built_in| !(tool_defs.storedAsksFirst(built_in.name) orelse return error.CorruptStore) else false;
    if (core and !row.authorized) return error.CorruptStore;
    return .{
        .unresolved_actions = .{
            .action = row.action_id.get(),
            .parent_operation = row.parent_operation_id.get(),
            .call_ordinal = row.call_ordinal,
            .tool = tool.name,
            .permission_revision = row.permission_revision.get(),
            .authorization = if (core) .core else if (!row.authorized) .pending else if (row.permission_mode == 1) .bypass else .allow_once,
            .call_id = try content_parts.publicAvailable(try content_domain.Field.of(row, "call_id"), null),
            .server = tool.server,
            .arguments = try content_parts.publicAvailable(try content_domain.Field.of(row, "arguments"), null),
            .presentation = try reads_domain.presentationOf(.of(row, "call_"), .{}, null, row.authorized, null),
        },
    };
}

fn resolvedRow(row: *const resolved_actions.Row) ValuesError!session_report.Row {
    return .{
        .resolved_actions = .{
            .action = row.action_id.get(),
            .parent_operation = row.parent_operation_id.get(),
            .call_ordinal = row.call_ordinal,
            .code = row.resolution_code.slice(),
            .acceptance_position = row.acceptance_position.get(),
            .result = try content_parts.publicAvailable(try content_domain.Field.of(row, "result"), .{ .action = row.action_id.get() }),
            .presentation = try reads_domain.presentationOf(.of(row, "call_"), .{ .text = row.outcome_text, .link_at = row.outcome_link_at, .link_session = row.outcome_link_session, .label = row.outcome_label, .completion = row.outcome_completion }, try presentedCode(row.resolution_code.slice()), null, optional(row.publication)),
        },
    };
}

fn rejectedRow(row: *const rejected_calls.Row) ValuesError!session_report.Row {
    return .{
        .rejected_calls = .{
            .parent_operation = row.operation_id.get(),
            .call_ordinal = row.call_ordinal,
            .code = row.rejection_code.slice(),
            .acceptance_position = row.acceptance_position.get(),
            .result = try content_parts.publicAvailable(try content_domain.Field.of(row, "rejection"), null),
            .name = try content_parts.publicAvailable(try content_domain.Field.of(row, "name"), null),
            .call_id = try content_parts.publicAvailable(try content_domain.Field.of(row, "call_id"), null),
            .arguments = try content_parts.publicAvailable(try content_domain.Field.of(row, "arguments"), null),
            .presentation = try reads_domain.presentationOf(.{ .rejection = std.meta.stringToEnum(tool_proposal.Rejection, row.rejection_code.slice()) orelse return error.CorruptStore }, .{}, try presentedCode(row.rejection_code.slice()), null, optional(row.publication)),
        },
    };
}

fn actionableRow(row: *const actionable_permissions.Row) ValuesError!session_report.Row {
    return .{ .actionable_permissions = .{ .action = row.action_id.get(), .permission_revision = row.permission_revision.get() } };
}

fn presentedCode(code: []const u8) error{CorruptStore}!tool_presentation.ToolPresentation.Code {
    return std.meta.stringToEnum(tool_presentation.ToolPresentation.Code, code) orelse error.CorruptStore;
}

const optional = rsql.Positive.optional;

test "Current reports identify frozen local and external calls without a live runner" {
    var row: background_actions.Row = undefined;
    row.tool_name = try .from("retired_local");
    row.name_private = false;
    row.tool_owner = .rui;
    row.server = .{};
    row.call_gone_name = null;
    try std.testing.expectEqualStrings("retired_local", (try reportedTool(&row)).name.?);
    row.tool_name = try .from("bash");
    row.tool_owner = .app;
    const app = try reportedTool(&row);
    try std.testing.expectEqualStrings("bash", app.name.?);
    try std.testing.expect(app.server == null and app.built_in == null);
    row.tool_owner = .mcp;
    try std.testing.expectError(error.CorruptStore, reportedTool(&row));
    row.server = try .from("docs");
    const mcp = try reportedTool(&row);
    try std.testing.expectEqualStrings("docs", mcp.server.?);
    try std.testing.expect(mcp.built_in == null);
    row.server = .{};
    for ([_]tool_defs.Owner{ .provider, .imported }) |owner| {
        row.tool_owner = owner;
        try std.testing.expectError(error.CorruptStore, reportedTool(&row));
    }
    row.tool_owner = null;
    row.server = null;
    try std.testing.expectEqualStrings("bash", (try reportedTool(&row)).built_in.?.name);
    row.tool_name = try .from("retired_local");
    try std.testing.expectError(error.CorruptStore, reportedTool(&row));
}

test "Current page separates damaged stored rows from visitor failures" {
    const Visitor = struct {
        pub fn open(_: *@This(), _: session_report.List) !void {
            return error.CorruptStore;
        }
        pub fn row(_: *@This(), _: *const session_report.Row) !void {
            unreachable;
        }
    };
    var visitor: Visitor = .{};
    var watched: Watched(*Visitor) = .{ .visitor = &visitor };
    var opener: ListOpener(*Watched(*Visitor)) = .{ .watched = &watched, .lists = &.{.unresolved_actions} };
    var read: ListRead(unresolved_actions.Row, unresolvedRow, *Watched(*Visitor)) = .{ .opener = &opener, .index = 0 };
    var damaged: unresolved_actions.Row = undefined;
    damaged.permission_mode = 1;
    damaged.authorized = false;
    try std.testing.expect(!read.visit(&damaged));
    try std.testing.expectEqual(error.CorruptStore, read.failure.?);
    try std.testing.expect(!watched.failed);
    try std.testing.expectError(error.CorruptStore, opener.through(1));
    try std.testing.expect(watched.failed);
}

test "Current collection streams more than one MiB of decoded permissions into report scratch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [@import("../../protocol.zig").max_store_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path);
    var used = std.atomic.Value(u64).init(0);
    var capture: report_domain.SessionReportCapture = .{ .io = std.testing.io, .writer = null, .budget = .{ .used = &used, .limit = 8 * 1024 * 1024 } };
    try capture.create(path[0..length], 74, false);
    defer capture.deinit();
    const reply = try std.testing.allocator.create(@import("../../session_report_reply.zig").Reply(report_domain.SessionReportCapture));
    defer std.testing.allocator.destroy(reply);
    reply.init(&capture, .{ .dispatch_fenced = false, .custody_occupied = 0, .scratch_used_bytes = 0 });
    const count = 1024 * 1024 / @sizeOf(actionable_permissions.Row) + 1;
    const Collection = struct {
        fn readEach(_: @This(), comptime S: type, _: S.Args, _: u64, reader: anytype) void {
            if (S == actionable_permissions) {
                for (1..count + 1) |id| if (!reader.visit(&.{ .action_id = .of(id), .permission_revision = .of(1) })) break;
            }
        }
    };
    const page = try std.testing.allocator.create(CurrentPage);
    defer std.testing.allocator.destroy(page);
    page.init("aaaaaa", reply);
    defer page.deinit();
    var lists: @Tuple(&current_lists) = undefined;
    inline for (&lists) |*list| list.* = .{ .limit = std.math.maxInt(u64), .read = true };
    page.lists.queue(Collection{}, &page.stream, lists, page.session);
    try std.testing.expectEqual(count, reply.rows.count);
    try page.lists.finish();
    try std.testing.expect(used.load(.monotonic) != 0);
    try page.stream.call("restart", .{});
    try std.testing.expectEqual(0, used.load(.monotonic));
    try std.testing.expectEqual(0, reply.rows.count);
    page.lists.queue(Collection{}, &page.stream, lists, page.session);
    try page.lists.finish();
    var report = try capture.seal();
    defer report.deinit();
    try std.testing.expect(report.length > 1024 * 1024);
}
