const legacy = @import("session_origin.zig");
const std = @import("std");
const history_totals = @import("../../history_totals.zig");
const connection_name = @import("../../connection.zig").Name;
pub const Capacity = @import("../../execution.zig").DispatchCapacity;
const attempt = @import("../../attempt.zig");
const attempt_settlement = @import("../../attempt_settlement.zig");
const tool_presentation = @import("../../tool_presentation.zig");
const tool_proposal = @import("../../tool_proposal.zig");
const workspace_path = @import("../../workspace_path.zig");
const activity_read = @import("../../activity_read.zig");
const content_string = @import("../../content_string.zig");
const tool_name = @import("../../tool_name.zig");
const idempotency_key = @import("../../idempotency_key.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const change_ring = @import("../../change_ring.zig");
const ready_set = @import("../../ready_set.zig");
const readiness_rule = @import("../../readiness_rule.zig");
const session_id = @import("../../session_id.zig");
const app_call = @import("app_call.zig");
const command_domain = @import("command.zig");
const tool_defs = @import("../../tool_record.zig");
const store_core = @import("../Store.zig");
const executors = @import("executors.zig");
const action_read = @import("action_read.zig");
const sourced_input = @import("sourced_input.zig");
const rsql = @import("../rsql.zig");
const tool_fulfillment = @import("tool_fulfillment.zig");
const rules = @import("../rules/rule.zig");
const content_domain = @import("content.zig");
const reads_domain = @import("reads.zig");
const sqlite = @import("../sqlite.zig");
const store_access = @import("../access.zig");
const transition = @import("../transition.zig");
const turn_domain = @import("turn.zig");
const agents_md = @import("agents_md.zig");
const content_parts = @import("content_parts.zig");
const ContentReference = content_domain.ContentReference;
const Faults = store_core.Faults;

const action_attempted_sql = std.fmt.comptimePrint("attempt_ordinal={d}", .{attempt.action_attempt_ordinal});

fn callNameSql(comptime test_sql: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM model_output_item tool_call " ++ content_domain.Field.joinStored("call_name", "tool_call.name_content_id") ++
        "WHERE tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal AND call_name.digest" ++ test_sql ++ ")";
}

const Call = struct { action_id: u64, parent_operation_id: u64, turn_id: u64, session: []const u8 };

pub fn callArgs(binding: *const ActionAttemptBinding) Call {
    return .{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id, .turn_id = binding.turn_id, .session = &binding.session };
}

pub fn mcpCallSql(comptime action_alias: []const u8, comptime operation_alias: []const u8) []const u8 {
    return "EXISTS(" ++ mcpCallSelectSql(action_alias, operation_alias, "1") ++ ")";
}

pub fn mcpServerForNameSql(comptime operation_alias: []const u8, comptime name_content: []const u8) []const u8 {
    return "(" ++ mcpToolSelectSql(operation_alias, name_content, "tool.server") ++ ")";
}

const offered_tool_join = "JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id ";

fn offerMemberSql(comptime operation_alias: []const u8) []const u8 {
    return "member.tool_set_id=" ++ operation_alias ++ ".tool_set_id ";
}

fn mcpOfferJoinsSql(comptime operation_alias: []const u8) []const u8 {
    return "JOIN tool_set_member member ON " ++ offerMemberSql(operation_alias) ++ offered_tool_join;
}

fn mcpNameSql(comptime name_bytes: []const u8) []const u8 {
    return "AND @bytes(tool.name)=" ++ name_bytes ++ " AND " ++ runnerIs(.mcp);
}

const mcp_name_sql = mcpNameSql(content_domain.Field.bytes("name"));

fn mcpToolSelectSql(comptime operation_alias: []const u8, comptime name_content: []const u8, comptime selected: []const u8) []const u8 {
    return "SELECT " ++ selected ++ " FROM tool_set_member member " ++ offered_tool_join ++
        "WHERE " ++ offerMemberSql(operation_alias) ++ mcpNameSql(content_domain.Field.bytesOf(name_content));
}

fn mcpCallSelectSql(comptime action_alias: []const u8, comptime operation_alias: []const u8, comptime selected: []const u8) []const u8 {
    return "SELECT " ++ selected ++ " FROM model_output_item tool_call " ++
        content_domain.Field.joinStored("name", "tool_call.name_content_id") ++ mcpOfferJoinsSql(operation_alias) ++
        "WHERE tool_call.operation_id=" ++ action_alias ++ ".parent_operation_id AND tool_call.call_ordinal=" ++ action_alias ++ ".call_ordinal " ++ mcp_name_sql;
}

pub fn runnerCallSql(comptime runner: tool_defs.Runner) []const u8 {
    return "EXISTS(" ++ offeredCallSelectSql("action", "operation", "1") ++ " AND " ++ runnerIs(runner) ++ ")";
}

pub const offered_name_sql = "@bytes(tool.name)=" ++ content_domain.Field.bytes("name");
const retired_sql = "(tool.owner='rui' AND NOT " ++ executors.action.available() ++ ")";

pub fn callOfferJoinsSql(comptime operation: []const u8) []const u8 {
    return content_domain.Field.joinStored("name", "tool_call.name_content_id") ++ mcpOfferJoinsSql(operation);
}

pub fn offeredCallSelectSql(comptime action: []const u8, comptime operation: []const u8, comptime selected: []const u8) []const u8 {
    return "SELECT " ++ selected ++ " FROM model_output_item tool_call " ++ callOfferJoinsSql(operation) ++
        "WHERE tool_call.operation_id=" ++ action ++ ".parent_operation_id AND tool_call.call_ordinal=" ++ action ++ ".call_ordinal AND " ++ offered_name_sql;
}

fn latestMessagePosition(comptime action: []const u8, comptime kind: @import("../../source_kind.zig").SourceKind) rules.Expr {
    return rules.of("coalesce((SELECT m.admission_position FROM admission m @index(admission_activity) WHERE m.session_ref={action}.session_ref AND m.source_kind={kind} ORDER BY m.session_ref DESC,m.source_kind DESC,m.admission_position DESC LIMIT 1),0)", .{
        .action = action,
        .kind = @backingInt(kind),
    });
}

fn messageDeclinesApproval(comptime action: []const u8) rules.Expr {
    return rules.of("({action}.approval_position IS NOT NULL AND ({person}>{action}.approval_position OR {peer}>{action}.approval_position))", .{
        .action = action,
        .person = latestMessagePosition(action, .person),
        .peer = latestMessagePosition(action, .peer),
    });
}

pub fn externalDecisionEligible(comptime action: []const u8, comptime turn: []const u8) rules.Expr {
    return rules.of("{action}.authorized=0 AND {action}.resolved_at IS NULL AND ({turn}.outcome_code IS NULL OR {action}.background_position IS NOT NULL) AND NOT {declines}", .{
        .action = action,
        .turn = turn,
        .declines = messageDeclinesApproval(action),
    });
}

fn safeAppSql(comptime action: []const u8, comptime operation: []const u8, comptime selected: []const u8) []const u8 {
    return offeredCallSelectSql(action, operation, selected) ++ " AND tool_call.session_ref=" ++ action ++
        ".session_ref AND tool.owner='app' AND tool.replay='safe' AND " ++ action ++ ".app_restarts_left IS NOT NULL";
}

fn reofferedAppSql(comptime action: []const u8, comptime operation: []const u8) []const u8 {
    return "EXISTS(" ++ safeAppSql(action, operation, "@ordered 1") ++ " AND tool.restart_limit>" ++ action ++ ".app_restarts_left)";
}

const claimed_app_sql = "(pending.app_wait_ms IS NOT NULL AND (pending.attempt_ordinal<>0 OR " ++ reofferedAppSql("pending", "source_operation") ++ "))";

fn pendingSql(comptime session: []const u8, comptime before: ?[]const u8) []const u8 {
    const open_index_range = if (before) |id| " AND pending.action_id<" ++ id else "";
    return "SELECT pending.action_id FROM action_operation pending @index(action_operation_handoff) " ++
        "JOIN model_call source_operation ON source_operation.operation_id=pending.parent_operation_id " ++
        "JOIN turn source_turn ON source_turn.turn_id=source_operation.turn_id " ++
        "WHERE pending.session_ref=" ++ session ++ open_index_range ++ " AND pending.resolved_at IS NULL AND " ++ action_read.orderedSql("pending") ++
        " AND pending.handed_off=0 AND pending.peer_outbox_id IS NULL AND pending.task_handed_at IS NULL " ++
        "AND 0=EXISTS(SELECT 1 FROM action_stop requested WHERE requested.source_action_id=pending.action_id) " ++
        "AND NOT " ++ claimed_app_sql ++ " AND ((pending.authorized=1 AND (source_turn.outcome_code IS NULL OR pending.background_position IS NOT NULL)) OR " ++
        rules.render(externalDecisionEligible("pending", "source_turn")) ++ ") " ++
        "AND CASE WHEN pending.attempt_ordinal<>0 THEN 1 WHEN " ++ rules.render(directStop("pending")) ++ " THEN 0 " ++
        "WHEN source_turn.first_admission_id<=coalesce(" ++ rules.render(command_domain.newestStopCutoff(rules.of("pending.session_ref", .{}))) ++
        ",0) THEN NOT " ++ rules.render(selectedBySessionStop("pending", "source_operation")) ++ " ELSE 1 END";
}

pub fn firstAdmissionSql(comptime session: []const u8) []const u8 {
    return pendingSql(session, null) ++ " ORDER BY pending.action_id LIMIT 1";
}

pub fn firstApprovalSql(comptime session: []const u8) []const u8 {
    return "SELECT approval.action_id FROM action_operation approval WHERE approval.action_id=(" ++ firstAdmissionSql(session) ++ ") AND approval.authorized=0";
}

pub const admission_sql = "0=EXISTS(" ++ pendingSql("action.session_ref", "action.action_id") ++ ")";

test "approval rules render the text the approval statements were built from" {
    const latest = "coalesce((SELECT m.admission_position FROM admission m @index(admission_activity) WHERE m.session_ref=a.session_ref AND m.source_kind=";
    const after = " ORDER BY m.session_ref DESC,m.source_kind DESC,m.admission_position DESC LIMIT 1),0)>a.approval_position";
    try std.testing.expectEqualStrings(
        "a.authorized=0 AND a.resolved_at IS NULL AND (t.outcome_code IS NULL OR a.background_position IS NOT NULL) AND NOT (a.approval_position IS NOT NULL AND (" ++ latest ++ "1" ++ after ++ " OR " ++ latest ++ "2" ++ after ++ "))",
        comptime rules.render(externalDecisionEligible("a", "t")),
    );
}

pub fn turnStopped(comptime session: rules.Expr, comptime turn: rules.Expr) rules.Expr {
    return rules.of("EXISTS(SELECT 1 FROM command source_stop @index(command_stop_turn) WHERE source_stop.session_ref={session} AND source_stop.selected_turn_id={turn})", .{ .session = session, .turn = turn });
}

fn cutoffStopped(comptime action: []const u8) rules.Expr {
    return rules.of("coalesce(((SELECT source_stop.action_cutoff FROM command source_stop @index(command_stop_action) WHERE source_stop.session_ref={action}.session_ref ORDER BY source_stop.session_ref DESC,source_stop.action_cutoff DESC LIMIT 1)>={action}.action_id),0)", .{ .action = action });
}

/// MySQL: statistics give an index on a column that is almost always null one distinct value,
/// and cost a keyed probe the same as a full scan unless the index is named.
pub fn directStop(comptime action: []const u8) rules.Expr {
    return rules.of("(EXISTS(SELECT 1 FROM action_stop direct_stop WHERE direct_stop.target_action_id={action}.action_id) OR " ++
        "EXISTS(SELECT 1 FROM command direct_command @index(command_action) WHERE direct_command.action_id={action}.action_id AND direct_command.kind=9 AND direct_command.accepted=1 AND direct_command.resolution_position IS NULL))", .{ .action = action });
}

pub fn selectedBySessionStop(comptime action: []const u8, comptime operation: []const u8) rules.Expr {
    return rules.of("({cutoff} OR {turn})", .{
        .cutoff = cutoffStopped(action),
        .turn = turnStopped(rules.of("{action}.session_ref", .{ .action = action }), rules.of("{operation}.turn_id", .{ .operation = operation })),
    });
}

pub fn actionStopped(comptime action: []const u8, comptime operation: []const u8) rules.Expr {
    return rules.of("({selected} OR {direct})", .{
        .selected = selectedBySessionStop(action, operation),
        .direct = directStop(action),
    });
}

pub fn stopCompleted(comptime stop: []const u8, comptime turn: []const u8, comptime end: rules.Expr) rules.Expr {
    return rules.of("({stop}.selected_turn_id IS NULL OR ({turn}.outcome_position IS NOT NULL AND ({end} IS NULL OR {turn}.outcome_position<={end}))) AND " ++
        "NOT EXISTS(SELECT 1 FROM action_operation selected_action WHERE selected_action.session_ref={stop}.session_ref AND selected_action.action_id<={stop}.action_cutoff AND " ++
        "(selected_action.acceptance_position IS NULL OR ({end} IS NOT NULL AND selected_action.acceptance_position>{end})))", .{ .stop = stop, .turn = turn, .end = end });
}

test "stop rules render the text the stop statements were built from" {
    try std.testing.expectEqualStrings("(stop.selected_turn_id IS NULL OR (t.outcome_position IS NOT NULL AND (NULL IS NULL OR t.outcome_position<=NULL))) AND NOT EXISTS(SELECT 1 FROM action_operation selected_action WHERE selected_action.session_ref=stop.session_ref AND selected_action.action_id<=stop.action_cutoff AND (selected_action.acceptance_position IS NULL OR (NULL IS NOT NULL AND selected_action.acceptance_position>NULL)))", comptime rules.render(stopCompleted("stop", "t", rules.of("NULL", .{}))));
    try std.testing.expectEqualStrings("(s.selected_turn_id IS NULL OR (t.outcome_position IS NOT NULL AND (?3 IS NULL OR t.outcome_position<=?3))) AND NOT EXISTS(SELECT 1 FROM action_operation selected_action WHERE selected_action.session_ref=s.session_ref AND selected_action.action_id<=s.action_cutoff AND (selected_action.acceptance_position IS NULL OR (?3 IS NOT NULL AND selected_action.acceptance_position>?3)))", comptime rules.render(stopCompleted("s", "t", rules.of("?3", .{}))));
}

pub fn unresolved(comptime action: []const u8) rules.Expr {
    return rules.of("{action}.resolved_at IS NULL", .{ .action = action });
}

// MySQL: comparing EXISTS to 0 or 1 keeps the stop and offer probes out of the outer join-order search.
pub fn eligible(comptime action: []const u8, comptime operation: []const u8, comptime turn: []const u8) rules.Expr {
    return rules.of("{unresolved} AND ({turn}.outcome_code IS NULL OR {action}.background_position IS NOT NULL) AND 0={stopped}", .{
        .unresolved = unresolved(action),
        .turn = turn,
        .action = action,
        .stopped = actionStopped(action, operation),
    });
}

const unstarted_sql = "action.authorized=1 AND " ++ action_read.unstarted("action") ++ " AND " ++ rules.render(eligible("action", "operation", "active"));
pub const ready_sql = unstarted_sql ++ " AND " ++ admission_sql;
pub const claimable_app_sql = unstarted_sql ++ " AND (" ++ admission_sql ++ " OR " ++ reofferedAppSql("action", "operation") ++ ")";

fn runnerIs(comptime runner: tool_defs.Runner) []const u8 {
    return executors.action.runnerTest(runner) orelse "0";
}

const runner_ready_sql = "((?2=1 AND " ++ laneSql(.mcp) ++ ") OR (?3=1 AND " ++ laneSql(.bash) ++ ") OR (" ++ laneSql(.core) ++ ") OR " ++ laneSql(.local) ++ ")";

const stop_targets_settled_sql = "NOT EXISTS(SELECT 1 FROM action_stop waiting JOIN action_operation target ON target.action_id=waiting.target_action_id " ++
    "WHERE waiting.source_action_id=action.action_id AND target.resolution_code IS NULL)";

fn laneSql(comptime lane: ready_set.Lane) []const u8 {
    comptime {
        var runners: []const tool_defs.Runner = &.{};
        for (std.enums.values(tool_defs.Runner)) |runner| {
            if (readiness_rule.laneOf(runner) == lane) runners = runners ++ .{runner};
        }
        const matches = executors.action.anyRunner(runners) orelse "0";
        return "(" ++ matches ++ ")" ++ (if (lane == .core) " AND " ++ stop_targets_settled_sql else "");
    }
}

const packed_call_sql = "action.action_id*2+(CASE WHEN arguments.content_id IS NULL THEN 1 ELSE 0 END)";

pub fn unpackCall(packed_call: u64) ready_set.Action {
    return .{ .key = packed_call >> 1, .gone = packed_call & 1 == 1 };
}

fn firstInLane(comptime lane: ready_set.Lane) []const u8 {
    return "min(CASE WHEN " ++ laneSql(lane) ++ " THEN " ++ packed_call_sql ++ " END) AS " ++ @tagName(lane);
}

pub const ready_calls_sql = "SELECT @ordered chosen.session_ref," ++ firstInLane(.core) ++ "," ++ firstInLane(.local) ++ "," ++ firstInLane(.mcp) ++ "," ++ firstInLane(.bash) ++ " " ++
    "FROM chosen CROSS JOIN " ++ ready_call_tables ++
    "WHERE action.session_ref=chosen.session_ref AND " ++ unstarted_sql ++ " AND action.action_id<=coalesce(chosen.head_action,action.action_id) AND " ++ offered_name_sql ++ " GROUP BY chosen.session_ref";

pub const ready_call_from_sql = "FROM " ++ ready_call_tables;
const ready_call_tables = "action_operation action @index(action_operation_open) JOIN model_call operation ON operation.operation_id=action.parent_operation_id AND operation.session_ref=action.session_ref " ++
    "JOIN turn active ON active.turn_id=operation.turn_id " ++
    "JOIN model_output_item tool_call ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++ callOfferJoinsSql("operation") ++
    content_domain.Field.join("arguments", "tool_call.arguments_content_id");

const slot_sql = "?1=1";

const CertifiedReadyRow = struct {
    action_id: rsql.Positive,
    parent_operation_id: rsql.Positive,
    turn_id: rsql.Positive,
    session: rsql.SessionHead,
    background: bool,
    runner: tool_defs.Runner,
    name: Bounded(tool_defs.max_name_bytes),
    server: Bounded(tool_defs.max_server_bytes),
    arguments_gone: bool,
    calling_connection: connection_name,
    permitted: bool,
    arguments_content: ?rsql.Positive,
    arguments_form: ?u8,
    consistent: bool,
    field_metadata: activity_read.FieldCertificate.Bytes,
    length0: ?u64,
    digest0: ?[32]u8,
    private0: ?bool,
    length1: ?u64,
    digest1: ?[32]u8,
    private1: ?bool,
    length2: ?u64,
    digest2: ?[32]u8,
    private2: ?bool,
};

const BashReadyRow = struct {
    id: u64,
    parent_operation_id: rsql.Positive,
    turn_id: rsql.Positive,
    head: rsql.SessionHead,
    bash_timeout_override_ms: ?rsql.Positive,
    ordered: ?bool,
    workspace: *Bounded(workspace_path.max_bytes),
    message_cutoff: u64,
    arguments_content: ?rsql.Positive,
    arguments_form: ?u8,
    consistent: bool,
    field_metadata: activity_read.FieldCertificate.Bytes,
    length0: ?u64,
    digest0: ?[32]u8,
    private0: ?bool,
    length1: ?u64,
    digest1: ?[32]u8,
    private1: ?bool,
    length2: ?u64,
    digest2: ?[32]u8,
    private2: ?bool,
};

const ReadyQuery = struct {
    key: []const u8,
    fields: []const u8,
    source: []const u8,
    offer: []const u8,
    scope: []const u8 = "",
    guard: []const u8,
};

fn ReadyRead(comptime query: ReadyQuery, comptime Args: type, comptime Row: type, comptime cardinality: rsql.Cardinality) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT " ++ query.key ++ ",action.parent_operation_id,operation.turn_id," ++ rsql.session_head_columns ++ "," ++ query.fields ++
            " FROM " ++ query.source ++ " JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
            "JOIN turn active ON active.turn_id=operation.turn_id JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
            "JOIN model_output_item tool_call ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++ query.offer ++
            content_domain.Field.join("arguments", "tool_call.arguments_content_id") ++ "WHERE " ++ query.scope ++ ready_sql ++ " AND " ++ query.guard,
        .Args = Args,
        .Row = Row,
        .cardinality = cardinality,
    });
}

const permission_join = "LEFT JOIN session_revision permission ON permission.session_ref=action.session_ref AND permission.revision=action.permission_revision ";

fn CertifiedAction(comptime from: []const u8, comptime scope: []const u8, comptime guard: []const u8, comptime Args: type) type {
    return ReadyRead(.{
        .key = "action.action_id",
        .fields = "action.background_position IS NOT NULL AS background," ++ executors.action.runnerOf() ++
            " AS runner,tool.name,tool.server,arguments.content_id IS NULL AS arguments_gone,revision.provider AS calling_connection" ++
            ",permission.revision IS NOT NULL AS permitted,arguments.content_id AS arguments_content,arguments.form AS arguments_form," ++ reads_domain.certificationColumns("tool_call", "operation", "active", "action", .{ "name", "call_id", "arguments" }),
        .source = "action_operation action" ++ from,
        .offer = "JOIN session_revision revision ON revision.session_ref=operation.session_ref AND revision.revision=operation.settings_revision " ++ callOfferJoinsSql("operation") ++
            permission_join ++ content_domain.Field.join("rejection", "tool_call.rejection_content_id") ++ content_domain.Field.join("call_id", "tool_call.call_id_content_id"),
        .scope = scope,
        .guard = offered_name_sql ++ " AND " ++ guard,
    }, Args, CertifiedReadyRow, .optional);
}

const next_guard = slot_sql ++ " AND " ++ runner_ready_sql ++ " ORDER BY action.action_id LIMIT 1";
const next_ready_action = CertifiedAction(" @index(action_operation_ready)", "", next_guard, struct { slot_free: bool, mcp_open: bool, bash_open: bool });
const ready_action_at = CertifiedAction("", "action.action_id=?4 AND ", next_guard, struct { slot_free: bool, mcp_open: bool, bash_open: bool, action_id: u64 });
pub const next_ready_action_sql = next_ready_action.sql;
fn queueNextReady(a: anytype, capacity: Capacity, next: *next_ready_action.Result) void {
    const work = capacity.workInput();
    a.read(next_ready_action, .{ .slot_free = work.hasCredit(), .mcp_open = work.mcp_open, .bash_open = work.bash_open }, next);
}

fn queueReadyCall(a: anytype, capacity: Capacity, picks: ?*const Picks, next: *next_ready_action.Result) void {
    const chosen = picks orelse return queueNextReady(a, capacity, next);
    const action_id = chosen.call orelse {
        next.* = null;
        return;
    };
    const work = capacity.workInput();
    a.read(ready_action_at, .{ .slot_free = work.hasCredit(), .mcp_open = work.mcp_open, .bash_open = work.bash_open, .action_id = action_id }, next);
}

pub const Picks = struct {
    call: ?u64,
    declined: ?u64,

    pub fn missed(picks: *const Picks, call: anytype, declined: anytype) Miss {
        return .{ .call = picks.call != null and call == null, .declined = picks.declined != null and declined == null };
    }

    pub const Miss = struct {
        call: bool = false,
        declined: bool = false,

        pub fn any(miss: Miss) bool {
            return miss.call or miss.declined;
        }
    };
};

pub fn readyDeclineSql(comptime session: []const u8) []const u8 {
    return "(SELECT min(action.action_id) FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN turn active ON active.turn_id=operation.turn_id WHERE action.session_ref=" ++ session ++ " AND " ++ declined_sql ++ ")";
}

const declined_sql = "action.resolved_at IS NULL AND action.authorized=0 " ++
    "AND ((active.outcome_code IS NULL AND active.operation_id=operation.operation_id) OR action.background_position IS NOT NULL) AND NOT " ++ rules.render(actionStopped("action", "operation")) ++ " " ++
    "AND " ++ rules.render(messageDeclinesApproval("action"));

fn MessageDeclinedAction(comptime scope: []const u8, comptime Args: type) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT action.action_id,s.session_ref AS session " ++
            "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
            "JOIN turn active ON active.turn_id=operation.turn_id JOIN session s ON s.session_ref=action.session_ref " ++
            "JOIN session_state state ON state.session_ref=s.session_ref WHERE " ++ scope ++ declined_sql ++ " ORDER BY action.action_id LIMIT 1",
        .Args = Args,
        .Row = DeclinedRow,
        .cardinality = .optional,
    });
}
const DeclinedRow = struct { action_id: rsql.Positive, session: Bounded(session_id.max_reference_bytes) };
const message_declined_action = MessageDeclinedAction("", struct {});
const declined_action_at = MessageDeclinedAction("action.action_id=?1 AND ", struct { action_id: u64 });

pub const CoreTool = tool_defs.CoreTool;

pub const CoreActionInput = struct {
    binding: ActionAttemptBinding,
    tool: CoreTool,
    calling_connection: connection_name,
    session: Bounded(session_id.max_reference_bytes),
    arguments: content_domain.StoredContent,
};

pub const CoreWork = union(enum) {
    auto_deny: struct { action_id: u64, session: Bounded(session_id.max_reference_bytes) },
    action: CoreActionInput,
    mcp: ReadyAction,
    read_image: ReadyAction,
    github_pr_watch: ReadyAction,
    timer: ReadyAction,
    unavailable_arguments: ReadyAction,
};

pub const unavailable_arguments_text = "Failed, not run: this call's arguments are no longer in the Store.";

pub const CoreSelection = struct {
    declined: message_declined_action.Result = undefined,
    ready: next_ready_action.Result = undefined,

    pub fn queue(selection: *CoreSelection, a: anytype, capacity: Capacity, picks: ?*const Picks) void {
        if (picks) |chosen| {
            if (chosen.declined) |action_id| a.read(declined_action_at, .{ .action_id = action_id }, &selection.declined) else selection.declined = null;
        } else a.read(message_declined_action, .{}, &selection.declined);
        queueReadyCall(a, capacity, picks, &selection.ready);
    }

    pub fn queueRunner(selection: *CoreSelection, a: anytype, capacity: Capacity, picks: ?*const Picks) void {
        selection.declined = null;
        queueReadyCall(a, capacity, picks, &selection.ready);
    }

    pub fn selected(selection: *const CoreSelection, comptime runner: tool_defs.Runner) !(if (runner == .core) ?CoreWork else ?ReadyAction) {
        if (runner == .core) return coreWork(selection);
        const found = if (selection.ready) |*row| row else return null;
        if (!found.permitted) return error.CorruptStore;
        return if (found.runner == runner and !found.arguments_gone) readyAction(found) else null;
    }
};

fn readyAction(found: *const @typeInfo(next_ready_action.Result).optional.child) ReadyAction {
    return .{ .session = found.session.ref, .action_id = found.action_id.get(), .runner = found.runner, .background = found.background, .server = if (found.runner == .mcp) found.server else .{} };
}

fn certifiedArguments(found: anytype) error{CorruptStore}!content_domain.StoredContent {
    const content = found.arguments_content orelse return error.CorruptStore;
    if (found.arguments_form != @backingInt(@import("../../input_parts.zig").Form.bytes)) return error.CorruptStore;
    const fields = try reads_domain.certifiedFields(found);
    const arguments = fields[@backingInt(tool_proposal.Field.arguments)] orelse return error.CorruptStore;
    return .{ .content_id = content.get(), .reference = .{ .length = arguments.length, .digest = arguments.digest } };
}

fn coreWork(selection: *const CoreSelection) !?CoreWork {
    if (selection.declined) |found| return .{ .auto_deny = .{ .action_id = found.action_id.get(), .session = found.session } };
    const found = if (selection.ready) |*row| row else return null;
    if (!found.permitted) return error.CorruptStore;
    if (found.arguments_gone) return .{ .unavailable_arguments = readyAction(found) };
    return switch (found.runner) {
        .bash => null,
        inline else => |runner| @unionInit(CoreWork, @tagName(runner), readyAction(found)),
        .core => .{
            .action = .{
                .binding = .{ .session = found.session.ref, .turn_id = found.turn_id.get(), .parent_operation_id = found.parent_operation_id.get(), .action_id = found.action_id.get() },
                .tool = tool_defs.coreTool(found.name.slice()) orelse return error.CorruptStore,
                .calling_connection = found.calling_connection,
                .session = try .from(&found.session.ref),
                .arguments = try certifiedArguments(found),
            },
        },
        .provider, .app, .imported => error.CorruptStore,
    };
}

const attempt_action = rsql.Write(.{
    .sql = "UPDATE action_operation SET " ++ action_attempted_sql ++ ",attempt_at=@now,attempt_timeout_ms=?2,sender_handle=?3 " ++
        "WHERE action_id=?1 AND session_ref=@session(?4) AND authorized=1 AND resolution_code IS NULL AND " ++ action_read.unstarted(""),
    .Args = struct { action_id: u64, timeout_ms: u64, sender_handle: []const u8, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.ActionSelectionChanged } },
});

pub fn queueAttempt(r: anytype, args: attempt_action.Args) !void {
    r.write(attempt_action, args);
    (try r.positions(args.session)).event(.action_attempted);
}

pub const ActionAttemptBinding = attempt.ActionAttemptBinding;

pub const SupersedingControl = struct {
    command_key: Bounded(idempotency_key.max_bytes),
};

pub const ActionAttemptAdmission = struct {
    ordered: bool,
    permit: ActionDispatchPermit,
    watch: ?attempt.MessageCutoff = null,
};

pub const ActionResolutionCode = enum {
    cancelled,
    succeeded,
    failed,
    timed_out,
    indeterminate,
    storage_failed,
    spawn_failed,
    infrastructure_shutdown,
};

pub const max_action_resolution_code_bytes = sqlite.maxEnumTagBytes(ActionResolutionCode);

pub const ActionSettlement = struct {
    pub const Outcome = enum { effect, session_stop };

    outcome: Outcome,
    kept: bool,
};

pub const ActionDispatchPermit = attempt.ActionDispatchPermit;

pub const ActionExecutionInput = struct {
    binding: ActionAttemptBinding,
    session: Bounded(session_id.max_reference_bytes),
    sender_handle: Bounded(32),
    arguments: ContentReference,
    timeout_ms: u64,
    runner: union(enum) {
        bash: struct { workspace: Bounded(workspace_path.max_bytes), arguments: content_domain.StoredContent },
        read_image: struct { workspace: Bounded(workspace_path.max_bytes) },
        github_pr_watch,
        timer,
        mcp: struct {
            bash_offered: bool,
            parent: ?Bounded(session_id.max_reference_bytes),
            root: Bounded(session_id.max_reference_bytes),
            name: Bounded(tool_name.max_bytes),
            remote_name: Bounded(tool_name.max_remote_bytes),
            server: Bounded(tool_defs.max_server_bytes),
            input_schema: ?ContentReference,
            metadata: ?ContentReference,
        },
    },

    fn prepare(input: *ActionExecutionInput, runner: tool_defs.Runner) void {
        input.runner = switch (runner) {
            .bash => .{ .bash = .{ .workspace = .{}, .arguments = undefined } },
            .read_image => .{ .read_image = .{ .workspace = .{} } },
            .mcp => .{ .mcp = .{ .bash_offered = false, .parent = null, .root = .{}, .name = .{}, .remote_name = .{}, .server = .{}, .input_schema = null, .metadata = null } },
            .core, .provider, .app, .imported => unreachable,
            inline else => |kind| @unionInit(@FieldType(ActionExecutionInput, "runner"), @tagName(kind), {}),
        };
    }

    pub const ImageRead = struct { workspace: []const u8, timeout_ms: u64 };
    pub fn imageRead(input: *const ActionExecutionInput) ImageRead {
        return .{ .workspace = input.runner.read_image.workspace.slice(), .timeout_ms = input.timeout_ms };
    }

    pub const McpCall = struct {
        bash_offered: bool,
        server: []const u8,
        name: []const u8,
        remote_name: []const u8,
        parent: ?[]const u8,
        root: []const u8,
    };
    pub fn mcpCall(input: *const ActionExecutionInput) McpCall {
        const mcp = &input.runner.mcp;
        return .{ .bash_offered = mcp.bash_offered, .server = mcp.server.slice(), .name = mcp.name.slice(), .remote_name = mcp.remote_name.slice(), .parent = if (mcp.parent) |*parent| parent.slice() else null, .root = mcp.root.slice() };
    }
};

pub const RecoveryPage = struct {
    pub const width = 64;
    pub const Item = struct { session: change_ring.Id, id: u64 };
    after: u64 = 0,
    mode: union(enum) { first, discover, recheck: Item } = .first,
    rows: [width]Item = undefined,
    len: usize = 0,
    chosen: ?Item = null,
    left: ?*const ready_set.LeftOut = null,

    pub fn skips(page: *const RecoveryPage, session: change_ring.Id) bool {
        return if (page.left) |left| left.contains(session) else false;
    }

    pub fn limit(page: *const RecoveryPage) u64 {
        return if (page.mode == .recheck) 1 else width;
    }

    pub fn accepts(page: *RecoveryPage, session: change_ring.Id, id: u64) bool {
        const item = Item{ .session = session, .id = id };
        page.rows[page.len] = item;
        page.len += 1;
        return switch (page.mode) {
            .first => true,
            .discover => false,
            .recheck => |wanted| std.meta.eql(item, wanted),
        };
    }

    pub fn unreadable(page: *RecoveryPage, id: u64) void {
        _ = page.accepts(@splat(0), id);
    }

    pub fn passChosen(page: *RecoveryPage) void {
        page.after = page.chosen.?.id;
    }

    pub fn advance(page: *RecoveryPage) bool {
        if (page.len < width) return false;
        page.after = page.rows[page.len - 1].id;
        page.len = 0;
        return true;
    }
};

pub const ActiveOperationFilter = struct {
    context: *const anyopaque,
    containsFn: *const fn (*const anyopaque, u64) bool,
    maximum_exclusions: usize,

    pub fn excludes(self: ActiveOperationFilter, _: *const change_ring.Id, id: u64) bool {
        return self.contains(id);
    }

    pub fn contains(self: ActiveOperationFilter, operation_id: u64) bool {
        return self.containsFn(self.context, operation_id);
    }

    pub fn empty() ActiveOperationFilter {
        return .{
            .context = &empty_active_context,
            .containsFn = containsNoActiveOperation,
            .maximum_exclusions = 0,
        };
    }
};

pub const empty_active_context: u8 = 0;

fn containsNoActiveOperation(_: *const anyopaque, _: u64) bool {
    return false;
}

pub const action_call_position = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT tool_call.session_position AS position FROM action_operation action JOIN model_output_item tool_call " ++
        "ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++
        "WHERE action.action_id=?1 AND action.session_ref=?2",
    .Args = struct { action_id: u64, session: []const u8 },
    .Row = struct { position: rsql.Positive },
    .cardinality = .optional,
});

pub fn actionContent(a: anytype, session_ref: []const u8, action_id: u64, field: tool_proposal.Field) !ContentReference {
    var found: action_call_position.Result = undefined;
    a.read(action_call_position, .{ .action_id = action_id, .session = session_ref }, &found);
    try a.run();
    const position = (found orelse return error.ActionNotFound).position.get();
    return proposalContent(try reads_domain.proposal(a, session_ref, position), field);
}

pub fn proposalContent(metadata: @import("../../activity_read.zig").ProposalMetadata, field: tool_proposal.Field) !ContentReference {
    const reference = metadata.fields[@backingInt(field)] orelse return error.ContentNotFound;
    return .{ .length = reference.length, .digest = reference.digest };
}

pub fn validateTimeout(timeout_ms: u64) error{InvalidActionTimeout}!void {
    if (timeout_ms == 0 or timeout_ms > std.math.maxInt(i64)) return error.InvalidActionTimeout;
}

pub const BashLaunch = struct {
    ids: Ids,
    arguments: ContentReference,
    content: u64,
    timeout_ms: u64,
    cutoff: u64,
    ordered: bool,

    const Ids = struct { turn_id: u64, parent_operation_id: u64, action_id: u64 };

    pub fn of(
        ids: Ids,
        arguments: activity_read.ProposalFieldReference,
        content: u64,
        form: ?u8,
        override: ?u64,
        default_timeout_ms: u64,
        cutoff: u64,
        ordered: bool,
    ) error{CorruptStore}!BashLaunch {
        if (form != @backingInt(@import("../../input_parts.zig").Form.bytes)) return error.CorruptStore;
        return .{
            .ids = ids,
            .arguments = .{ .length = arguments.length, .digest = arguments.digest },
            .content = content,
            .timeout_ms = override orelse default_timeout_ms,
            .cutoff = cutoff,
            .ordered = ordered,
        };
    }

    pub fn admit(launch: BashLaunch, input: AdmitNextBash.Input, out: *ActionExecutionInput) !ActionAttemptAdmission {
        const offer: BashOffer = .{ .timeout_ms = input.timeout_ms, .out = out };
        return offer.fill(input.handle, input.session, launch);
    }
};

test "a Bash action launch requires bytes and preserves the certified arguments and cutoff" {
    const binding: ActionAttemptBinding = .{ .session = "abcdef".*, .turn_id = 3, .parent_operation_id = 5, .action_id = 7 };
    const ids: BashLaunch.Ids = .{ .turn_id = binding.turn_id, .parent_operation_id = binding.parent_operation_id, .action_id = binding.action_id };
    const arguments: activity_read.ProposalFieldReference = .{ .length = 11, .digest = @splat(17) };
    const handle: [32]u8 = @splat('a');
    for ([_]?u64{ null, 23 }) |override| {
        for ([_]bool{ false, true }) |ordered| {
            const launch = try BashLaunch.of(ids, arguments, 13, 0, override, 19, 29, ordered);
            var input: ActionExecutionInput = undefined;
            const offer: BashOffer = .{ .timeout_ms = 19, .out = &input };
            _ = offer.workspace();
            const admission = try offer.fill(handle, binding.session, launch);
            try std.testing.expectEqualDeep(binding, admission.permit.binding);
            try std.testing.expectEqual(ordered, admission.ordered);
            try std.testing.expectEqual(29, admission.watch.?.cutoff);
            try std.testing.expectEqual(binding.session, admission.watch.?.session);
            try std.testing.expectEqualDeep(binding, input.binding);
            try std.testing.expectEqualStrings(&handle, input.sender_handle.slice());
            try std.testing.expectEqual(override orelse 19, input.timeout_ms);
            try std.testing.expectEqualDeep(ContentReference{ .length = arguments.length, .digest = arguments.digest }, input.arguments);
            try std.testing.expectEqualDeep(content_domain.StoredContent{ .content_id = 13, .reference = input.arguments }, input.runner.bash.arguments);
        }
        for ([_]?u8{ null, 1, 255 }) |form| try std.testing.expectError(error.CorruptStore, BashLaunch.of(ids, arguments, 13, form, override, 19, 29, true));
    }
}

pub const ArgumentsHead = @import("output_fields.zig").ArgumentsHead;

pub const BashReservation = struct {
    capacity: Capacity,
    timeout_ms: u64,
    out: *ActionExecutionInput,
    head: ?*ArgumentsHead = null,

    pub fn offer(reserved: BashReservation) BashOffer {
        return .{ .timeout_ms = reserved.timeout_ms, .out = reserved.out, .head = reserved.head };
    }
};

pub const BashOffer = struct {
    timeout_ms: u64,
    out: *ActionExecutionInput,
    head: ?*ArgumentsHead = null,

    pub fn workspace(offer: BashOffer) *Bounded(workspace_path.max_bytes) {
        offer.out.prepare(.bash);
        return &offer.out.runner.bash.workspace;
    }

    pub fn sender(io: std.Io) ![32]u8 {
        var random: [16]u8 = undefined;
        try std.Io.randomSecure(io, &random);
        return std.fmt.bytesToHex(random, .lower);
    }

    pub fn fill(offer: BashOffer, handle: [32]u8, session: change_ring.Id, launch: BashLaunch) !ActionAttemptAdmission {
        const out = offer.out;
        out.binding = .{
            .session = session,
            .turn_id = launch.ids.turn_id,
            .parent_operation_id = launch.ids.parent_operation_id,
            .action_id = launch.ids.action_id,
        };
        try out.session.set(&session);
        try out.sender_handle.set(&handle);
        out.arguments = launch.arguments;
        out.timeout_ms = launch.timeout_ms;
        out.runner.bash.arguments = .{ .content_id = launch.content, .reference = launch.arguments };
        return .{ .ordered = launch.ordered, .watch = .{ .cutoff = launch.cutoff, .session = session }, .permit = .{ .binding = out.binding } };
    }
};

const bash_fields = "action.bash_timeout_override_ms,permission.permission_mode=0 AS ordered," ++ legacy.pathForBirth("s.birth_id") ++ " AS workspace," ++ message_cutoff_sql ++ " AS message_cutoff,arguments.content_id AS arguments_content,arguments.form AS arguments_form," ++
    reads_domain.certificationColumns("tool_call", "operation", "active", "action", .{ "name", "call_id", "arguments" });
const bash_offer = content_domain.Field.joinStored("name", "tool_call.name_content_id") ++
    permission_join ++
    content_domain.Field.join("rejection", "tool_call.rejection_content_id") ++ content_domain.Field.join("call_id", "tool_call.call_id_content_id");

pub const AdmitNextBash = struct {
    pub const Read = ReadyRead(.{
        .key = "k.id",
        .fields = bash_fields,
        .source = "@rows(?1) k CROSS JOIN action_operation action ON action.session_ref=k.session AND action.action_id=k.id",
        .offer = bash_offer,
        .guard = "EXISTS(SELECT 1 FROM tool_set_member member " ++ offered_tool_join ++
            "WHERE " ++ offerMemberSql("operation") ++ "AND " ++ offered_name_sql ++ " AND " ++ runnerIs(.bash) ++ ")=1",
    }, rsql.RowList(struct { id: u64, session: change_ring.Id }), BashReadyRow, .each);
    pub const writes = .{
        rsql.Write(.{
            .sql = "UPDATE action_operation SET " ++ action_attempted_sql ++ ",attempt_at=@now,attempt_timeout_ms=r.timeout_ms,sender_handle=r.sender FROM @rows(?1) r " ++
                "WHERE action_operation.action_id=r.id AND action_operation.session_ref=r.session AND authorized=1 AND resolution_code IS NULL AND " ++ action_read.unstarted(""),
            .Args = rsql.RowList(struct { id: u64, session: change_ring.Id, timeout_ms: u64, sender: rsql.RowText(32) }),
            .expect = .{ .counted = .{ .otherwise = error.SetCountMiss } },
        }),
        store_access.HeadChange.Statement,
    };
    pub const ReadBuffer = Bounded(workspace_path.max_bytes);
    pub const Input = struct {
        session: change_ring.Id,
        id: u64,
        capacity: Capacity,
        timeout_ms: u64,
        handle: [32]u8,
        workspace: *ReadBuffer,
    };
    pub const Identities = struct {};
    pub const Failure = error{CorruptStore};
    pub const Effect = void;
    pub const Result = BashLaunch;
    pub const Values = struct { launch: Result, change: ?store_access.HeadChange, input: Input };

    pub fn decodeInto(row: *Read.Row, buffer: *ReadBuffer) void {
        row.workspace = buffer;
    }

    pub fn retain(row: *Read.Row, input: Input) void {
        input.workspace.* = row.workspace.*;
        row.workspace = input.workspace;
    }

    pub fn decide(row: *const Read.Row, input: Input, found: ?rsql.HeadsRead.Found) transition.Plan(@This()).Decision {
        const work = input.capacity.workInput();
        if (!work.hasCredit() or !work.bash_open) return .declined;
        const ordered = row.ordered orelse return .{ .failed = error.CorruptStore };
        const content = row.arguments_content orelse return .gone;
        const fields = reads_domain.certifiedFields(row) catch |err| return .{ .failed = err };
        const arguments = fields[@backingInt(tool_proposal.Field.arguments)] orelse return .{ .failed = error.CorruptStore };
        const launch = BashLaunch.of(.{
            .turn_id = row.turn_id.get(),
            .parent_operation_id = row.parent_operation_id.get(),
            .action_id = row.id,
        }, arguments, content.get(), row.arguments_form, rsql.Positive.optional(row.bash_timeout_override_ms), input.timeout_ms, row.message_cutoff, ordered) catch |err| return .{ .failed = err };
        var positions = store_access.Positions.of(row.head, found);
        positions.event(.action_attempted);
        return .{ .proceed = .{
            .launch = launch,
            .change = store_access.HeadChange.of(&positions) catch |err| return .{ .failed = err },
            .input = input,
        } };
    }

    pub fn rows(values: *const Values, _: Identities) transition.Plan(@This()).Writes {
        return .{ .{ .id = values.input.id, .session = values.input.session, .timeout_ms = values.launch.timeout_ms, .sender = .{ .bytes = &values.input.handle } }, values.change };
    }

    pub fn result(values: Values) Result {
        return values.launch;
    }

    pub fn effect(_: Input, _: Identities) Effect {}
};

fn localInput(comptime runner: tool_defs.Runner) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT tool_call.session_position AS position,action.session_ref AS session,action.sender_handle," ++
            "action.attempt_timeout_ms AS timeout_ms," ++ runnerCallSql(runner) ++ " AS runner_matches FROM action_operation action " ++
            "JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
            "JOIN session_revision revision ON revision.session_ref=action.session_ref AND revision.revision=action.permission_revision " ++
            "JOIN model_output_item tool_call ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++
            "WHERE action.action_id=?1 AND action.parent_operation_id=?2 AND operation.turn_id=?3 AND action.session_ref=?4 AND action." ++ action_attempted_sql ++
            " AND action.authorized=1 AND action.resolution_code IS NULL",
        .Args = Call,
        .Row = struct {
            position: ?rsql.Positive,
            session: *Bounded(session_id.max_reference_bytes),
            sender_handle: *Bounded(32),
            timeout_ms: rsql.Positive,
            runner_matches: bool,
        },
        .cardinality = .optional,
    });
}

const LocalLaunch = struct {
    directory: agents_md.workspace.Row = undefined,
    found: store_access.Found = undefined,

    fn queue(launch: *LocalLaunch, a: anytype, runner: tool_defs.Runner, session: []const u8, out: *ActionExecutionInput) void {
        out.prepare(runner);
        if (runner != .read_image) return;
        launch.directory = .{ .workspace = &out.runner.read_image.workspace };
        a.readInto(agents_md.workspace, .{ .session = session }, &launch.directory, &launch.found);
    }

    fn check(launch: *const LocalLaunch, out: *const ActionExecutionInput) !void {
        if (out.runner == .read_image and !launch.found.get()) return error.CorruptStore;
    }
};

pub fn readLocalExecutionInput(a: anytype, comptime runner: tool_defs.Runner, binding: ActionAttemptBinding, out: *ActionExecutionInput) !void {
    const input = localInput(runner);
    out.binding = binding;
    var launch: LocalLaunch = .{};
    launch.queue(a, runner, &binding.session, out);
    var row: input.Row = .{ .position = null, .session = &out.session, .sender_handle = &out.sender_handle, .timeout_ms = undefined, .runner_matches = undefined };
    var found: store_access.Found = undefined;
    a.readInto(input, callArgs(&binding), &row, &found);
    try a.run();
    if (!found.get()) return error.StaleActionAttemptBinding;
    try launch.check(out);
    const position = (row.position orelse return error.CorruptStore).get();
    const proposal = try reads_domain.proposal(a, out.session.slice(), position);
    if (!row.runner_matches) return error.StaleActionAttemptBinding;
    const reference = proposal.fields[@backingInt(tool_proposal.Field.arguments)] orelse return error.CorruptStore;
    out.arguments = .{ .length = reference.length, .digest = reference.digest };
    out.timeout_ms = row.timeout_ms.get();
}

pub const core_facts = CoreFacts(false);
pub const sending_facts = CoreFacts(true);

fn CoreFacts(comptime with_birth: bool) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT " ++ rsql.session_head_columns ++ (if (with_birth) ",s.birth_id" else "") ++ ",action.background_position IS NOT NULL AS background," ++
            rules.render(actionStopped("action", "operation")) ++ " AS stopped,tool.name AS tool " ++
            "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
            "JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
            "JOIN model_output_item tool_call ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++ callOfferJoinsSql("operation") ++
            "WHERE action.action_id=?1 AND action.parent_operation_id=?2 AND operation.turn_id=?3 AND action.session_ref=?4 " ++
            "AND action.authorized=1 AND " ++ action_read.unstarted("action") ++ " AND action.resolution_code IS NULL AND " ++ admission_sql ++ " AND " ++ offered_name_sql ++ " AND " ++ runnerIs(.core),
        .Args = Call,
        .Row = if (with_birth) struct { session: rsql.SessionHead, birth_id: u64, background: bool, stopped: bool, tool: CoreTool } else struct { session: rsql.SessionHead, background: bool, stopped: bool, tool: CoreTool },
        .cardinality = .optional,
    });
}

const claim_peer_action = rsql.Write(.{
    .sql = "UPDATE action_operation SET peer_outbox_id=?4 WHERE action_id=?1 AND parent_operation_id=?2 AND session_ref=@session(?3) " ++
        "AND authorized=1 AND resolution_code IS NULL AND " ++ action_read.unstarted(""),
    .Args = struct { action_id: u64, parent_operation_id: u64, session: rsql.SessionHead, outbox_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.StaleActionAttemptBinding } },
});

pub fn claimPeerAction(r: anytype, binding: ActionAttemptBinding, session: rsql.SessionHead, outbox_id: u64) !void {
    r.write(claim_peer_action, .{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id, .session = session, .outbox_id = outbox_id });
    (try r.positions(session)).event(.action_attempted);
}

pub const claimed_action = rsql.Read(.{
    .sql = "SELECT " ++ rsql.session_head_columns ++ ",action.parent_operation_id,operation.turn_id,action.background_position IS NOT NULL AS background " ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "WHERE action.action_id=?1 AND action.session_ref=?2 AND s.birth_id=?3 AND action.peer_outbox_id=?4 " ++
        "AND action.resolution_code IS NULL AND action.authorized=1 AND action.attempt_ordinal=0 AND " ++ callNameSql("=?5"),
    .Args = struct { action_id: u64, sender: []const u8, birth: u64, outbox_id: u64, name_digest: [32]u8 },
    .Row = struct { session: rsql.SessionHead, parent_operation_id: rsql.Positive, turn_id: rsql.Positive, background: bool },
    .cardinality = .optional,
});

const resolve_local_action = rsql.Write(.{
    .sql = "UPDATE action_operation SET resolution_code=?2,resolution_content_id=?3,acceptance_position=?4,resolved_at=@now," ++
        "outcome_text=?7,outcome_link_at=?8,outcome_link_session=?9,outcome_completion=?10 " ++
        "WHERE action_id=?1 AND parent_operation_id=?5 AND session_ref=@session(?6) AND resolution_code IS NULL AND " ++
        "((?11 IS NULL AND " ++ action_read.unstarted("") ++ ") OR peer_outbox_id=?11)",
    .Args = struct {
        action_id: u64,
        code: ActionResolutionCode,
        content_id: u64,
        position: u64,
        parent_operation_id: u64,
        session: rsql.SessionHead,
        outcome_text: ?[]const u8,
        outcome_link_at: ?u64,
        outcome_link_session: ?[]const u8,
        outcome_completion: ?u8,
        claim: ?u64,
    },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const Shown = union(enum) {
    call_line,
    outcome: ShownOutcome,
};

pub const ShownOutcome = struct {
    words: []const u8,
    session: []const u8,
    completion: tool_presentation.Completion,

    pub fn sent(words: []const u8, session: []const u8) ShownOutcome {
        _ = tool_presentation.Line.linked(words, session, "") catch unreachable;
        return .{ .words = words, .session = session, .completion = .sent };
    }
};

const Evidence = @import("../../diagnostic.zig").Evidence;
const ActionEdge = @import("../../diagnostic_read.zig").ActionEdge;
const facts_writer = @import("diagnostic.zig");

pub const known_generation = "(action.app_restarts_left IS NULL OR (frozen.restart_limit IS NOT NULL AND frozen.restart_limit>=action.app_restarts_left))";
const fact_joins = " JOIN session s ON s.session_ref=action.session_ref " ++
    "JOIN model_call operation ON operation.operation_id=action.parent_operation_id AND operation.session_ref=action.session_ref " ++ frozen_join;
pub const frozen_join = "LEFT JOIN tool_record frozen ON frozen.tool_record_id=(" ++ safeAppSql("action", "operation", "tool.tool_record_id") ++ ") ";

pub fn edgeSql() []const u8 {
    return std.fmt.comptimePrint("CASE WHEN " ++ known_generation ++ " THEN CASE WHEN " ++ action_read.inFlight("action") ++ " THEN {d} ELSE {d} END ELSE {d} END", .{ @backingInt(ActionEdge.attempted), @backingInt(ActionEdge.unattempted), @backingInt(ActionEdge.legacy_terminal) });
}

pub fn occurrenceSql() []const u8 {
    const attempted = "CASE WHEN " ++ action_read.inFlight("action") ++ " THEN 1 ELSE 0 END";
    return "CASE WHEN action.app_restarts_left IS NULL THEN " ++ attempted ++ " WHEN " ++ known_generation ++
        " THEN frozen.restart_limit-action.app_restarts_left+" ++ attempted ++ " ELSE action.acceptance_position END";
}

const action_fact = rsql.Write(.{
    .loop_debt = true,
    .sql = facts_writer.columns ++ "SELECT action.session_ref,s.created_seq,?3,action.action_id," ++ occurrenceSql() ++
        "," ++ edgeSql() ++ ",@now,NULL,?4 FROM action_operation action" ++ fact_joins ++
        "WHERE action.action_id=?2 AND action.session_ref=@session(?1) AND (action.acceptance_position IS NOT NULL OR " ++ known_generation ++ ") LIMIT 1",
    .Args = struct { session: rsql.SessionHead, id: u64, owner: u8, facts: [Evidence.encoded_len]u8 },
    .expect = .{ .at_most = 1 },
});

pub fn queueAction(r: anytype, session: rsql.SessionHead, id: u64, evidence: Evidence) void {
    r.write(action_fact, .{
        .session = session,
        .id = id,
        .owner = @backingInt(facts_writer.Owner.action),
        .facts = evidence.encode(),
    });
}

pub const cancelled_facts = rsql.Write(.{
    .sql = facts_writer.columns ++ "SELECT batch.session,s.created_seq,batch.owner,action.action_id," ++ occurrenceSql() ++
        "," ++ edgeSql() ++ ",@now,NULL,batch.facts " ++
        "FROM @rows(?1) batch JOIN action_operation action ON action.action_id=batch.id AND action.session_ref=batch.session" ++ fact_joins,
    .Args = rsql.RowList(struct { session: change_ring.Id, id: u64, owner: u8, facts: [Evidence.encoded_len]u8 }),
    .expect = .{ .counted = .{ .otherwise = error.StopSelectionChanged } },
});

pub fn queueCancellations(r: anytype, batch: anytype, session: rsql.SessionHead, ids: []const u64) void {
    batch.* = .{};
    const evidence: Evidence = .{ .primary = .{ .cause = .interrupted, .effect = .excluded } };
    for (ids) |id| batch.add(.{
        .session = session.ref,
        .id = id,
        .owner = @backingInt(facts_writer.Owner.action),
        .facts = evidence.encode(),
    });
    r.writeCount(cancelled_facts, .{ .rows = batch.args().rows }, ids.len);
}

fn failureEvidence(code: ActionResolutionCode, observed: ?Evidence) ?Evidence {
    if (code == .succeeded) return null;
    return observed orelse switch (code) {
        .succeeded => unreachable,
        .cancelled, .infrastructure_shutdown => facts_writer.interrupted,
        .timed_out, .indeterminate => .{ .primary = .{ .effect = .possible } },
        .spawn_failed => .{ .primary = .{ .cause = .{ .tool = .spawn }, .effect = .excluded } },
        .storage_failed => .{ .primary = .{ .cause = .{ .storage = .unknown } } },
        .failed => .{},
    };
}

pub fn queueResolution(a: anytype, binding: ActionAttemptBinding, session: rsql.SessionHead, code: ActionResolutionCode, content_id: u64, sized: history_totals.Sized, shown: Shown, background: bool) !void {
    try queueLocalResolution(a, binding, session, .{ .code = code, .content_id = content_id, .sized = sized, .shown = shown }, background, null);
}

pub const LocalResult = struct {
    code: ActionResolutionCode,
    failure_effect: @import("../../diagnostic.zig").Effect = .unknown,
    content_id: u64,
    sized: history_totals.Sized,
    shown: Shown,

    pub fn refused(content_id: u64, sized: history_totals.Sized) LocalResult {
        return .{ .code = .failed, .failure_effect = .excluded, .content_id = content_id, .sized = sized, .shown = .call_line };
    }
};

pub const Claim = struct {
    outbox_id: u64,
    stopped: turn_domain.stopped_turn.Result,
};

pub fn queueLocalResolution(a: anytype, binding: ActionAttemptBinding, session: rsql.SessionHead, result: LocalResult, background: bool, claim: ?Claim) !void {
    const outcome: ?ShownOutcome = switch (result.shown) {
        .call_line => null,
        .outcome => |value| value,
    };
    const position = try (try a.positions(session)).take(1);
    a.write(resolve_local_action, .{
        .action_id = binding.action_id,
        .code = result.code,
        .content_id = result.content_id,
        .position = position,
        .claim = if (claim) |c| c.outbox_id else null,
        .parent_operation_id = binding.parent_operation_id,
        .session = session,
        .outcome_text = if (outcome) |value| value.words else null,
        .outcome_link_at = if (outcome) |value| value.words.len else null,
        .outcome_link_session = if (outcome) |value| value.session else null,
        .outcome_completion = if (outcome) |value| @backingInt(value.completion) else null,
    });
    const refusal: ?Evidence = switch (result.code) {
        .failed => .{ .primary = .{ .effect = if (claim != null) .answered else result.failure_effect } },
        .cancelled => .{ .primary = .{ .cause = .interrupted, .effect = .excluded } },
        .spawn_failed => .{ .primary = .{ .cause = .{ .tool = .prepare }, .effect = .excluded } },
        else => failureEvidence(result.code, null),
    };
    if (refusal) |evidence| queueAction(a, session, binding.action_id, evidence);
    const positions = try a.positions(session);
    if (!background) positions.added(.{ .result = result.sized });
    positions.event(.{ .call_answered = .{ .operation = binding.parent_operation_id, .background = background, .attempted = claim != null } });
    if (!background) tool_fulfillment.placeGroup(a, positions, binding.parent_operation_id, position);
    if (claim) |c| try turn_domain.queueStopCompletion(a, c.stopped, binding.turn_id);
    try turn_domain.queueContinuation(a, binding.turn_id, session);
}

const attempt_session = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ rsql.session_head_columns ++ " FROM action_operation action JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "WHERE action.action_id=?1 AND action.parent_operation_id=?2 AND action.session_ref=?3 AND action." ++ action_attempted_sql,
    .Args = struct { action_id: u64, parent_operation_id: u64, session: []const u8 },
    .Row = struct { session: rsql.SessionHead },
    .cardinality = .optional,
});

const revoke_sender = rsql.Write(.{
    .sql = "UPDATE action_operation SET sender_handle=NULL WHERE action_id=?1 AND parent_operation_id=?2 AND session_ref=@session(?3) AND " ++ action_attempted_sql,
    .Args = struct { action_id: u64, parent_operation_id: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const RevokeSender = struct {
    pub const rounds = transition.rounds(.{ .attempt = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .single;
    pub fn owner(t: *const RevokeSender) transition.Owner {
        return .{ .session = t.input.binding.session };
    }
    pub const begin: ?rounds.At = .attempt;
    pub const Input = struct { binding: ActionAttemptBinding };
    pub const Result = void;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,
    found: attempt_session.Result = undefined,

    pub fn step(t: *RevokeSender, r: *transition.Round(RevokeSender), ran: ?rounds.At) !transition.Next(RevokeSender) {
        const binding = t.input.binding;
        if (ran == null) {
            r.read(attempt_session, .{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id, .session = &t.input.binding.session }, &t.found);
            return .{ .round = .attempt };
        }
        const row = t.found orelse return .{ .done = {} };
        r.write(revoke_sender, .{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id, .session = row.session });
        return .commit;
    }

    pub fn committed(_: *const RevokeSender) Result {}
};

/// MySQL: 8.4.13 scans the Session's earlier stops with session_ref equality.
/// IN with both equal Session references enables a cutoff range per Action.
pub const SupersedingStops = rsql.Read(.{
    .loop_debt = true,
    .sql = "WITH candidates AS (SELECT k.session AS session,k.id,min(cutoff.command_seq) AS cutoff_seq," ++
        "(SELECT min(selecting.command_seq) FROM command selecting @index(command_stop_turn) WHERE selecting.selected_turn_id=operation.turn_id AND selecting.session_ref=action.session_ref) AS turn_seq," ++
        rules.render(directStop("action")) ++ " AS direct_stop_found " ++
        "FROM @rows(?1) k JOIN action_operation action ON action.action_id=k.action_id AND action.session_ref=k.session AND action.parent_operation_id=k.parent_operation_id " ++
        "JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "LEFT JOIN command cutoff @index(command_stop_action) ON cutoff.session_ref IN (action.session_ref,k.session) AND cutoff.action_cutoff>=action.action_id " ++
        "WHERE action." ++ action_attempted_sql ++ " GROUP BY k.session,k.id,action.action_id,action.session_ref,operation.turn_id) " ++
        "SELECT c.id,coalesce(chosen.command_key,'rui.core/action-stop') AS command_key FROM candidates c " ++
        "LEFT JOIN command chosen ON chosen.command_seq=CASE WHEN c.turn_seq IS NULL OR c.cutoff_seq<c.turn_seq THEN c.cutoff_seq ELSE c.turn_seq END " ++
        "WHERE chosen.command_seq IS NOT NULL OR c.direct_stop_found=1",
    .Args = rsql.RowListOf(struct { id: u64, action_id: u64, parent_operation_id: u64, session: change_ring.Id }, superseded_keys),
    .Row = struct { id: u64, command_key: Bounded(idempotency_key.max_bytes) },
    .cardinality = .each,
});

pub const superseded_keys = 64;

pub fn actionSupersededByStop(a: anytype, binding: ActionAttemptBinding) !?SupersedingControl {
    var keys: SupersedingStops.Args.Buffer = .{};
    keys.add(.{ .id = 0, .session = binding.session, .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id });
    var stop: StopFound = .{};
    a.readEach(SupersedingStops, keys.args(), 1, &stop);
    try a.run();
    return stop.control;
}

const StopFound = struct {
    control: ?SupersedingControl = null,

    pub fn visit(found: *StopFound, row: *const SupersedingStops.Row) bool {
        found.control = .{ .command_key = row.command_key };
        return true;
    }
};

pub fn messageCutoffSql(comptime session: []const u8) []const u8 {
    return "coalesce((SELECT m.admission_id FROM admission m @index(admission_session_id) WHERE m.session_ref=" ++ session ++
        " ORDER BY m.session_ref DESC,m.admission_id DESC LIMIT 1),0)";
}

const message_cutoff_sql = messageCutoffSql("action.session_ref");

pub const dispatch_facts = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT operation.turn_id,action.session_ref AS session," ++ message_cutoff_sql ++ " AS message_cutoff," ++ rules.render(actionStopped("action", "operation")) ++ " AS stopped,action.background_position IS NOT NULL AS background " ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "WHERE action.action_id=?1 AND action.parent_operation_id=?2 AND action.session_ref=?3 AND action." ++ action_attempted_sql ++ " AND action.resolution_code IS NULL",
    .Args = struct { action_id: u64, parent_operation_id: u64, session: []const u8 },
    .Row = struct { turn_id: rsql.Positive, session: Bounded(change_ring.id_bytes), message_cutoff: u64, stopped: bool, background: bool },
    .cardinality = .optional,
});

pub fn validateActionDispatch(a: anytype, binding: ActionAttemptBinding, generation: u64) !attempt.MessageCutoff {
    var facts: dispatch_facts.Result = undefined;
    a.read(dispatch_facts, .{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id, .session = &binding.session }, &facts);
    try a.run();
    return dispatchWatch(binding, generation, facts);
}

pub const CheckDispatch = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always} });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .none;
    pub const begin: ?rounds.At = null;
    pub const Result = attempt.MessageCutoff;
    pub const Ordinary = store_core.Ordinary.action_attempt || error{SupersededByControl};
    binding: ActionAttemptBinding,
    generation: u64,
    staged: u64,
    facts: dispatch_facts.Result = undefined,
    pub fn owner(t: *const CheckDispatch) transition.Owner {
        return .{ .session = t.binding.session };
    }
    pub fn step(t: *CheckDispatch, r: *transition.Round(CheckDispatch), ran: ?rounds.At) !transition.Next(CheckDispatch) {
        if (ran != null) {
            var watch = try dispatchWatch(t.binding, t.generation, t.facts);
            watch.staged = t.staged;
            return .{ .done = watch };
        }
        const binding = &t.binding;
        r.read(dispatch_facts, .{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id, .session = &binding.session }, &t.facts);
        return .{ .round = .facts };
    }
};

fn dispatchWatch(binding: ActionAttemptBinding, generation: u64, facts: dispatch_facts.Result) !attempt.MessageCutoff {
    const found = facts orelse return error.StaleActionAttemptBinding;
    if (found.turn_id.get() != binding.turn_id) return error.StaleActionAttemptBinding;
    if (found.stopped) return error.SupersededByControl;
    if (found.session.len != change_ring.id_bytes) return error.CorruptStore;
    return .{ .cutoff = found.message_cutoff, .session = found.session.bytes, .generation = generation };
}

pub const message_after_launch = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT EXISTS(SELECT 1 FROM admission m WHERE m.session_ref=action.session_ref AND m.admission_id>?2 AND m.turn_id IS NULL AND " ++ rules.render(sourced_input.message("m")) ++ ") AS present FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id JOIN turn active ON active.turn_id=operation.turn_id WHERE action.action_id=?1 AND action.session_ref=?3 AND action.background_position IS NULL AND action.resolution_code IS NULL AND active.outcome_code IS NULL AND NOT " ++ rules.render(actionStopped("action", "operation")),
    .Args = struct { action_id: u64, cutoff: u64, session: []const u8 },
    .Row = struct { present: bool },
    .cardinality = .optional,
});

pub fn messageAfterLaunch(a: anytype, binding: ActionAttemptBinding, cutoff: u64) !bool {
    var result: message_after_launch.Result = undefined;
    a.read(message_after_launch, .{ .action_id = binding.action_id, .cutoff = cutoff, .session = &binding.session }, &result);
    try a.run();
    return if (result) |row| row.present else false;
}

fn ResolveAction(comptime otherwise: anyerror) type {
    return rsql.Write(.{
        .sql = "UPDATE action_operation SET resolution_code=?2,resolution_content_id=?3,acceptance_position=?4," ++
            "sender_handle=CASE WHEN app_wait_ms IS NOT NULL THEN sender_handle END,resolved_at=@now " ++
            "WHERE action_id=?1 AND parent_operation_id=?5 AND session_ref=@session(?6) AND " ++ action_attempted_sql ++ " AND resolution_code IS NULL",
        .Args = struct { action_id: u64, code: ActionResolutionCode, content_id: u64, position: u64, parent_operation_id: u64, session: rsql.SessionHead },
        .expect = .{ .exact = .{ .rows = 1, .otherwise = otherwise } },
    });
}

pub const AttemptResolution = struct {
    code: ActionResolutionCode,
    content_id: u64,
    sized: history_totals.Sized,
    evidence: ?Evidence,
    state: sourced_input.Final.State,
    completion: turn_domain.stopped_turn.Result = null,
};

pub fn resolveAttempt(r: anytype, final_input: *sourced_input.Final, binding: ActionAttemptBinding, session: rsql.SessionHead, result: AttemptResolution, comptime otherwise: anyerror) !void {
    const positions = try r.positions(session);
    const position = try positions.take(1);
    const background = result.state.background;
    if (!background) positions.added(.{ .result = result.sized });
    r.write(ResolveAction(otherwise), .{
        .action_id = binding.action_id,
        .code = result.code,
        .content_id = result.content_id,
        .position = position,
        .parent_operation_id = binding.parent_operation_id,
        .session = session,
    });
    if (failureEvidence(result.code, result.evidence)) |evidence| queueAction(r, session, binding.action_id, evidence);
    positions.event(.{ .call_answered = .{ .operation = binding.parent_operation_id, .background = background, .attempted = true } });
    if (!background) tool_fulfillment.placeGroup(r, positions, binding.parent_operation_id, position);
    try final_input.admit(r, &positions.head, binding.action_id, result.content_id, result.sized, result.state);
    try turn_domain.queueStopCompletion(r, result.completion, binding.turn_id);
    try turn_domain.queueContinuation(r, binding.turn_id, session);
}

pub const SettleAttempt = struct {
    pub const client_operation = .app_settle;
    pub fn fromClient(t: *const SettleAttempt) bool {
        return t.input.claimant != null;
    }
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .directories = .{.paged}, .expired = .{.branch}, .content = .{.branch}, .parts = .{.paged}, .capture = .{.paged} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const SettleAttempt) transition.Owner {
        return .{ .session = t.input.binding.session };
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { binding: ActionAttemptBinding, code: ActionResolutionCode, evidence: ?Evidence = null, result: []const u8, saving: *content_parts.Saving, stopped: *content_parts.Saving, captures: *agents_md.Saving, io: std.Io, claimant: ?*const [app_call.handle_bytes]u8 = null };
    pub const Result = ActionSettlement;
    pub const Ordinary = store_core.Ordinary.action_attempt;
    pub const Guards = Ordinary || error{ActionSelectionChanged};
    pub const Declined = error{};

    input: Input,
    reached: ?*agents_md.Reached = null,
    checked: usize = 0,
    unshown_bytes: ?usize = null,
    final_input: sourced_input.Final = .{},
    facts: held_facts.Result = undefined,
    code: ActionResolutionCode = undefined,
    completion: turn_domain.stopped_turn.Result = null,
    kept: bool = true,
    expiry: AppExpiry = .{},

    pub fn step(t: *SettleAttempt, r: *transition.Round(SettleAttempt), ran: ?rounds.At) !transition.Next(SettleAttempt) {
        const binding = t.input.binding;
        const at = ran orelse {
            t.input.saving.restart();
            r.read(held_facts, .{ .action_id = binding.action_id, .session = &t.input.binding.session }, &t.facts);
            if (try t.input.saving.step(r, t.input.io, r.faults()) != .round) return error.ContentChanged;
            return .{ .round = .facts };
        };
        const found = if (t.facts) |*row| row else return error.StaleActionAttemptBinding;
        if (found.parent_operation_id.get() != binding.parent_operation_id) return error.StaleActionAttemptBinding;
        switch (at) {
            .facts, .directories => {
                if (!t.input.captures.begin(r, &found.session, t.reached, &t.checked)) return .{ .round = .directories };
                const facts: attempt_settlement.Facts = .{
                    .turn_id = found.turn_id.get(),
                    .runner = found.runner,
                    .held = if (found.sender_handle) |*held| held.slice() else null,
                    .stopped = found.stopped,
                    .direct_stop = found.direct_stop,
                };
                const claimant: ?[]const u8 = if (t.input.claimant) |handle| handle else null;
                const settlement = try attempt_settlement.settle(facts, binding.turn_id, claimant, t.input.result);
                if (try t.expiry.beginIfDue(r, binding.action_id, found, &t.completion)) return .{ .round = .expired };
                var replaced = false;
                switch (settlement) {
                    .as_reported => t.code = t.input.code,
                    .stopped => |text| {
                        t.code = .cancelled;
                        t.kept = false;
                        t.input.stopped.* = try .init(.{ .text = .{ .slice = text } });
                        if (try t.input.stopped.step(r, t.input.io, r.faults()) != .round) return error.ContentChanged;
                        replaced = true;
                    },
                }
                if (found.stopped) r.read(turn_domain.stopped_turn, .{ .turn_id = binding.turn_id, .resolving_action_id = binding.action_id }, &t.completion);
                if (replaced or found.stopped) return .{ .round = .content };
                if (try t.saveResult(r, found) == .round) return .{ .round = .parts };
            },
            .expired => {
                try t.expiry.finishHeld(r, &t.final_input, binding.action_id, found, t.completion);
                t.kept = false;
                return .commit;
            },
            .content, .parts => if (try t.saveResult(r, found) == .round) return .{ .round = .parts },
            .capture => {
                const budget = if (t.unshown_bytes) |*bytes| bytes else null;
                if (!try t.input.captures.saveBounded(r, r.faults(), budget)) return .{ .round = .capture };
            },
        }
        if (t.input.captures.lookupNext(r)) return .{ .round = .capture };
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    fn saving(t: *const SettleAttempt) *content_parts.Saving {
        return if (t.kept) t.input.saving else t.input.stopped;
    }

    fn saveResult(t: *SettleAttempt, r: *transition.Round(SettleAttempt), found: *held_facts.Row) !enum { round, saved } {
        const binding = t.input.binding;
        if (r.faults().content_import) return error.InjectedContentImportFailure;
        const saved = switch (try t.saving().step(r, t.input.io, r.faults())) {
            .round => return .round,
            .saved => |saved| saved,
        };
        try resolveAttempt(r, &t.final_input, binding, found.session, .{
            .code = t.code,
            .content_id = saved.content_id,
            .sized = saved.sized(),
            .evidence = if (t.kept) t.input.evidence else null,
            .state = .{ .background = found.background, .stopped = found.stopped },
            .completion = t.completion,
        }, error.StaleActionAttemptBinding);
        return .saved;
    }

    pub fn committed(t: *const SettleAttempt) Result {
        return .{ .outcome = if (t.facts.?.stopped) .session_stop else .effect, .kept = t.kept };
    }
};

const uncertain_actions = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT action.action_id,action.sender_handle,action.session_ref AS session FROM action_operation action @index(action_operation_ready) " ++
        "JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN session_state state ON state.session_ref=action.session_ref WHERE action.resolved_at IS NULL AND action." ++ action_attempted_sql ++
        " AND NOT (action.sender_handle IS NOT NULL AND action.sender_handle>=?1 AND action.sender_handle<?2 AND " ++ runnerCallSql(.app) ++ ")" ++
        " AND action.task_handed_at IS NULL AND action.action_id>?3 ORDER BY action.action_id LIMIT ?4",
    .Args = struct { live_low: []const u8, live_high: []const u8, after: u64, limit: u64 },
    .Row = HeldRow,
    .cardinality = .each,
});

const HeldRow = struct { action_id: rsql.Positive, sender_handle: ?Bounded(app_call.handle_bytes), session: Bounded(change_ring.id_bytes) };

const line_claims = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT action.action_id,action.sender_handle,action.session_ref AS session FROM action_operation action @index(action_operation_ready) " ++
        "JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN session_state state ON state.session_ref=action.session_ref WHERE action.resolved_at IS NULL AND action.sender_handle>=?1 AND action.sender_handle<?2 AND action.resolution_code IS NULL AND action." ++ action_attempted_sql ++
        " AND " ++ runnerCallSql(.app) ++ " AND action.action_id>?3 ORDER BY action.action_id LIMIT ?4",
    .Args = struct { low: []const u8, high: []const u8, after: u64, limit: u64 },
    .Row = HeldRow,
    .cardinality = .each,
});

pub const held_facts = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ rsql.session_head_columns ++ ",action.parent_operation_id,operation.turn_id,held_turn.turn_id AS held_turn_id,action.background_position IS NOT NULL AS background," ++ attemptRunnerSql() ++ " AS runner," ++ rules.render(actionStopped("action", "operation")) ++ " AS stopped," ++ rules.render(directStop("action")) ++ " AS direct_stop,action.sender_handle,action.app_restarts_left AS restarts_left,action.app_wait_until AS wait_until,action.app_wait_ms AS wait_ms FROM action_operation action " ++
        "JOIN model_call operation ON operation.operation_id=action.parent_operation_id AND operation.session_ref=action.session_ref " ++
        "JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "LEFT JOIN turn held_turn ON held_turn.turn_id=operation.turn_id AND held_turn.session_ref=action.session_ref " ++
        "WHERE action.action_id=?1 AND (?2 IS NULL OR action.session_ref=?2) AND action.resolution_code IS NULL AND action." ++ action_attempted_sql,
    .Args = struct { action_id: u64, session: ?[]const u8 = null },
    .Row = struct { session: rsql.SessionHead, parent_operation_id: rsql.Positive, turn_id: rsql.Positive, held_turn_id: ?rsql.Positive, background: bool, runner: ?tool_defs.Runner, stopped: bool, direct_stop: bool, sender_handle: ?Bounded(app_call.handle_bytes), restarts_left: ?u64, wait_until: ?u64, wait_ms: ?u64 },
    .cardinality = .optional,
});

const offer_again = rsql.Write(.{
    .sql = "UPDATE action_operation SET attempt_ordinal=0,attempt_at=NULL,attempt_timeout_ms=NULL,sender_handle=NULL " ++
        "WHERE action_id=?1 AND session_ref=@session(?2) AND resolution_code IS NULL AND " ++ action_attempted_sql,
    .Args = struct { action_id: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.ActionSelectionChanged } },
});

const unknown_tool_indeterminate = "The Host stopped while this Action was running, and its tool is no longer known. It was not automatically repeated.";

fn indeterminateText(known: ?tool_defs.Runner) []const u8 {
    return if (known) |runner| runner.indeterminateText() else unknown_tool_indeterminate;
}

fn recoveryContent(known: ?tool_defs.Runner) error{CorruptStore}!content_domain.Import {
    const runner = known orelse return comptime blk: {
        @setEvalBranchQuota(1_000_000);
        break :blk .ofBytes(unknown_tool_indeterminate, false);
    };
    return switch (runner) {
        inline else => |kind| comptime blk: {
            @setEvalBranchQuota(1_000_000);
            break :blk .ofBytes(kind.indeterminateText(), false);
        },
        .imported, .provider => error.CorruptStore,
    };
}

test "an interrupted call whose tool the provider runs is damage" {
    try std.testing.expectError(error.CorruptStore, recoveryContent(.provider));
    try std.testing.expectError(error.CorruptStore, recoveryContent(.imported));
    _ = try recoveryContent(null);
}

fn attemptRunnerSql() []const u8 {
    return "(" ++ offeredCallSelectSql("action", "operation", executors.action.runnerOf()) ++ ")";
}

const stopped_text = attempt_settlement.direct_stop_text;

fn interruptAttempt(r: anytype, final_input: *sourced_input.Final, action_id: u64, found: *const held_facts.Row, completion: turn_domain.stopped_turn.Result, content_id: u64, sized: history_totals.Sized, otherwise: ActionResolutionCode) !void {
    try resolveAttempt(r, final_input, .{
        .session = found.session.ref,
        .action_id = action_id,
        .parent_operation_id = found.parent_operation_id.get(),
        .turn_id = found.turn_id.get(),
    }, found.session, .{
        .code = if (found.direct_stop) .cancelled else otherwise,
        .content_id = content_id,
        .sized = sized,
        .evidence = facts_writer.interrupted,
        .state = .{ .background = found.background, .stopped = found.stopped },
        .completion = completion,
    }, error.ActionSelectionChanged);
}

pub const AppExpiry = struct {
    value: content_domain.Import = undefined,
    text_bytes: ExpiryBuffer = undefined,
    text: []const u8 = &.{},

    pub fn due(until: u64, now_ms: u64) bool {
        return now_ms >= until;
    }

    fn beginIfDue(e: *AppExpiry, r: anytype, id: u64, held: *const held_facts.Row, completion: *turn_domain.stopped_turn.Result) !bool {
        if (held.runner != .app) return false;
        const until = held.wait_until orelse return error.CorruptStore;
        if (!due(until, try r.milliseconds())) return false;
        e.beginHeld(r, id, held.turn_id.get(), held.wait_ms orelse return error.CorruptStore, held.direct_stop, completion);
        return true;
    }

    pub fn beginUnclaimed(e: *AppExpiry, r: anytype, wait_ms: u64) void {
        e.lookup(r, e.expiredText(.unclaimed, wait_ms));
    }

    pub fn beginHeld(e: *AppExpiry, r: anytype, id: u64, turn_id: u64, wait_ms: u64, direct_stop: bool, completion: *turn_domain.stopped_turn.Result) void {
        e.lookup(r, if (direct_stop) stopped_text else e.expiredText(.claimed, wait_ms));
        r.read(turn_domain.stopped_turn, .{ .turn_id = turn_id, .resolving_action_id = id }, completion);
    }

    fn lookup(e: *AppExpiry, r: anytype, text: []const u8) void {
        e.text = text;
        e.value = .ofBytes(text, false);
        content_domain.lookup(r, &e.value);
    }

    pub fn save(e: *AppExpiry, r: anytype) !u64 {
        if (r.faults().content_import) return error.InjectedContentImportFailure;
        return content_domain.singleChunk(r, &e.value, e.text);
    }

    pub fn finishHeld(e: *AppExpiry, r: anytype, final: *sourced_input.Final, id: u64, held: *const held_facts.Row, completion: turn_domain.stopped_turn.Result) !void {
        const content_id = try e.save(r);
        try interruptAttempt(r, final, id, held, completion, content_id, e.value.sized(), .indeterminate);
        app_call.endWait(r, id, held.session);
        if (r.faults().before_commit) return error.InjectedCommitFailure;
    }

    const ExpiryBuffer = [96]u8;

    const Stage = enum { unclaimed, claimed };

    fn expiredText(e: *AppExpiry, stage: Stage, wait_ms: u64) []const u8 {
        const lead = switch (stage) {
            .unclaimed => "No app claimed this call within",
            .claimed => "The app claimed this call but did not answer within",
        };
        const Unit = struct { ms: u64, name: []const u8 };
        const units = [_]Unit{ .{ .ms = 3_600_000, .name = "hour" }, .{ .ms = 60_000, .name = "minute" }, .{ .ms = 1_000, .name = "second" } };
        for (units) |unit| if (wait_ms % unit.ms == 0) {
            const count = wait_ms / unit.ms;
            return std.fmt.bufPrint(&e.text_bytes, "{s} {d} {s}{s}.", .{ lead, count, unit.name, if (count == 1) "" else "s" }) catch unreachable;
        };
        return std.fmt.bufPrint(&e.text_bytes, "{s} {d} ms.", .{ lead, wait_ms }) catch unreachable;
    }

    test "the expiry text names the stage and the wait in its largest whole unit" {
        var expiry: AppExpiry = .{};
        const cases = [_]struct { Stage, u64, []const u8 }{
            .{ .unclaimed, 900_000, "No app claimed this call within 15 minutes." },
            .{ .unclaimed, 60_000, "No app claimed this call within 1 minute." },
            .{ .unclaimed, 3_600_000, "No app claimed this call within 1 hour." },
            .{ .unclaimed, 7_200_000, "No app claimed this call within 2 hours." },
            .{ .unclaimed, 90_000, "No app claimed this call within 90 seconds." },
            .{ .unclaimed, 1_000, "No app claimed this call within 1 second." },
            .{ .unclaimed, 1_500, "No app claimed this call within 1500 ms." },
            .{ .unclaimed, std.math.maxInt(u64), "No app claimed this call within 18446744073709551615 ms." },
            .{ .claimed, 600_000, "The app claimed this call but did not answer within 10 minutes." },
            .{ .claimed, std.math.maxInt(u64), "The app claimed this call but did not answer within 18446744073709551615 ms." },
        };
        for (cases) |case| try std.testing.expectEqualStrings(case[2], expiry.expiredText(case[0], case[1]));
    }
};

const UncertainChoice = struct {
    page: *RecoveryPage,
    active: ActiveOperationFilter,
    home: ?@import("../../store_slice.zig").Home = null,
    open: ?app_call.OpenLine = null,
    chosen: ?u64 = null,
    decoded: HeldRow = undefined,

    pub fn unreadable(choice: *UncertainChoice) bool {
        choice.page.unreadable(choice.decoded.action_id.get());
        return true;
    }

    pub fn visit(choice: *UncertainChoice, row: *const HeldRow) bool {
        if (!choice.page.accepts(row.session.bytes, row.action_id.get())) return true;
        if (choice.home) |target| if (!target.owns(&row.session.bytes)) return true;
        if (choice.active.excludes(&row.session.bytes, row.action_id.get())) return true;
        if (choice.open) |open| {
            const handle = row.sender_handle orelse return true;
            if (open.holds(handle.slice())) return true;
        }
        if (row.session.len != change_ring.id_bytes) return true;
        if (choice.page.skips(row.session.bytes)) return true;
        choice.chosen = row.action_id.get();
        choice.page.chosen = .{ .session = row.session.bytes, .id = row.action_id.get() };
        return false;
    }
};

pub const RecoverUncertain = struct {
    pub const client_operation = .app_cutoff;
    pub const answers_damaged = true;
    pub fn fromClient(t: *const RecoverUncertain) bool {
        return t.input.scope == .closed;
    }
    pub const rounds = transition.rounds(.{ .scan = .{.always}, .facts = .{.always}, .completion = .{.branch}, .expired = .{.branch} });
    pub const round_budget = 3;
    pub const commit: transition.Commit = .transaction;
    pub const scans_sessions: transition.Scan = .routed;
    pub const begin: ?rounds.At = .facts;
    pub const Scope = union(enum) { host: app_call.Range, closed: Closed };
    pub const Closed = struct { instance: app_call.Range, open: app_call.OpenLine, home: ?@import("../../store_slice.zig").Home = null };
    pub const Input = struct { active: ActiveOperationFilter, scope: Scope, page: *RecoveryPage };
    pub const Result = transition.Routed(bool);
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{ActionSelectionChanged};
    pub const Declined = error{};

    input: Input,
    final_input: sourced_input.Final = .{},
    choice: UncertainChoice = undefined,
    facts: held_facts.Result = undefined,
    expiry: AppExpiry = .{},
    cut: app_call.CutOff = .indeterminate,
    content: content_domain.Import = undefined,
    completion: turn_domain.stopped_turn.Result = undefined,

    pub fn step(t: *RecoverUncertain, r: *transition.Round(RecoverUncertain), ran: ?rounds.At) !transition.Next(RecoverUncertain) {
        const at = ran orelse {
            const page = t.input.page;
            page.len = 0;
            page.chosen = null;
            t.choice = .{ .active = t.input.active, .page = page };
            const limit = page.limit();
            switch (t.input.scope) {
                .host => |*live| r.readEach(uncertain_actions, .{ .live_low = &live.low, .live_high = &live.high, .after = page.after, .limit = limit }, limit, &t.choice),
                .closed => |*closed| {
                    t.choice.home = closed.home;
                    t.choice.open = closed.open;
                    r.readEach(line_claims, .{ .low = &closed.instance.low, .high = &closed.instance.high, .after = page.after, .limit = limit }, limit, &t.choice);
                },
            }
            return .{ .round = .scan };
        };
        const action_id = t.choice.chosen orelse return .{ .done = .{ .done = false } };
        switch (at) {
            .scan => {
                r.read(held_facts, .{ .action_id = action_id }, &t.facts);
                return .{ .round = .facts };
            },
            .facts => {
                const found = t.facts orelse {
                    if (r.discovered(&t.input.page.chosen.?.session)) |away| return .{ .done = .{ .routed = away } };
                    return error.SessionDamaged;
                };
                if (r.discovered(&found.session.ref)) |away| return .{ .done = .{ .routed = away } };
                if (found.held_turn_id == null) return error.SessionDamaged;
                if (try t.expiry.beginIfDue(r, action_id, &found, &t.completion)) return .{ .round = .expired };
                t.cut = if (found.direct_stop or found.stopped or found.runner != .app) .indeterminate else app_call.decide(found.restarts_left);
                if (t.cut == .offer_again) {
                    queueAction(r, found.session, action_id, facts_writer.interrupted);
                    try app_call.restartWait(r, action_id, found.session);
                    r.write(offer_again, .{ .action_id = action_id, .session = found.session });
                    (try r.positions(found.session)).event(.action_offered_again);
                    return .commit;
                }
                t.content = if (found.direct_stop) .ofBytes(stopped_text, false) else if (t.cut == .restart_limit) comptime blk: {
                    @setEvalBranchQuota(1_000_000);
                    break :blk .ofBytes(app_call.restart_limit_text, false);
                } else switch (t.input.scope) {
                    .host => try recoveryContent(found.runner),
                    .closed => comptime blk: {
                        @setEvalBranchQuota(1_000_000);
                        break :blk .ofBytes(app_call.cut_off_text, false);
                    },
                };
                content_domain.lookup(r, &t.content);
                r.read(turn_domain.stopped_turn, .{ .turn_id = found.turn_id.get(), .resolving_action_id = action_id }, &t.completion);
                return .{ .round = .completion };
            },
            .expired => {
                try t.expiry.finishHeld(r, &t.final_input, action_id, &t.facts.?, t.completion);
                return .commit;
            },
            .completion => {
                const found = &t.facts.?;
                const text = if (found.direct_stop) stopped_text else if (t.cut == .restart_limit) app_call.restart_limit_text else switch (t.input.scope) {
                    .host => indeterminateText(found.runner),
                    .closed => app_call.cut_off_text,
                };
                const content_id = try content_domain.singleChunk(r, &t.content, text);
                try interruptAttempt(r, &t.final_input, action_id, found, t.completion, content_id, t.content.sized(), if (t.cut == .restart_limit) .failed else .indeterminate);
                return .commit;
            },
        }
    }

    pub fn committed(_: *const RecoverUncertain) Result {
        return .{ .done = true };
    }
};

const ready_facts_sql = "SELECT action.action_id," ++ action_read.orderedSql("action") ++ " AS ordered," ++ message_cutoff_sql ++ " AS message_cutoff,action.parent_operation_id,operation.turn_id," ++ rsql.session_head_columns ++ ",action.background_position IS NOT NULL AS background " ++
    "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
    "JOIN turn active ON active.turn_id=operation.turn_id JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref ";
const ReadyFacts = struct { action_id: rsql.Positive, ordered: bool, message_cutoff: u64, parent_operation_id: rsql.Positive, turn_id: rsql.Positive, session: rsql.SessionHead, background: bool };

fn readyFacts(comptime runner: tool_defs.Runner) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = ready_facts_sql ++
            "WHERE action.action_id=?1 AND action.session_ref=?2 AND " ++ ready_sql ++ " AND " ++ runnerCallSql(runner),
        .Args = struct { action_id: u64, session: []const u8 },
        .Row = ReadyFacts,
        .cardinality = .optional,
    });
}

pub const ReadyAction = struct {
    session: change_ring.Id,
    action_id: u64,
    runner: tool_defs.Runner,
    background: bool = false,
    server: Bounded(tool_defs.max_server_bytes) = .{},
};

fn queueReadyFacts(a: anytype, selected: *const ReadyAction, facts: *?ReadyFacts) void {
    switch (selected.runner) {
        inline else => |runner| a.read(readyFacts(runner), .{ .action_id = selected.action_id, .session = &selected.session }, facts),
        .provider, .app, .imported => unreachable,
    }
}

fn resolveUnattempted(r: anytype, found: *const ReadyFacts, code: ActionResolutionCode, text: []const u8, content: *content_domain.Import, final_input: *sourced_input.Final) !void {
    if (r.faults().content_import) return error.InjectedContentImportFailure;
    const content_id = try content_domain.singleChunk(r, content, text);
    const result: LocalResult = if (code == .failed) .refused(content_id, content.sized()) else .{
        .code = code,
        .content_id = content_id,
        .sized = content.sized(),
        .shown = .call_line,
    };
    try queueLocalResolution(r, .{ .session = found.session.ref, .action_id = found.action_id.get(), .parent_operation_id = found.parent_operation_id.get(), .turn_id = found.turn_id.get() }, found.session, result, found.background, null);
    try final_input.admit(r, &found.session, found.action_id.get(), content_id, content.sized(), .{ .background = found.background, .stopped = false });
    if (r.faults().before_commit) return error.InjectedCommitFailure;
}

pub const retired_action_sql = retired_action.sql;
const retired_action = rsql.Read(.{
    .sql = ready_facts_sql ++
        "JOIN model_output_item tool_call ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++ callOfferJoinsSql("operation") ++
        "WHERE action.action_id>?1 AND action.authorized=?2 AND " ++ action_read.unstarted("action") ++ " AND " ++ rules.render(eligible("action", "operation", "active")) ++
        " AND (action.authorized=1 OR NOT " ++ rules.render(messageDeclinesApproval("action")) ++ ")" ++
        " AND " ++ offered_name_sql ++ " AND " ++ retired_sql ++ " ORDER BY action.action_id LIMIT 1",
    .Args = struct { after: u64, authorized: bool },
    .Row = ReadyFacts,
    .cardinality = .each,
});

const RetiredChoice = struct {
    seen: *u64,
    chosen: bool = false,
    decoded: ReadyFacts = undefined,

    pub fn unreadable(choice: *RetiredChoice) bool {
        choice.seen.* = choice.decoded.action_id.get();
        return true;
    }

    pub fn visit(choice: *RetiredChoice, row: *const ReadyFacts) bool {
        choice.seen.* = row.action_id.get();
        choice.chosen = true;
        return false;
    }
};

pub const RetireOne = struct {
    pub const answers_damaged = true;
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .content = .{.branch} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const scans_sessions: transition.Scan = .routed;
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { after: u64, authorized: bool, seen: *u64 };
    pub const Result = transition.Routed(bool);
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{};
    pub const Declined = error{};

    const text = @import("../../call_classification.zig").removed_tool_result;
    input: Input,
    choice: RetiredChoice = undefined,
    content: content_domain.Import = undefined,
    final_input: sourced_input.Final = .{},

    pub fn step(t: *RetireOne, r: *transition.Round(RetireOne), ran: ?rounds.At) !transition.Next(RetireOne) {
        const at = ran orelse {
            t.choice = .{ .seen = t.input.seen };
            r.readEach(retired_action, .{ .after = t.input.after, .authorized = t.input.authorized }, 1, &t.choice);
            return .{ .round = .facts };
        };
        if (!t.choice.chosen) return .{ .done = .{ .done = t.input.seen.* != t.input.after } };
        const found = &t.choice.decoded;
        if (at == .facts) {
            if (r.discovered(&found.session.ref)) |away| return .{ .done = .{ .routed = away } };
            t.content = .ofBytes(text, false);
            content_domain.lookup(r, &t.content);
            return .{ .round = .content };
        }
        try resolveUnattempted(r, found, .failed, text, &t.content, &t.final_input);
        return .commit;
    }

    pub fn committed(_: *const RetireOne) Result {
        return .{ .done = true };
    }
};

pub const ResolveSelected = struct {
    pub const answers_damaged = true;
    pub const rounds = transition.rounds(.{ .facts = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const ResolveSelected) transition.Owner {
        return .{ .session = t.input.selected.session };
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { selected: ReadyAction, code: ActionResolutionCode, text: []const u8 };
    pub const Result = void;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,
    final_input: sourced_input.Final = .{},
    facts: ?ReadyFacts = undefined,
    content: content_domain.Import = undefined,

    pub fn step(t: *ResolveSelected, r: *transition.Round(ResolveSelected), ran: ?rounds.At) !transition.Next(ResolveSelected) {
        if (ran == null) {
            t.content = .ofBytes(t.input.text, false);
            queueReadyFacts(r, &t.input.selected, &t.facts);
            content_domain.lookup(r, &t.content);
            return .{ .round = .facts };
        }
        const found = if (t.facts) |*row| row else return .commit;
        try resolveUnattempted(r, found, t.input.code, t.input.text, &t.content, &t.final_input);
        return .commit;
    }

    pub fn committed(_: *const ResolveSelected) Result {}
};

const local_ready = CertifiedAction("", "action.action_id=?1 AND action.session_ref=?2 AND ", laneSql(.local), struct { action_id: u64, session: []const u8 });

pub const LocalInput = struct {
    execution: ActionExecutionInput,
    arguments: content_domain.StoredContent,

    pub fn forLaunch(local: *const LocalInput, binding: ActionAttemptBinding) *const ActionExecutionInput {
        std.debug.assert(std.meta.eql(binding, local.execution.binding));
        return &local.execution;
    }
};

pub const AdmitSelected = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const AdmitSelected) transition.Owner {
        return .{ .session = t.input.selected.session };
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { io: std.Io, selected: ReadyAction, timeout_ms: u64, local: ?*LocalInput = null };
    pub const Result = ?ActionAttemptAdmission;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{ActionSelectionChanged};
    pub const Declined = error{};
    pub const answers_damaged = true;

    input: Input,
    facts: ?ReadyFacts = undefined,
    sender: [32]u8 = undefined,
    local: local_ready.Result = undefined,
    launch: LocalLaunch = .{},

    pub fn step(t: *AdmitSelected, r: *transition.Round(AdmitSelected), ran: ?rounds.At) !transition.Next(AdmitSelected) {
        if (ran == null) {
            if (t.input.selected.runner == .bash) return .{ .done = null };
            queueReadyFacts(r, &t.input.selected, &t.facts);
            if (t.input.local) |local| {
                const selected = &t.input.selected;
                t.launch.queue(r, selected.runner, &selected.session, &local.execution);
                r.read(local_ready, .{ .action_id = selected.action_id, .session = &selected.session }, &t.local);
            }
            return .{ .round = .facts };
        }
        const found = t.facts orelse return .commit;
        if (found.background != t.input.selected.background) {
            t.facts = null;
            return .commit;
        }
        var random: [16]u8 = undefined;
        try std.Io.randomSecure(t.input.io, &random);
        t.sender = std.fmt.bytesToHex(random, .lower);
        if (t.input.local) |local| {
            const row = if (t.local) |*row| row else return error.CorruptStore;
            if (!row.permitted or row.runner != t.input.selected.runner) return error.CorruptStore;
            try t.launch.check(&local.execution);
            local.arguments = try certifiedArguments(row);
            local.execution.binding = t.binding(found);
            local.execution.session = try .from(&found.session.ref);
            local.execution.sender_handle = try .from(&t.sender);
            local.execution.arguments = local.arguments.reference;
            local.execution.timeout_ms = t.input.timeout_ms;
        }
        try queueAttempt(r, .{ .action_id = t.input.selected.action_id, .sender_handle = &t.sender, .session = found.session, .timeout_ms = t.input.timeout_ms });
        if (r.faults().attempt_before_commit) return error.InjectedAttemptCommitFailure;
        return .commit;
    }

    fn binding(t: *const AdmitSelected, found: ReadyFacts) ActionAttemptBinding {
        return .{ .session = found.session.ref, .action_id = t.input.selected.action_id, .parent_operation_id = found.parent_operation_id.get(), .turn_id = found.turn_id.get() };
    }

    pub fn committed(t: *const AdmitSelected) Result {
        const found = t.facts orelse return null;
        return .{ .ordered = found.ordered, .permit = .{ .binding = t.binding(found) } };
    }

    pub fn watch(t: *const AdmitSelected) attempt.MessageCutoff {
        const found = t.facts.?;
        return .{ .session = found.session.ref, .cutoff = found.message_cutoff };
    }
};
const mcp_input = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT tool_call.session_position AS position,action.session_ref AS session,coalesce(action.sender_handle,'') AS sender_handle," ++
        content_domain.Field.bytes("name") ++ " AS name,tool.remote_name,tool.server," ++ content_domain.Field.textColumns("input_schema", "tool.input_schema_content_id") ++ ",action.attempt_timeout_ms AS timeout_ms," ++
        "EXISTS(SELECT 1 FROM tool_set_member bash_member JOIN tool_record bash_tool ON bash_tool.tool_record_id=bash_member.tool_record_id " ++
        "WHERE bash_member.tool_set_id=operation.tool_set_id AND " ++ (executors.action.withTool("bash_tool").runnerTest(.bash) orelse "0") ++ ") AS bash_offered," ++
        "(SELECT m.metadata_content_id FROM session_revision m WHERE m.session_ref=action.session_ref AND m.revision=operation.settings_revision) AS metadata_id FROM action_operation action " ++
        "JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN model_output_item tool_call ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++
        content_domain.Field.joinStored("name", "tool_call.name_content_id") ++
        "JOIN tool_set_member member ON member.tool_set_id=operation.tool_set_id " ++
        "JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id " ++ mcp_name_sql ++ " " ++
        content_domain.Field.join("input_schema", "tool.input_schema_content_id") ++
        "WHERE action.action_id=?1 AND action.parent_operation_id=?2 AND operation.turn_id=?3 AND action.session_ref=?4 AND action." ++ action_attempted_sql ++
        " AND (action.sender_handle IS NOT NULL OR action.task_handed_at IS NOT NULL)" ++
        " AND action.resolution_code IS NULL AND " ++ mcpCallSql("action", "operation"),
    .Args = Call,
    .Row = struct { position: ?rsql.Positive, session: *Bounded(session_id.max_reference_bytes), sender_handle: *Bounded(32), name: *Bounded(tool_name.max_bytes), remote_name: *Bounded(tool_name.max_remote_bytes), server: *Bounded(tool_defs.max_server_bytes), input_schema_ref: rsql.Positive, input_schema_length: ?u64, input_schema_digest: ?[32]u8, input_schema_private: ?bool, timeout_ms: rsql.Positive, bash_offered: bool, metadata_id: ?rsql.Positive },
    .cardinality = .optional,
});
test "MCP execution input uses each engine's tool-name content layout" {
    const mysql = comptime mcp_input.mysql.prepared();
    const name_bytes = "CASE WHEN name.content_id IS NOT NULL THEN coalesce(name.head,X'') END";
    try std.testing.expect(std.mem.indexOf(u8, mcp_input.sql, "name.payload AS name") != null);
    try std.testing.expect(std.mem.indexOf(u8, mcp_input.sql, "CAST(tool.name AS BLOB)=name.payload") != null);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, mysql, "name.payload"));
    try std.testing.expect(std.mem.indexOf(u8, mysql, name_bytes ++ " AS name") != null);
    try std.testing.expect(std.mem.indexOf(u8, mysql, "CAST(tool.name AS BINARY)=" ++ name_bytes) != null);
}

const session_parent = rsql.Read(.{
    .sql = "SELECT parent_ref AS parent FROM session WHERE session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { parent: ?Bounded(session_id.max_reference_bytes) },
    .cardinality = .optional,
});
pub fn readMcpExecutionInput(a: anytype, binding: ActionAttemptBinding, out: *ActionExecutionInput) !void {
    var facts: McpFacts = .{ .binding = binding, .out = out };
    var ran: ?McpFacts.At = null;
    while (try facts.next(a, ran)) |at| {
        try a.run();
        ran = at;
    }
}

const McpFacts = struct {
    const rounds = transition.rounds(.{ .call = .{.always}, .fields = .{.always}, .ancestor = .{.paged}, .window = .{.raw} });
    const At = rounds.At;
    binding: ActionAttemptBinding,
    out: *ActionExecutionInput,

    row: mcp_input.Row = undefined,
    found: store_access.Found = undefined,
    metadata: content_domain.content_field.Result = null,
    proposal: reads_domain.ProposalRead = undefined,
    ancestry: session_parent.Result = undefined,
    fn next(t: *McpFacts, r: anytype, ran: ?At) !?At {
        const out = t.out;
        if (ran == null) {
            const binding = &t.binding;
            out.binding = binding.*;
            out.prepare(.mcp);
            const specific = &out.runner.mcp;
            t.row = .{ .position = null, .session = &out.session, .sender_handle = &out.sender_handle, .name = &specific.name, .remote_name = &specific.remote_name, .server = &specific.server, .input_schema_ref = undefined, .input_schema_length = null, .input_schema_digest = null, .input_schema_private = null, .timeout_ms = undefined, .bash_offered = undefined, .metadata_id = null };

            r.readInto(mcp_input, callArgs(binding), &t.row, &t.found);
            return .call;
        }
        const specific = &out.runner.mcp;
        const row = t.row;
        switch (ran.?) {
            .window => unreachable,
            .call => {
                if (!t.found.get()) return error.StaleActionAttemptBinding;
                specific.input_schema = switch (try content_domain.Field.of(&row, "input_schema")) {
                    .present => |schema| if (schema.metadata.private) return error.CorruptStore else .{ .length = schema.metadata.byte_length, .digest = schema.metadata.digest },
                    .unavailable => null,
                };
                specific.bash_offered = row.bash_offered;
                if (row.metadata_id) |id| r.read(content_domain.content_field, .{ .content_id = id.get() }, &t.metadata);
                out.timeout_ms = row.timeout_ms.get();
                t.proposal = .{ .position = (row.position orelse return error.CorruptStore).get() };
                reads_domain.readProposal(r, out.session.slice(), &t.proposal);
                return .fields;
            },
            .fields => {
                if (t.metadata) |saved| {
                    if (saved.private) return error.CorruptStore;
                    specific.metadata = .{ .length = saved.byte_length, .digest = saved.digest };
                }
                try t.proposal.found();
                out.arguments = t.proposal.arguments orelse return error.CorruptStore;
                specific.root = out.session;
            },
            .ancestor => {
                if (t.ancestry) |row_parent| if (row_parent.parent) |ref| {
                    if (specific.parent == null) specific.parent = ref;
                    specific.root = ref;
                    return t.parent(r);
                };
                return null;
            },
        }
        return t.parent(r);
    }
    fn parent(t: *McpFacts, r: anytype) At {
        r.read(session_parent, .{ .session = t.out.runner.mcp.root.slice() }, &t.ancestry);
        return .ancestor;
    }
};

pub const McpInput = struct {
    pub const rounds = McpFacts.rounds;
    pub const round_budget = 2;
    pub const commit: transition.Commit = .none;
    pub const begin: ?rounds.At = null;
    pub const Result = void;
    pub const Ordinary = store_core.Ordinary.action_attempt;
    pub const Bytes = struct {
        arena: std.mem.Allocator,
        arguments: []u8 = &.{},
        schema: ?[]u8 = null,
        metadata: ?[]u8 = null,
        window: content_domain.ContentWindow = undefined,

        fn buffer(bytes: *Bytes, previous: ?[]u8, reference: ContentReference) ![]u8 {
            if (previous) |dest| if (dest.len == reference.length) return dest;
            return bytes.arena.alloc(u8, @intCast(reference.length));
        }
    };
    facts: McpFacts,
    bytes: ?*Bytes = null,
    field: usize = 0,
    offset: usize = 0,

    pub fn owner(t: *const McpInput) transition.Owner {
        return .{ .session = t.facts.binding.session };
    }

    pub fn step(t: *McpInput, r: *transition.Round(McpInput), ran: ?rounds.At) !transition.Next(McpInput) {
        if (ran == .window) return t.nextWindow(r, t.bytes.?, true);
        if (try t.facts.next(r, ran)) |at| return .{ .round = at };
        const out = t.facts.out;
        const specific = &out.runner.mcp;
        if (t.bytes) |bytes| {
            bytes.arguments = try bytes.buffer(bytes.arguments, out.arguments);
            bytes.schema = if (specific.input_schema) |schema| try bytes.buffer(bytes.schema, schema) else null;
            bytes.metadata = if (specific.metadata) |meta| try bytes.buffer(bytes.metadata, meta) else null;
            return t.nextWindow(r, bytes, false);
        }
        return .{ .done = {} };
    }
    fn nextWindow(t: *McpInput, r: *transition.Round(McpInput), bytes: *Bytes, received: bool) !transition.Next(McpInput) {
        const fields = [_]?[]u8{ bytes.arguments, bytes.schema, bytes.metadata };
        if (received) {
            const dest = fields[t.field].?[t.offset..];
            const n = @min(dest.len, content_domain.ContentReader.content_window_bytes);
            try bytes.window.verifyRange(t.offset, dest[0..n]);
            t.offset += n;
        }
        while (t.field < fields.len) : (t.field += 1) {
            const dest = fields[t.field] orelse continue;
            if (t.offset == dest.len) {
                t.offset = 0;
                continue;
            }
            if (t.offset == 0) {
                const mcp = &t.facts.out.runner.mcp;
                bytes.window = switch (t.field) {
                    0 => .of(@intCast(t.facts.proposal.arguments_content_id), t.facts.out.arguments, .range),
                    1 => .of(@intCast(t.facts.row.input_schema_ref.get()), mcp.input_schema.?, .range),
                    2 => .of(@intCast(t.facts.row.metadata_id.?.get()), mcp.metadata.?, .range),
                    else => unreachable,
                };
            }
            try r.readRaw(@intCast(bytes.window.content_id), t.offset, dest[t.offset..@min(dest.len, t.offset + content_domain.ContentReader.content_window_bytes)]);
            return .{ .round = .window };
        }
        return .{ .done = {} };
    }
};

test "MCP input restarts reuse all three content buffers" {
    var storage: [1024]u8 = undefined;
    var room = std.heap.FixedBufferAllocator.init(&storage);
    var bytes: McpInput.Bytes = .{ .arena = room.allocator() };
    var out: ActionExecutionInput = undefined;
    out.arguments = .{ .length = 23, .digest = @splat(0) };
    out.runner = .{ .mcp = undefined };
    out.runner.mcp.input_schema = .{ .length = 41, .digest = @splat(0) };
    out.runner.mcp.metadata = .{ .length = 17, .digest = @splat(0) };
    var baseline: ?usize = null;
    for (0..4) |_| {
        var input: McpInput = .{ .facts = .{ .binding = undefined, .out = &out, .ancestry = null }, .bytes = &bytes };
        input.facts.proposal.arguments_content_id = 1;
        var run: transition.Run(McpInput) = undefined;
        run.core.raw = .{};
        var round: transition.Round(McpInput) = .{ .core = &run.core };
        try std.testing.expectEqual(McpInput.rounds.At.window, (try input.step(&round, .ancestor)).round);
        try std.testing.expectEqual(23, run.core.raw.destination.?.len);
        try std.testing.expectEqual(41, bytes.schema.?.len);
        try std.testing.expectEqual(17, bytes.metadata.?.len);
        if (baseline) |used| try std.testing.expectEqual(used, room.end_index);
        baseline = room.end_index;
    }
}

test "a pick misses only when the ready set picked it and its read found nothing" {
    const found: ?u8 = 1;
    const none: ?u8 = null;
    const both: Picks = .{ .call = 7, .declined = 3 };
    try std.testing.expectEqual(Picks.Miss{}, both.missed(found, found));
    try std.testing.expectEqual(Picks.Miss{ .call = true }, both.missed(none, found));
    try std.testing.expectEqual(Picks.Miss{ .declined = true }, both.missed(found, none));
    try std.testing.expectEqual(Picks.Miss{ .call = true, .declined = true }, both.missed(none, none));
    const call_only: Picks = .{ .call = 7, .declined = null };
    try std.testing.expectEqual(Picks.Miss{ .call = true }, call_only.missed(none, none));
    const nothing: Picks = .{ .call = null, .declined = null };
    try std.testing.expect(!nothing.missed(none, none).any());
}

test "recovery pages advance past excluded rows and reject displaced candidates" {
    var page: RecoveryPage = .{ .mode = .discover };
    for (0..RecoveryPage.width) |i| try std.testing.expect(!page.accepts("000001".*, @intCast(2 * i + 1)));
    try std.testing.expect(page.advance());
    try std.testing.expectEqual(2 * RecoveryPage.width - 1, page.after);
    try std.testing.expect(!page.accepts("000002".*, 150));
    try std.testing.expect(!page.advance());
    const wanted = page.rows[0];
    for ([_]RecoveryPage.Item{ .{ .session = wanted.session, .id = 151 }, .{ .session = "000003".*, .id = 150 }, wanted }, 0..) |item, i| {
        var check: RecoveryPage = .{ .after = wanted.id - 1, .mode = .{ .recheck = wanted } };
        try std.testing.expectEqual(1, check.limit());
        try std.testing.expectEqual(i == 2, check.accepts(item.session, item.id));
    }
}
