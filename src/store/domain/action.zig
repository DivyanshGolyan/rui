const std = @import("std");
const history_totals = @import("../../history_totals.zig");
const connection_name = @import("../../connection.zig").Name;
pub const Capacity = @import("../../execution.zig").DispatchCapacity;
const attempt = @import("../../attempt.zig");
const attempt_settlement = @import("../../attempt_settlement.zig");
const tool_presentation = @import("../../tool_presentation.zig");
const turn_ending = @import("../../turn_ending.zig");
const tool_proposal = @import("../../tool_proposal.zig");
const workspace_path = @import("../../workspace_path.zig");
const activity_read = @import("../../activity_read.zig");
const outcome_code = @import("../../outcome_code.zig");
const content_string = @import("../../content_string.zig");
const tool_name = @import("../../tool_name.zig");
const idempotency_key = @import("../../idempotency_key.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const change_ring = @import("../../change_ring.zig");
const link_probe = @import("../../link_probe.zig");
const ready_set = @import("../../ready_set.zig");
const session_id = @import("../../session_id.zig");
const app_call = @import("app_call.zig");
const tool_defs = @import("../../tool_record.zig");
const store_core = @import("../Store.zig");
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
const forward_domain = @import("forward.zig");
const session_inbox = @import("session_inbox.zig");
const agents_md = @import("agents_md.zig");
const store_schema = @import("../schema.zig");
const ContentReference = content_domain.ContentReference;
const Faults = store_core.Faults;

fn handleSql(comptime projection: []const u8, comptime extra: []const u8) []const u8 {
    return "SELECT " ++ projection ++ " FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref WHERE action.sender_handle=?1 AND action.attempt_ordinal=1 " ++ extra ++ " LIMIT 1";
}

pub const live_by_handle = rsql.Read(.{
    .loop_debt = true,
    .sql = handleSql("action.action_id," ++ rsql.session_head_columns ++ ",action.background_position IS NOT NULL AS background,action.resolution_code IS NOT NULL AS resolved," ++ rules.render(actionStopped("action", "operation")) ++ " AS stopped", ""),
    .Args = struct { handle: []const u8 },
    .Row = struct { action_id: rsql.Positive, session: rsql.SessionHead, background: bool, resolved: bool, stopped: bool },
    .cardinality = .optional,
});

pub const peer_by_handle = rsql.Read(.{
    .sql = handleSql(rsql.session_head_columns, "AND action.resolution_code IS NULL AND NOT " ++ rules.render(actionStopped("action", "operation"))),
    .Args = struct { handle: []const u8 },
    .Row = struct { session: rsql.SessionHead },
    .cardinality = .optional,
});

pub fn liveByHandle(a: anytype, handle: []const u8, result: anytype) void {
    if (@TypeOf(result) == *peer_by_handle.Result) {
        a.read(peer_by_handle, .{ .handle = handle }, result);
    } else {
        a.read(live_by_handle, .{ .handle = handle }, result);
    }
}

const action_attempted_sql = std.fmt.comptimePrint("attempt_ordinal={d}", .{attempt.action_attempt_ordinal});

fn callNameSql(comptime test_sql: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM model_output_item tool_call " ++ content_domain.Field.joinStored("call_name", "tool_call.name_content_id") ++
        "WHERE tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal AND call_name.digest" ++ test_sql ++ ")";
}

pub fn coreCallSql(comptime first: u8) []const u8 {
    comptime {
        var sql: []const u8 = " IN(";
        for (std.enums.values(CoreTool), 0..) |_, i| {
            sql = sql ++ (if (i == 0) "" else ",") ++ std.fmt.comptimePrint("?{d}", .{first + i});
        }
        return "EXISTS(" ++ offeredCallSelectSql("action", "operation", "1") ++ " AND name.digest" ++ sql ++ ") AND " ++ tool_defs.sql.runnerTest("tool.owner", "tool.name", .core) ++ ")";
    }
}

fn coreCaseSql(comptime first: u8) []const u8 {
    comptime {
        var sql: []const u8 = "CASE";
        for (std.enums.values(CoreTool), 0..) |tool, i| {
            sql = sql ++ if (i + 1 == core_count)
                " ELSE '" ++ @tagName(tool) ++ "'"
            else
                " WHEN " ++ callNameSql(std.fmt.comptimePrint("=?{d}", .{first + i})) ++ " THEN '" ++ @tagName(tool) ++ "'";
        }
        return sql ++ " END AS tool ";
    }
}

const core_count = std.enums.values(CoreTool).len;

pub const CoreNames = struct {
    digests: [core_count][32]u8,

    pub fn of() CoreNames {
        var names: CoreNames = undefined;
        inline for (std.enums.values(CoreTool), &names.digests) |tool, *digest| {
            digest.* = content_string.digest(@tagName(tool));
        }
        return names;
    }

    pub fn Args(comptime Prefix: type) type {
        const prefix = @typeInfo(Prefix).@"struct";
        var fields: [prefix.field_names.len + core_count][]const u8 = undefined;
        var types: [fields.len]type = undefined;
        @memcpy(fields[0..prefix.field_names.len], prefix.field_names);
        @memcpy(types[0..prefix.field_types.len], prefix.field_types);
        for (std.enums.values(CoreTool), prefix.field_names.len..) |tool, i| {
            fields[i] = @tagName(tool) ++ "_name";
            types[i] = [32]u8;
        }
        return @Struct(.auto, null, &fields, &types, &@splat(.{}));
    }

    pub fn args(self: CoreNames, prefix: anytype) Args(@TypeOf(prefix)) {
        var out: Args(@TypeOf(prefix)) = undefined;
        inline for (@typeInfo(@TypeOf(prefix)).@"struct".field_names) |name| {
            @field(out, name) = @field(prefix, name);
        }
        inline for (std.enums.values(CoreTool), self.digests) |tool, digest| {
            @field(out, @tagName(tool) ++ "_name") = digest;
        }
        return out;
    }
};

pub fn mcpCallSql(comptime action_alias: []const u8, comptime operation_alias: []const u8) []const u8 {
    return "EXISTS(" ++ mcpCallSelectSql(action_alias, operation_alias, "1") ++ ")";
}

pub fn mcpServerSql(comptime action_alias: []const u8, comptime operation_alias: []const u8) []const u8 {
    return "(" ++ mcpCallSelectSql(action_alias, operation_alias, "tool.server") ++ ")";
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
    return "AND @bytes(tool.name)=" ++ name_bytes ++ " AND " ++ tool_defs.sql.runnerTest("tool.owner", "tool.name", .mcp);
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

fn builtinCallSql(comptime runner: tool_defs.Runner) []const u8 {
    return "EXISTS(" ++ offeredCallSelectSql("action", "operation", "1") ++ " AND " ++ tool_defs.sql.runnerTest("tool.owner", "tool.name", runner) ++ ")";
}

pub const offered_name_sql = "@bytes(tool.name)=" ++ content_domain.Field.bytes("name");

pub fn callOfferJoinsSql(comptime operation: []const u8) []const u8 {
    return content_domain.Field.joinStored("name", "tool_call.name_content_id") ++ mcpOfferJoinsSql(operation);
}

pub fn offeredCallSelectSql(comptime action: []const u8, comptime operation: []const u8, comptime selected: []const u8) []const u8 {
    return "SELECT " ++ selected ++ " FROM model_output_item tool_call " ++ callOfferJoinsSql(operation) ++
        "WHERE tool_call.operation_id=" ++ action ++ ".parent_operation_id AND tool_call.call_ordinal=" ++ action ++ ".call_ordinal AND " ++ offered_name_sql;
}

fn messageDeclinesApproval(comptime action: []const u8, comptime index: ?[]const u8) rules.Expr {
    return rules.of("EXISTS(SELECT 1 FROM admission m @index({index}) WHERE m.session_ref={action}.session_ref AND {message} AND m.admission_position>{action}.approval_position)", .{
        .index = index,
        .action = action,
        .message = sourced_input.message("m"),
    });
}

pub fn externalDecisionEligible(comptime action: []const u8, comptime turn: []const u8) rules.Expr {
    return rules.of("{action}.authorized=0 AND {action}.resolved_at=0 AND ({turn}.outcome_code IS NULL OR {action}.background_position IS NOT NULL) AND NOT {declines}", .{
        .action = action,
        .turn = turn,
        .declines = messageDeclinesApproval(action, "admission_position"),
    });
}

test "approval rules render the text the approval statements were built from" {
    try std.testing.expectEqualStrings(
        "EXISTS(SELECT 1 FROM admission m WHERE m.session_ref=action.session_ref AND m.source_kind IN (1,2) AND m.admission_position>action.approval_position)",
        comptime rules.render(messageDeclinesApproval("action", null)),
    );
    try std.testing.expectEqualStrings(
        "a.authorized=0 AND a.resolved_at=0 AND (t.outcome_code IS NULL OR a.background_position IS NOT NULL) AND NOT EXISTS(SELECT 1 FROM admission m @index(admission_position) WHERE m.session_ref=a.session_ref AND m.source_kind IN (1,2) AND m.admission_position>a.approval_position)",
        comptime rules.render(externalDecisionEligible("a", "t")),
    );
}

fn stopSelects(comptime action: []const u8, comptime operation: []const u8) rules.Expr {
    return rules.of("(source_stop.action_cutoff>={action}.action_id OR source_stop.selected_turn_id={operation}.turn_id)", .{ .action = action, .operation = operation });
}

fn sessionStop(comptime action: []const u8, comptime operation: []const u8) rules.Expr {
    return rules.of("source_stop.session_ref={action}.session_ref AND {selects}", .{ .action = action, .selects = stopSelects(action, operation) });
}

pub fn sessionStopped(comptime session: rules.Expr, comptime selected: rules.Expr) rules.Expr {
    return sessionStoppedUsing(session, selected, "");
}

fn sessionStoppedUsing(comptime session: rules.Expr, comptime selected: rules.Expr, comptime index: []const u8) rules.Expr {
    return rules.of("(EXISTS(SELECT 1 FROM command source_stop" ++ index ++ " WHERE source_stop.session_ref={session} AND {selected}) OR " ++ session_inbox.stopOwed("{session}") ++ ")", .{ .session = session, .selected = selected });
}

pub fn actionStopKeysSql(comptime action: []const u8, comptime operation: []const u8) []const u8 {
    return "SELECT source_stop.command_key FROM command source_stop WHERE " ++ rules.render(sessionStop(action, operation));
}

/// MySQL: statistics give an index on a column that is almost always null one distinct value,
/// and cost a keyed probe the same as a full scan unless the index is named.
pub fn directStop(comptime action: []const u8) rules.Expr {
    return rules.of("(EXISTS(SELECT 1 FROM action_stop direct_stop WHERE direct_stop.target_action_id={action}.action_id) OR " ++
        "EXISTS(SELECT 1 FROM command direct_command @index(command_action) WHERE direct_command.action_id={action}.action_id AND direct_command.target={action}.session_ref AND direct_command.kind=9 AND direct_command.accepted=1 AND direct_command.resolution_position IS NULL))", .{ .action = action });
}

pub fn actionStopped(comptime action: []const u8, comptime operation: []const u8) rules.Expr {
    return rules.of("({session} OR {direct})", .{
        .session = sessionStoppedUsing(rules.of("{action}.session_ref", .{ .action = action }), stopSelects(action, operation), " @index(command_stop_position)"),
        .direct = directStop(action),
    });
}

pub fn stopCompleted(comptime stop: []const u8, comptime turn: []const u8, comptime end: rules.Expr) rules.Expr {
    return rules.of("({stop}.selected_turn_id IS NULL OR ({turn}.outcome_position IS NOT NULL AND ({end} IS NULL OR {turn}.outcome_position<={end}))) AND " ++
        "NOT EXISTS(SELECT 1 FROM action_operation selected_action WHERE selected_action.session_ref={stop}.session_ref AND selected_action.action_id<={stop}.action_cutoff AND " ++
        "(selected_action.acceptance_position IS NULL OR ({end} IS NOT NULL AND selected_action.acceptance_position>{end})))", .{ .stop = stop, .turn = turn, .end = end });
}

test "stop rules render the text the stop statements were built from" {
    try std.testing.expectEqualStrings("((EXISTS(SELECT 1 FROM command source_stop @index(command_stop_position) WHERE source_stop.session_ref=action.session_ref AND (source_stop.action_cutoff>=action.action_id OR source_stop.selected_turn_id=operation.turn_id)) OR EXISTS(SELECT 1 FROM session_inbox owed WHERE owed.applied_at=0 AND owed.kind='stop' AND owed.target_ref=action.session_ref)) OR (EXISTS(SELECT 1 FROM action_stop direct_stop WHERE direct_stop.target_action_id=action.action_id) OR EXISTS(SELECT 1 FROM command direct_command @index(command_action) WHERE direct_command.action_id=action.action_id AND direct_command.target=action.session_ref AND direct_command.kind=9 AND direct_command.accepted=1 AND direct_command.resolution_position IS NULL)))", comptime rules.render(actionStopped("action", "operation")));
    try std.testing.expectEqualStrings("((EXISTS(SELECT 1 FROM command source_stop @index(command_stop_position) WHERE source_stop.session_ref=a.session_ref AND (source_stop.action_cutoff>=a.action_id OR source_stop.selected_turn_id=operation.turn_id)) OR EXISTS(SELECT 1 FROM session_inbox owed WHERE owed.applied_at=0 AND owed.kind='stop' AND owed.target_ref=a.session_ref)) OR (EXISTS(SELECT 1 FROM action_stop direct_stop WHERE direct_stop.target_action_id=a.action_id) OR EXISTS(SELECT 1 FROM command direct_command @index(command_action) WHERE direct_command.action_id=a.action_id AND direct_command.target=a.session_ref AND direct_command.kind=9 AND direct_command.accepted=1 AND direct_command.resolution_position IS NULL)))", comptime rules.render(actionStopped("a", "operation")));
    try std.testing.expectEqualStrings("(stop.selected_turn_id IS NULL OR (t.outcome_position IS NOT NULL AND (NULL IS NULL OR t.outcome_position<=NULL))) AND NOT EXISTS(SELECT 1 FROM action_operation selected_action WHERE selected_action.session_ref=stop.session_ref AND selected_action.action_id<=stop.action_cutoff AND (selected_action.acceptance_position IS NULL OR (NULL IS NOT NULL AND selected_action.acceptance_position>NULL)))", comptime rules.render(stopCompleted("stop", "t", rules.of("NULL", .{}))));
    try std.testing.expectEqualStrings("(s.selected_turn_id IS NULL OR (t.outcome_position IS NOT NULL AND (?3 IS NULL OR t.outcome_position<=?3))) AND NOT EXISTS(SELECT 1 FROM action_operation selected_action WHERE selected_action.session_ref=s.session_ref AND selected_action.action_id<=s.action_cutoff AND (selected_action.acceptance_position IS NULL OR (?3 IS NOT NULL AND selected_action.acceptance_position>?3)))", comptime rules.render(stopCompleted("s", "t", rules.of("?3", .{}))));
    try std.testing.expectEqualStrings("SELECT source_stop.command_key FROM command source_stop WHERE source_stop.session_ref=action.session_ref AND (source_stop.action_cutoff>=action.action_id OR source_stop.selected_turn_id=operation.turn_id)", comptime actionStopKeysSql("action", "operation"));
    try std.testing.expectEqualStrings("(EXISTS(SELECT 1 FROM command source_stop WHERE source_stop.session_ref=m.session_ref AND m.admission_id<=source_stop.admission_cutoff) OR EXISTS(SELECT 1 FROM session_inbox owed WHERE owed.applied_at=0 AND owed.kind='stop' AND owed.target_ref=m.session_ref))", comptime rules.render(sessionStopped(rules.of("m.session_ref", .{}), rules.of("m.admission_id<=source_stop.admission_cutoff", .{}))));
}

pub fn unresolved(comptime action: []const u8) rules.Expr {
    return rules.of("{action}.resolved_at=0", .{ .action = action });
}

pub fn eligible(comptime action: []const u8, comptime operation: []const u8, comptime turn: []const u8) rules.Expr {
    return rules.of("{unresolved} AND ({turn}.outcome_code IS NULL OR {action}.background_position IS NOT NULL) AND NOT {stopped}", .{
        .unresolved = unresolved(action),
        .turn = turn,
        .action = action,
        .stopped = actionStopped(action, operation),
    });
}

pub const ready_sql = "action.authorized=1 AND action.attempt_ordinal=0 AND " ++ rules.render(eligible("action", "operation", "active"));

fn runnerIs(comptime runner: tool_defs.Runner) []const u8 {
    return tool_defs.sql.runnerTest("tool.owner", "tool.name", runner);
}

const runner_ready_sql = "NOT (" ++ runnerIs(.provider) ++ " OR " ++ runnerIs(.app) ++ " OR " ++ runnerIs(.imported) ++ ") " ++
    "AND (?2=1 OR NOT " ++ runnerIs(.mcp) ++ ") AND (?3=1 OR NOT " ++ runnerIs(.bash) ++ ") " ++
    "AND (NOT " ++ runnerIs(.core) ++ " OR " ++ stop_targets_settled_sql ++ ")";

const stop_targets_settled_sql = "NOT EXISTS(SELECT 1 FROM action_stop waiting JOIN action_operation target ON target.action_id=waiting.target_action_id " ++
    "WHERE waiting.source_action_id=action.action_id AND target.resolution_code IS NULL)";

fn laneSql(comptime lane: ready_set.Lane) []const u8 {
    return switch (lane) {
        .core => runnerIs(.core) ++ " AND " ++ stop_targets_settled_sql,
        .mcp => runnerIs(.mcp),
        .bash => runnerIs(.bash),
        .local => "NOT (" ++ runnerIs(.provider) ++ " OR " ++ runnerIs(.app) ++ " OR " ++ runnerIs(.core) ++ " OR " ++ runnerIs(.mcp) ++ " OR " ++ runnerIs(.bash) ++ ")",
    };
}

const packed_call_sql = "action.action_id*2+(CASE WHEN arguments.content_id IS NULL THEN 1 ELSE 0 END)";

pub fn unpackCall(packed_call: u64) ready_set.Action {
    return .{ .key = packed_call >> 1, .gone = packed_call & 1 == 1 };
}

pub fn readyCallSql(comptime session: []const u8, comptime lane: ready_set.Lane) []const u8 {
    return "(SELECT min(" ++ packed_call_sql ++ ") " ++ ready_call_from_sql ++
        "WHERE action.session_ref=" ++ session ++ " AND " ++ ready_sql ++ " AND " ++ offered_name_sql ++ " AND " ++ laneSql(lane) ++ ")";
}

pub const ready_call_from_sql = "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
    "JOIN turn active ON active.turn_id=operation.turn_id " ++
    "JOIN model_output_item tool_call ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++ callOfferJoinsSql("operation") ++
    content_domain.Field.join("arguments", "tool_call.arguments_content_id");

const slot_sql = "?1=1";

const ReadyActionRow = struct {
    action_id: rsql.Positive,
    parent_operation_id: rsql.Positive,
    turn_id: rsql.Positive,
    session: rsql.SessionHead,
    background: bool,
    bash_timeout_override_ms: ?rsql.Positive,
    runner: tool_defs.Runner,
    name: Bounded(tool_defs.max_name_bytes),
    server: Bounded(tool_defs.max_server_bytes),
    arguments_gone: bool,
    calling_connection: connection_name,
    calling_model: Bounded(@import("../../model_capability.zig").max_model_bytes),
};

const BashReadyRow = struct {
    id: u64,
    parent_operation_id: rsql.Positive,
    turn_id: rsql.Positive,
    head: rsql.SessionHead,
    bash_timeout_override_ms: ?rsql.Positive,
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

fn NextReadyAction(comptime from: []const u8, comptime scope: []const u8, comptime Args: type) type {
    return ReadyRead(.{
        .key = "action.action_id",
        .fields = "action.background_position IS NOT NULL AS background,action.bash_timeout_override_ms," ++ tool_defs.sql.runnerOf("tool.owner", "tool.name") ++
            " AS runner,tool.name,tool.server,arguments.content_id IS NULL AS arguments_gone,revision.provider AS calling_connection,revision.model AS calling_model",
        .source = "action_operation action" ++ from,
        .offer = "JOIN session_revision revision ON revision.session_ref=operation.session_ref AND revision.revision=operation.settings_revision " ++ callOfferJoinsSql("operation"),
        .scope = scope,
        .guard = offered_name_sql ++ " AND " ++ slot_sql ++ " AND " ++ runner_ready_sql ++ " ORDER BY action.action_id LIMIT 1",
    }, Args, ReadyActionRow, .optional);
}

const next_ready_action = NextReadyAction(" @index(action_operation_ready)", "", struct { slot_free: bool, mcp_open: bool, bash_open: bool });
const ready_action_at = NextReadyAction("", "action.action_id=?4 AND ", struct { slot_free: bool, mcp_open: bool, bash_open: bool, action_id: u64 });
pub const next_ready_action_sql = next_ready_action.sql;
const oldest_ready_bash = NextReadyAction(" @index(action_operation_ready)", runnerIs(.bash) ++ " AND ", struct { slot_free: bool, mcp_open: bool, bash_open: bool });

pub const OldestBash = oldest_ready_bash.Result;

pub fn queueOldestBash(a: anytype, capacity: Capacity, oldest: *OldestBash) void {
    const work = capacity.workInput();
    a.read(oldest_ready_bash, .{ .slot_free = work.hasCredit(), .mcp_open = work.mcp_open, .bash_open = work.bash_open }, oldest);
}

pub fn oldestBashPick(oldest: *const OldestBash) ?ready_set.ActionPick {
    const found = &(oldest.* orelse return null);
    if (found.arguments_gone) return null;
    return .{ .session = found.session.ref, .key = found.action_id.get(), .lane = .bash, .gone = false };
}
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

const declined_sql = "action.resolved_at=0 AND action.authorized=0 AND action.approval_position IS NOT NULL " ++
    "AND ((active.outcome_code IS NULL AND active.operation_id=operation.operation_id) OR action.background_position IS NOT NULL) AND NOT " ++ rules.render(actionStopped("action", "operation")) ++ " " ++
    "AND " ++ rules.render(messageDeclinesApproval("action", null));

fn MessageDeclinedAction(comptime scope: []const u8, comptime Args: type) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT action.action_id,s.session_ref AS session " ++
            "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
            "JOIN turn active ON active.turn_id=operation.turn_id JOIN session s ON s.session_ref=action.session_ref " ++
            "WHERE " ++ scope ++ declined_sql ++ " ORDER BY action.action_id LIMIT 1",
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
    calling_model: Bounded(@import("../../model_capability.zig").max_model_bytes),
    session: Bounded(session_id.max_reference_bytes),
    arguments: ContentReference,
};

pub const OwedStop = struct {
    inbox_id: u64,
    session: Bounded(session_id.bytes),
    key: Bounded(idempotency_key.max_bytes),
};

pub const OwedEnding = struct {
    inbox_id: u64,
    turn_id: u64,
    gone: bool,
    child: Bounded(session_id.bytes),
    parent: Bounded(session_id.bytes),
    ending: turn_ending.TurnEnding,
    answer: ?ContentReference,
    quiet: bool,
};

pub const CoreWork = union(enum) {
    ending: OwedEnding,
    forward: u64,
    auto_deny: struct { action_id: u64, session: Bounded(session_id.max_reference_bytes) },
    action: CoreActionInput,
    mcp: ReadyAction,
    read_image: ReadyAction,
    github_pr_watch: ReadyAction,
    timer: ReadyAction,
    unavailable_arguments: ReadyAction,
};

pub const unavailable_arguments_text = "Failed, not run: this call's arguments are no longer in the Store.";

pub const ending_stop_sql = "EXISTS(SELECT 1 FROM command st WHERE st.selected_turn_id=e.source_id) AS stopped," ++
    "(e.suppress_message=1 OR EXISTS(SELECT 1 FROM command st WHERE st.selected_turn_id=e.source_id AND st.parent_caused=1)) AS quiet";

const owed_ending = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT e.inbox_id,e.source_id AS turn_id,e.source_ref AS child,e.target_ref AS parent," ++ session_inbox.present("e.target_ref") ++ " AS parent_present,child.session_ref IS NOT NULL AS child_present," ++
        "t.outcome_code,t.outcome_content_id,c.byte_length,c.digest," ++ ending_stop_sql ++ " " ++
        "FROM session_inbox e @index(session_inbox_open) LEFT JOIN turn t ON t.turn_id=e.source_id LEFT JOIN session child ON child.session_ref=t.session_ref AND child.session_ref=e.source_ref " ++
        content_domain.Field.join("c", "t.outcome_content_id") ++
        "WHERE e.applied_at=0 AND e.kind='ending' AND e.message_delivered=0 ORDER BY e.target_ref,e.inbox_id LIMIT 1",
    .Args = struct {},
    .Row = struct {
        inbox_id: rsql.Positive,
        turn_id: rsql.Positive,
        child: Bounded(session_id.bytes),
        parent: Bounded(session_id.bytes),
        parent_present: bool,
        child_present: bool,
        outcome_code: ?Bounded(outcome_code.max_bytes),
        outcome_content_id: ?rsql.Positive,
        byte_length: ?u64,
        digest: ?[32]u8,
        stopped: bool,
        quiet: bool,
    },
    .cardinality = .optional,
});

const owed_stop = rsql.Read(.{
    .sql = "SELECT inbox_id,target_ref,source_ref AS cause_ref,cause_position FROM session_inbox @index(session_inbox_open) WHERE " ++ session_inbox.openStop("") ++ " ORDER BY target_ref,inbox_id LIMIT 1",
    .Args = struct {},
    .Row = struct { inbox_id: rsql.Positive, target_ref: Bounded(session_id.bytes), cause_ref: Bounded(session_id.bytes), cause_position: u64 },
    .cardinality = .optional,
});

const owed_stop_on = rsql.Read(.{
    .sql = "SELECT inbox_id FROM session_inbox @index(session_inbox_open) WHERE " ++ session_inbox.openStop("") ++ " AND target_ref=?1 LIMIT 1",
    .Args = struct { session: []const u8 },
    .Row = struct { inbox_id: rsql.Positive },
    .cardinality = .optional,
});

pub const OwedStopOn = owed_stop_on.Result;
pub const FirstOwedStop = owed_stop.Result;

pub fn queueFirstOwedStop(a: anytype, found: *FirstOwedStop) void {
    a.read(owed_stop, .{}, found);
}

pub fn queueOwedStopOn(a: anytype, links: *const link_probe.State, session: []const u8, found: *OwedStopOn) void {
    found.* = null;
    if (links.stopsQuiet()) return;
    a.read(owed_stop_on, .{ .session = session }, found);
}

pub fn owedStopKey(buffer: []u8, child: []const u8, cause: []const u8, position: u64) ![]const u8 {
    return std.fmt.bufPrint(buffer, "rui.core/stop/{s}/{s}/{d}", .{ child, cause, position });
}

pub const CoreSelection = struct {
    links: WorkProbe = .{},
    declined: message_declined_action.Result = undefined,
    ready: next_ready_action.Result = undefined,

    pub fn queue(selection: *CoreSelection, a: anytype, capacity: Capacity, picks: ?*const Picks) void {
        selection.links.queue(a);
        if (picks) |chosen| {
            if (chosen.declined) |action_id| a.read(declined_action_at, .{ .action_id = action_id }, &selection.declined) else selection.declined = null;
        } else a.read(message_declined_action, .{}, &selection.declined);
        queueReadyCall(a, capacity, picks, &selection.ready);
    }
};

pub fn nextOwedStop(a: anytype) !?OwedStop {
    const links = a.store.links();
    if (links.stopsQuiet()) return null;
    const seen = links.writes;
    var found: owed_stop.Result = null;
    a.read(owed_stop, .{}, &found);
    try a.run();
    links.foundStops(seen, found != null);
    const owed = if (found) |*row| row else return null;
    var work: OwedStop = .{ .inbox_id = owed.inbox_id.get(), .session = owed.target_ref, .key = .{} };
    var buffer: [idempotency_key.max_bytes]u8 = undefined;
    try work.key.set(try owedStopKey(&buffer, owed.target_ref.slice(), owed.cause_ref.slice(), owed.cause_position));
    return work;
}

pub const WorkProbe = struct {
    ending: owed_ending.Result = null,
    forward: forward_domain.next.Result = null,
    seen: ?u64 = null,

    pub fn queue(probe: *WorkProbe, a: anytype) void {
        probe.* = .{};
        if (a.store.links().quiet()) return;
        probe.seen = a.store.links().writes;
        a.read(owed_ending, .{}, &probe.ending);
        a.read(forward_domain.next, .{}, &probe.forward);
    }

    pub fn settle(probe: *const WorkProbe, links: *link_probe.State) void {
        links.found(probe.seen orelse return, probe.linked());
    }

    pub fn linked(probe: *const WorkProbe) bool {
        return probe.ending != null or probe.forward != null;
    }
};

fn readyAction(found: *const @typeInfo(next_ready_action.Result).optional.child) ReadyAction {
    return .{ .action_id = found.action_id.get(), .runner = found.runner, .background = found.background, .server = if (found.runner == .mcp) found.server else .{} };
}

pub fn nextCoreWork(a: anytype, capacity: Capacity, picks: ?*const Picks, missed: *Picks.Miss) !?CoreWork {
    var selection: CoreSelection = .{};
    selection.queue(a, capacity, picks);
    try a.run();
    selection.links.settle(a.store.links());
    if (picks) |chosen| if (!selection.links.linked()) {
        missed.* = chosen.missed(selection.ready, selection.declined);
        if (missed.any()) return null;
    };
    if (selection.links.ending) |owed| {
        const gone = !owed.parent_present or !owed.child_present or owed.outcome_code == null;
        var work: OwedEnding = .{
            .inbox_id = owed.inbox_id.get(),
            .turn_id = owed.turn_id.get(),
            .gone = gone,
            .child = owed.child,
            .parent = owed.parent,
            .ending = .done,
            .answer = null,
            .quiet = owed.quiet,
        };
        if (gone) return .{ .ending = work };
        const outcome = try turn_domain.TurnOutcome.decode(owed.outcome_code.?.slice(), if (owed.outcome_content_id) |id| @intCast(id.get()) else null);
        work.ending = outcome.ending(owed.stopped);
        work.answer = switch (try outcome.answer(owed.byte_length, owed.digest)) {
            .present => |found| .{ .length = found.length, .digest = found.digest },
            .none, .unavailable => null,
        };
        return .{ .ending = work };
    }
    if (selection.links.forward) |owed| return .{ .forward = owed.inbox_id.get() };
    if (selection.declined) |found| return .{ .auto_deny = .{ .action_id = found.action_id.get(), .session = found.session } };
    const found = if (selection.ready) |*row| row else return null;
    if (found.arguments_gone) return .{ .unavailable_arguments = readyAction(found) };
    return switch (found.runner) {
        .bash => null,
        .mcp => .{ .mcp = readyAction(found) },
        .read_image => .{ .read_image = readyAction(found) },
        .github_pr_watch => .{ .github_pr_watch = readyAction(found) },
        .timer => .{ .timer = readyAction(found) },
        .core => .{
            .action = .{
                .binding = .{ .turn_id = found.turn_id.get(), .parent_operation_id = found.parent_operation_id.get(), .action_id = found.action_id.get(), .session = found.session.ref },
                .tool = tool_defs.coreTool(found.name.slice()) orelse return error.CorruptStore,
                .calling_connection = found.calling_connection,
                .calling_model = found.calling_model,
                .session = try .from(&found.session.ref),
                .arguments = actionContent(a, &found.session.ref, found.action_id.get(), .arguments) catch |err| return if (err == error.ContentNotFound) error.CorruptStore else err,
            },
        },
        .provider, .app, .imported => error.CorruptStore,
    };
}

const attempt_action = rsql.Write(.{
    .sql = "UPDATE action_operation SET " ++ action_attempted_sql ++ ",attempt_at=@now,attempt_timeout_ms=?2,sender_handle=?3 " ++
        "WHERE action_id=?1 AND session_ref=@session(?4) AND authorized=1 AND resolution_code IS NULL AND attempt_ordinal=0",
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
    permit: ActionDispatchPermit,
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
        bash: struct { workspace: Bounded(workspace_path.max_bytes), watch: ?attempt.MessageCutoff = null, arguments: content_domain.StoredContent },
        read_image: struct { workspace: Bounded(workspace_path.max_bytes) },
        github_pr_watch: struct { workspace: Bounded(workspace_path.max_bytes) },
        timer: struct { workspace: Bounded(workspace_path.max_bytes) },
        mcp: struct {
            bash_offered: bool,
            parent: ?Bounded(session_id.max_reference_bytes),
            root: Bounded(session_id.max_reference_bytes),
            name: Bounded(tool_name.max_bytes),
            remote_name: Bounded(tool_name.max_bytes),
            server: Bounded(tool_defs.max_server_bytes),
            input_schema: ?ContentReference,
            metadata: ?ContentReference,
        },
    },
};

pub const ActiveOperationFilter = struct {
    context: *const anyopaque,
    containsFn: *const fn (*const anyopaque, u64) bool,
    maximum_exclusions: usize,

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

const action_call_position = rsql.Read(.{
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
    const reference = (try reads_domain.proposal(a, session_ref, position)).fields[@backingInt(field)] orelse return error.ContentNotFound;
    return .{ .length = reference.length, .digest = reference.digest };
}

pub fn validateTimeout(timeout_ms: u64) error{InvalidActionTimeout}!void {
    if (timeout_ms == 0 or timeout_ms > std.math.maxInt(i64)) return error.InvalidActionTimeout;
}

pub const BashLaunch = struct {
    binding: ActionAttemptBinding,
    arguments: ContentReference,
    content: u64,
    timeout_ms: u64,
    cutoff: u64,

    pub fn of(
        binding: ActionAttemptBinding,
        arguments: activity_read.ProposalFieldReference,
        content: u64,
        form: ?u8,
        override: ?u64,
        default_timeout_ms: u64,
        cutoff: u64,
    ) error{CorruptStore}!BashLaunch {
        if (form != @backingInt(@import("../../input_parts.zig").Form.bytes)) return error.CorruptStore;
        return .{
            .binding = binding,
            .arguments = .{ .length = arguments.length, .digest = arguments.digest },
            .content = content,
            .timeout_ms = override orelse default_timeout_ms,
            .cutoff = cutoff,
        };
    }

    pub fn admit(launch: BashLaunch, input: AdmitNextBash.Input, out: *ActionExecutionInput) !ActionAttemptAdmission {
        const offer: BashOffer = .{ .timeout_ms = input.timeout_ms, .out = out };
        try offer.fill(input.handle, input.session, launch);
        return offer.admission();
    }
};

test "a Bash action launch requires bytes and preserves the certified arguments and cutoff" {
    const binding: ActionAttemptBinding = .{ .turn_id = 3, .parent_operation_id = 5, .action_id = 7, .session = "000001".* };
    const arguments: activity_read.ProposalFieldReference = .{ .length = 11, .digest = @splat(17) };
    for ([_]?u64{ null, 23 }) |override| {
        const launch = try BashLaunch.of(binding, arguments, 13, 0, override, 19, 29);
        try std.testing.expectEqualDeep(binding, launch.binding);
        try std.testing.expectEqualDeep(ContentReference{ .length = arguments.length, .digest = arguments.digest }, launch.arguments);
        try std.testing.expectEqual(13, launch.content);
        try std.testing.expectEqual(override orelse 19, launch.timeout_ms);
        try std.testing.expectEqual(29, launch.cutoff);
        for ([_]?u8{ null, 1, 255 }) |form| try std.testing.expectError(error.CorruptStore, BashLaunch.of(binding, arguments, 13, form, override, 19, 29));
    }
}

pub const BashOffer = struct {
    timeout_ms: u64,
    out: *ActionExecutionInput,

    pub fn workspace(offer: BashOffer) *Bounded(workspace_path.max_bytes) {
        offer.out.runner = .{ .bash = .{ .workspace = .{}, .arguments = undefined } };
        return &offer.out.runner.bash.workspace;
    }

    pub fn sender(io: std.Io) ![32]u8 {
        var random: [16]u8 = undefined;
        try std.Io.randomSecure(io, &random);
        return std.fmt.bytesToHex(random, .lower);
    }

    pub fn fill(offer: BashOffer, handle: [32]u8, session: change_ring.Id, launch: BashLaunch) !void {
        const out = offer.out;
        out.binding = launch.binding;
        try out.session.set(&session);
        try out.sender_handle.set(&handle);
        out.arguments = launch.arguments;
        out.timeout_ms = launch.timeout_ms;
        out.runner.bash.watch = .{ .cutoff = launch.cutoff, .session = session };
        out.runner.bash.arguments = .{ .content_id = launch.content, .reference = launch.arguments };
    }

    pub fn admission(offer: BashOffer) ActionAttemptAdmission {
        return .{ .permit = .{ .binding = offer.out.binding } };
    }
};

pub const AdmitNextBash = struct {
    pub const Read = ReadyRead(.{
        .key = "k.id",
        .fields = "action.bash_timeout_override_ms,permission.workspace," ++ message_cutoff_sql ++ " AS message_cutoff,arguments.content_id AS arguments_content,arguments.form AS arguments_form," ++
            reads_domain.certificationColumns("tool_call", "operation", "active", "action", .{ "name", "call_id", "arguments" }),
        .source = "@rows(?1) k JOIN action_operation action ON action.session_ref=k.session AND action.action_id=k.id",
        .offer = content_domain.Field.joinStored("name", "tool_call.name_content_id") ++
            "JOIN session_revision permission ON permission.session_ref=action.session_ref AND permission.revision=action.permission_revision " ++
            content_domain.Field.join("rejection", "tool_call.rejection_content_id") ++ content_domain.Field.join("call_id", "tool_call.call_id_content_id"),
        .guard = "EXISTS(SELECT 1 FROM tool_set_member member " ++ offered_tool_join ++
            "WHERE " ++ offerMemberSql("operation") ++ "AND " ++ offered_name_sql ++ " AND " ++ runnerIs(.bash) ++ ")",
    }, rsql.RowList(struct { id: u64, session: change_ring.Id }), BashReadyRow, .each);
    pub const writes = .{
        rsql.Write(.{
            .sql = "UPDATE action_operation SET " ++ action_attempted_sql ++ ",attempt_at=@now,attempt_timeout_ms=r.timeout_ms,sender_handle=r.sender FROM @rows(?1) r " ++
                "WHERE action_operation.action_id=r.id AND action_operation.session_ref=r.session AND authorized=1 AND resolution_code IS NULL AND attempt_ordinal=0",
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
        const content = row.arguments_content orelse return .gone;
        const fields = reads_domain.certifiedFields(row) catch |err| return .{ .failed = err };
        const arguments = fields[@backingInt(tool_proposal.Field.arguments)] orelse return .{ .failed = error.CorruptStore };
        const launch = BashLaunch.of(.{
            .turn_id = row.turn_id.get(),
            .parent_operation_id = row.parent_operation_id.get(),
            .action_id = row.id,
            .session = row.head.ref,
        }, arguments, content.get(), row.arguments_form, rsql.Positive.optional(row.bash_timeout_override_ms), input.timeout_ms, row.message_cutoff) catch |err| return .{ .failed = err };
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
        .sql = "SELECT tool_call.session_position AS position,revision.workspace,action.session_ref AS session,action.sender_handle," ++
            "action.attempt_timeout_ms AS timeout_ms," ++ builtinCallSql(runner) ++ " AS runner_matches FROM action_operation action " ++
            "JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
            "JOIN session_revision revision ON revision.session_ref=action.session_ref AND revision.revision=action.permission_revision " ++
            "JOIN model_output_item tool_call ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++
            "WHERE action.action_id=?1 AND action.parent_operation_id=?2 AND operation.turn_id=?3 AND action." ++ action_attempted_sql ++
            " AND action.authorized=1 AND action.resolution_code IS NULL",
        .Args = struct { action_id: u64, parent_operation_id: u64, turn_id: u64 },
        .Row = struct {
            position: ?rsql.Positive,
            workspace: *Bounded(workspace_path.max_bytes),
            session: *Bounded(session_id.max_reference_bytes),
            sender_handle: *Bounded(32),
            timeout_ms: rsql.Positive,
            runner_matches: bool,
        },
        .cardinality = .optional,
    });
}

pub fn readLocalExecutionInput(a: anytype, comptime runner: tool_defs.Runner, binding: ActionAttemptBinding, out: *ActionExecutionInput) !void {
    const input = localInput(runner);
    out.binding = binding;
    out.runner = @unionInit(@FieldType(ActionExecutionInput, "runner"), @tagName(runner), .{ .workspace = .{ .len = 0 } });
    var row: input.Row = .{ .position = null, .workspace = &@field(out.runner, @tagName(runner)).workspace, .session = &out.session, .sender_handle = &out.sender_handle, .timeout_ms = undefined, .runner_matches = undefined };
    var found: store_access.Found = undefined;
    a.readInto(input, .{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id, .turn_id = binding.turn_id }, &row, &found);
    try a.run();
    if (!found.get()) return error.StaleActionAttemptBinding;
    const position = (row.position orelse return error.CorruptStore).get();
    const proposal = try reads_domain.proposal(a, out.session.slice(), position);
    if (!row.runner_matches) return error.StaleActionAttemptBinding;
    const reference = proposal.fields[@backingInt(tool_proposal.Field.arguments)] orelse return error.CorruptStore;
    out.arguments = .{ .length = reference.length, .digest = reference.digest };
    out.timeout_ms = row.timeout_ms.get();
}

pub const core_facts = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ rsql.session_head_columns ++ ",action.background_position IS NOT NULL AS background," ++
        rules.render(actionStopped("action", "operation")) ++ " AS stopped," ++ coreCaseSql(4) ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "WHERE action.action_id=?1 AND action.parent_operation_id=?2 AND operation.turn_id=?3 " ++
        "AND action.authorized=1 AND action.attempt_ordinal=0 AND action.resolution_code IS NULL AND " ++ coreCallSql(4),
    .Args = CoreNames.Args(struct { action_id: u64, parent_operation_id: u64, turn_id: u64 }),
    .Row = struct { session: rsql.SessionHead, background: bool, stopped: bool, tool: CoreTool },
    .cardinality = .optional,
});

const resolve_unattempted_action = rsql.Write(.{
    .sql = "UPDATE action_operation SET resolution_code=?2,resolution_content_id=?3,acceptance_position=?4,resolved_at=@now," ++
        "outcome_text=?7,outcome_link_at=?8,outcome_link_session=?9,outcome_completion=?10 " ++
        "WHERE action_id=?1 AND parent_operation_id=?5 AND session_ref=@session(?6) AND attempt_ordinal=0 AND resolution_code IS NULL",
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

pub fn queueResolution(a: anytype, binding: ActionAttemptBinding, session: rsql.SessionHead, code: ActionResolutionCode, content_id: u64, sized: history_totals.Sized, shown: Shown, background: bool) !void {
    const outcome: ?ShownOutcome = switch (shown) {
        .call_line => null,
        .outcome => |value| value,
    };
    const position = try (try a.positions(session)).take(1);
    a.write(resolve_unattempted_action, .{
        .action_id = binding.action_id,
        .code = code,
        .content_id = content_id,
        .position = position,
        .parent_operation_id = binding.parent_operation_id,
        .session = session,
        .outcome_text = if (outcome) |value| value.words else null,
        .outcome_link_at = if (outcome) |value| value.words.len else null,
        .outcome_link_session = if (outcome) |value| value.session else null,
        .outcome_completion = if (outcome) |value| @backingInt(value.completion) else null,
    });
    const positions = try a.positions(session);
    if (!background) positions.added(.{ .result = sized });
    positions.event(.{ .call_answered = .{ .operation = binding.parent_operation_id, .background = background, .attempted = false } });
    if (!background) tool_fulfillment.placeGroup(a, positions, binding.parent_operation_id, position);
    try turn_domain.queueContinuation(a, binding.turn_id, session);
}

const attempt_session = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ rsql.session_head_columns ++ " FROM action_operation action JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "WHERE action.action_id=?1 AND action.parent_operation_id=?2 AND action." ++ action_attempted_sql,
    .Args = struct { action_id: u64, parent_operation_id: u64 },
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
            r.read(attempt_session, .{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id }, &t.found);
            return .{ .round = .attempt };
        }
        const row = t.found orelse return .{ .done = {} };
        r.write(revoke_sender, .{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id, .session = row.session });
        return .commit;
    }

    pub fn committed(_: *const RevokeSender) Result {}
};

const superseding_stop = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT coalesce((" ++ actionStopKeysSql("action", "operation") ++ " ORDER BY source_stop.command_seq LIMIT 1),'rui.core/action-stop') AS command_key " ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "WHERE action.action_id=?1 AND action.parent_operation_id=?2 AND action." ++ action_attempted_sql ++ " AND (EXISTS(" ++ actionStopKeysSql("action", "operation") ++ ") OR " ++ rules.render(directStop("action")) ++ ")",
    .Args = struct { action_id: u64, parent_operation_id: u64 },
    .Row = struct { command_key: Bounded(idempotency_key.max_bytes) },
    .cardinality = .optional,
});

pub fn actionSupersededByStop(a: anytype, binding: ActionAttemptBinding) !?SupersedingControl {
    var stop: superseding_stop.Result = undefined;
    a.read(superseding_stop, .{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id }, &stop);
    try a.run();
    const row = stop orelse return null;
    return .{ .command_key = row.command_key };
}

const message_cutoff_sql = "coalesce((SELECT max(m.admission_id) FROM admission m WHERE m.session_ref=action.session_ref),0)";

const dispatch_facts = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT operation.turn_id,action.session_ref AS session," ++ message_cutoff_sql ++ " AS message_cutoff," ++ rules.render(actionStopped("action", "operation")) ++ " AS stopped " ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "WHERE action.action_id=?1 AND action.parent_operation_id=?2 AND action." ++ action_attempted_sql ++ " AND action.resolution_code IS NULL",
    .Args = struct { action_id: u64, parent_operation_id: u64 },
    .Row = struct { turn_id: rsql.Positive, session: Bounded(change_ring.id_bytes), message_cutoff: u64, stopped: bool },
    .cardinality = .optional,
});

pub fn validateActionDispatch(a: anytype, binding: ActionAttemptBinding, generation: u64) !attempt.MessageCutoff {
    var facts: dispatch_facts.Result = undefined;
    a.read(dispatch_facts, .{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id }, &facts);
    try a.run();
    const found = facts orelse return error.StaleActionAttemptBinding;
    if (found.turn_id.get() != binding.turn_id) return error.StaleActionAttemptBinding;
    if (found.stopped) return error.SupersededByControl;
    if (found.session.len != change_ring.id_bytes) return error.CorruptStore;
    return .{ .cutoff = found.message_cutoff, .session = found.session.bytes, .generation = generation };
}

const message_after_launch = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT EXISTS(SELECT 1 FROM admission m WHERE m.session_ref=action.session_ref AND m.admission_id>?2 AND m.turn_id IS NULL AND " ++ rules.render(sourced_input.message("m")) ++ ") AS present FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id JOIN turn active ON active.turn_id=operation.turn_id WHERE action.action_id=?1 AND action.background_position IS NULL AND action.resolution_code IS NULL AND active.outcome_code IS NULL AND NOT " ++ rules.render(actionStopped("action", "operation")),
    .Args = struct { action_id: u64, cutoff: u64 },
    .Row = struct { present: bool },
    .cardinality = .optional,
});

pub fn messageAfterLaunch(a: anytype, binding: ActionAttemptBinding, cutoff: u64) !bool {
    var result: message_after_launch.Result = undefined;
    a.read(message_after_launch, .{ .action_id = binding.action_id, .cutoff = cutoff }, &result);
    try a.run();
    return if (result) |row| row.present else false;
}

const settle_facts = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ rsql.session_head_columns ++ ",operation.turn_id,action.background_position IS NOT NULL AS background," ++
        attemptRunnerSql() ++ " AS runner," ++
        rules.render(actionStopped("action", "operation")) ++ " AS stopped," ++ rules.render(directStop("action")) ++ " AS direct_stop,action.sender_handle " ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "WHERE action.action_id=?1 AND action.parent_operation_id=?2 AND action." ++ action_attempted_sql ++ " AND action.resolution_code IS NULL",
    .Args = struct { action_id: u64, parent_operation_id: u64 },
    .Row = struct { session: rsql.SessionHead, turn_id: rsql.Positive, background: bool, runner: ?tool_defs.Runner, stopped: bool, direct_stop: bool, sender_handle: ?Bounded(32) },
    .cardinality = .optional,
});

const resolve_action = rsql.Write(.{
    .sql = "UPDATE action_operation SET resolution_code=?2,resolution_content_id=?3,acceptance_position=?4,sender_handle=NULL,resolved_at=@now " ++
        "WHERE action_id=?1 AND parent_operation_id=?5 AND session_ref=@session(?6) AND " ++ action_attempted_sql ++ " AND resolution_code IS NULL",
    .Args = struct { action_id: u64, code: ActionResolutionCode, content_id: u64, position: u64, parent_operation_id: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.StaleActionAttemptBinding } },
});

pub const SettleAttempt = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .content = .{.branch}, .parts = .{.paged}, .capture = .{.paged} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { binding: ActionAttemptBinding, code: ActionResolutionCode, result: []const u8, saving: *@import("content_parts.zig").Saving, captures: *agents_md.Saving, io: std.Io, claimant: ?*const [app_call.handle_bytes]u8 = null };
    pub const Result = ActionSettlement;
    pub const Ordinary = store_core.Ordinary.action_attempt;
    pub const Guards = store_core.Ordinary.action_attempt;
    pub const Declined = error{};

    input: Input,
    final_input: sourced_input.Final = .{},
    facts: settle_facts.Result = undefined,
    code: ActionResolutionCode = undefined,
    completion: turn_domain.stopped_turn.Result = null,
    kept: bool = true,

    pub fn step(t: *SettleAttempt, r: *transition.Round(SettleAttempt), ran: ?rounds.At) !transition.Next(SettleAttempt) {
        const binding = t.input.binding;
        const at = ran orelse {
            t.input.saving.restart();
            r.read(settle_facts, .{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id }, &t.facts);
            if (try t.input.saving.step(r, t.input.io, r.faults()) != .round) return error.ContentChanged;
            return .{ .round = .facts };
        };
        const found = if (t.facts) |*row| row else return error.StaleActionAttemptBinding;
        switch (at) {
            .facts => {
                const facts: attempt_settlement.Facts = .{
                    .turn_id = found.turn_id.get(),
                    .runner = found.runner,
                    .held = if (found.sender_handle) |*held| held.slice() else null,
                    .stopped = found.stopped,
                    .direct_stop = found.direct_stop,
                };
                const claimant: ?[]const u8 = if (t.input.claimant) |handle| handle else null;
                var replaced = false;
                switch (try attempt_settlement.settle(facts, binding.turn_id, claimant, t.input.result)) {
                    .as_reported => t.code = t.input.code,
                    .stopped => |text| {
                        t.code = .cancelled;
                        t.kept = false;
                        t.input.saving.* = try .init(.{ .text = .{ .slice = text } });
                        if (try t.input.saving.step(r, t.input.io, r.faults()) != .round) return error.ContentChanged;
                        replaced = true;
                    },
                }
                if (found.stopped) r.read(turn_domain.stopped_turn, .{ .turn_id = binding.turn_id, .resolving_action_id = binding.action_id }, &t.completion);
                if (replaced or found.stopped) return .{ .round = .content };
                if (try t.saveResult(r, found) == .round) return .{ .round = .parts };
            },
            .content, .parts => if (try t.saveResult(r, found) == .round) return .{ .round = .parts },
            .capture => try t.input.captures.save(r, r.faults()),
        }
        if (t.input.captures.lookupNext(r)) return .{ .round = .capture };
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    fn saveResult(t: *SettleAttempt, r: *transition.Round(SettleAttempt), found: *settle_facts.Row) !enum { round, saved } {
        const binding = t.input.binding;
        if (r.faults().content_import) return error.InjectedContentImportFailure;
        const saved = switch (try t.input.saving.step(r, t.input.io, r.faults())) {
            .round => return .round,
            .saved => |saved| saved,
        };
        const content_id = saved.content_id;
        const positions = try r.positions(found.session);
        const position = try positions.take(1);
        if (!found.background) positions.added(.{ .result = saved.sized() });
        r.write(resolve_action, .{
            .action_id = binding.action_id,
            .code = t.code,
            .content_id = content_id,
            .position = position,
            .parent_operation_id = binding.parent_operation_id,
            .session = found.session,
        });
        positions.event(.{ .call_answered = .{ .operation = binding.parent_operation_id, .background = found.background, .attempted = true } });
        if (!found.background) tool_fulfillment.placeGroup(r, positions, binding.parent_operation_id, position);
        try t.final_input.admit(r, &found.session, binding.action_id, content_id, saved.sized(), .{ .background = found.background, .stopped = found.stopped });
        try turn_domain.queueStopCompletion(r, t.completion, binding.turn_id);
        try turn_domain.queueContinuation(r, binding.turn_id, found.session);
        t.input.captures.begin(&found.session);
        return .saved;
    }

    pub fn handOff(t: *SettleAttempt, admission: anytype) bool {
        const found = if (t.facts) |*row| row else return false;
        if (found.stopped or found.background) return false;
        admission.input.picked = &found.session.ref;
        return true;
    }

    pub fn committed(t: *const SettleAttempt) Result {
        return .{ .outcome = if (t.facts.?.stopped) .session_stop else .effect, .kept = t.kept };
    }
};

pub const SettlePlan = struct {
    pub const Read = rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT k.id," ++ rsql.session_head_columns ++ ",operation.turn_id,action.background_position IS NOT NULL AS background," ++
            attemptRunnerSql() ++ " AS runner," ++ rules.render(actionStopped("action", "operation")) ++ " AS stopped," ++
            rules.render(directStop("action")) ++ " AS direct_stop,action.sender_handle," ++
            store_schema.resolutionIs("operation.resolution_code", .tool_proposals) ++ " AND NOT EXISTS(SELECT 1 FROM model_output_item tool_call " ++
            "LEFT JOIN action_operation other ON other.parent_operation_id=tool_call.operation_id AND other.call_ordinal=tool_call.call_ordinal AND other.session_ref=action.session_ref " ++
            "WHERE tool_call.operation_id=operation.operation_id AND tool_call.session_ref=action.session_ref AND tool_call.item_kind=3 " ++
            "AND (other.action_id IS NULL OR other.action_id<>action.action_id) AND " ++ rules.render(tool_fulfillment.position("tool_call", "other")) ++ " IS NULL) AS group_complete," ++
            rules.render(actionStopped("action", "operation")) ++ " AND EXISTS(SELECT 1 FROM turn t WHERE t.turn_id=operation.turn_id AND t.session_ref=action.session_ref AND t.outcome_code IS NULL " ++
            "AND EXISTS(SELECT 1 FROM command stop WHERE stop.selected_turn_id=t.turn_id AND stop.target=action.session_ref) " ++
            "AND NOT EXISTS(SELECT 1 FROM action_operation pending WHERE pending.parent_operation_id=t.operation_id AND pending.session_ref=action.session_ref AND pending.resolution_code IS NULL AND pending.action_id<>action.action_id)) AS completes_stop," ++
            "s.parent_ref IS NOT NULL AND " ++ session_inbox.present("s.parent_ref") ++ " AS forwards,s.parent_ref,EXISTS(SELECT 1 FROM session archived WHERE archived.session_ref=s.parent_ref AND archived.archive_seq IS NOT NULL) AS parent_archived,CASE WHEN NOT " ++ session_inbox.stopOwed("s.session_ref") ++ " THEN 0 END AS forward_delivered " ++
            "FROM @rows(?1) k JOIN action_operation action ON action.session_ref=k.session AND action.action_id=k.id AND action.parent_operation_id=k.parent_operation_id " ++
            "AND action." ++ action_attempted_sql ++ " AND action.resolution_code IS NULL " ++
            "JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
            "JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref",
        .Args = rsql.RowList(struct { id: u64, session: change_ring.Id, parent_operation_id: u64 }),
        .Row = struct {
            id: u64,
            head: rsql.SessionHead,
            turn_id: rsql.Positive,
            background: bool,
            runner: ?tool_defs.Runner,
            stopped: bool,
            direct_stop: bool,
            sender_handle: ?Bounded(32),
            group_complete: bool,
            completes_stop: bool,
            forwards: bool,
            parent_ref: ?Bounded(session_id.bytes),
            parent_archived: bool,
            forward_delivered: ?u64,
        },
        .cardinality = .each,
    });
    pub const lookups = .{content_domain.PlanLookup};
    const counted: rsql.Expect = .{ .counted = .{ .otherwise = error.SetCountMiss } };
    const Ending = enum {
        owed,
        delivered,
        owed_quiet,
        delivered_quiet,

        fn of(delivered: bool, quiet: bool) Ending {
            return if (quiet) (if (delivered) .delivered_quiet else .owed_quiet) else if (delivered) .delivered else .owed;
        }
    };
    const final_key_prefix = "rui.core/action-final/";
    const final_key_bytes = final_key_prefix.len + std.fmt.count("{d}", .{std.math.maxInt(u64)});
    pub const writes = .{
        rsql.Write(.{
            .sql = "UPDATE action_operation SET resolution_code=r.code,resolution_content_id=r.content_id,acceptance_position=r.position,sender_handle=NULL,resolved_at=@now FROM @rows(?1) r " ++
                "WHERE action_operation.action_id=r.id AND action_operation.parent_operation_id=r.parent_operation_id AND action_operation.session_ref=r.session " ++
                "AND action_operation." ++ action_attempted_sql ++ " AND action_operation.resolution_code IS NULL",
            .Args = rsql.RowList(struct { id: u64, session: change_ring.Id, parent_operation_id: u64, code: ActionResolutionCode, content_id: u64, position: u64 }),
            .expect = counted,
        }),
        rsql.Write(.{
            .sql = "INSERT INTO conversation_entry(session_ref,session_position,entry_kind,turn_id,source_operation_id,recorded_at) SELECT r.session,r.position,7,r.turn_id,r.operation,@now FROM @rows(?1) r",
            .Args = rsql.RowList(struct { session: change_ring.Id, position: u64, turn_id: u64, operation: u64 }),
            .expect = counted,
        }),
        rsql.Write(.{
            .sql = std.fmt.comptimePrint("INSERT INTO command(command_key,kind,target,input_digest,primary_content_id,accepted,code,revision,created,command_seq) " ++
                "SELECT r.command_key,{d},r.session,r.digest,r.content_id,1,'',0,0,r.seq FROM @rows(?1) r", .{@import("../command_replay.zig").codeOf(.message)}),
            .Args = rsql.RowList(struct { session: change_ring.Id, command_key: rsql.RowText(final_key_bytes), digest: [32]u8, content_id: u64, seq: u64 }),
            .expect = counted,
        }),
        rsql.Write(.{
            .sql = std.fmt.comptimePrint("INSERT INTO admission(admission_id,session_ref,command_key,content_id,admission_position,admitted_at,source_action_id,source_kind) " ++
                "SELECT r.admission_id,r.session,c.command_key,c.primary_content_id,r.position,@now,r.action_id,{d} FROM @rows(?1) r JOIN command c ON c.command_seq=r.seq AND c.target=r.session", .{@backingInt(@import("../../source_kind.zig").SourceKind.action_final)}),
            .Args = rsql.RowList(struct { session: change_ring.Id, admission_id: u64, seq: u64, position: u64, action_id: u64 }),
            .expect = counted,
        }),
        rsql.Write(.{
            .sql = "UPDATE turn SET outcome_code='" ++ (turn_domain.TurnOutcome{ .cancelled = {} }).code() ++ "',outcome_content_id=NULL,outcome_position=r.position,outcome_at=@now," ++
                "outcome_report_code=NULL,outcome_report_message=NULL,outcome_report_code_cut=0,outcome_report_message_cut=0 FROM @rows(?1) r " ++
                "WHERE turn.turn_id=r.turn_id AND turn.session_ref=r.session AND turn.outcome_code IS NULL",
            .Args = rsql.RowList(struct { session: change_ring.Id, turn_id: u64, position: u64 }),
            .expect = counted,
        }),
        rsql.Write(.{
            .sql = "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,message_delivered,suppress_message) " ++
                "SELECT r.inbox_id,r.session,r.source_session,'ending',r.turn_id,NULL,CASE WHEN r.ending IN ('delivered','delivered_quiet') THEN 0 END," ++
                "CASE WHEN r.ending IN ('owed_quiet','delivered_quiet') THEN 1 ELSE 0 END FROM @rows(?1) r",
            .Args = rsql.RowList(struct { session: change_ring.Id, source_session: change_ring.Id, inbox_id: u64, turn_id: u64, ending: Ending }),
            .expect = counted,
        }),
        store_access.HeadChange.Statement,
    };

    pub const Input = struct {
        id: u64,
        session: change_ring.Id,
        parent_operation_id: u64,
        turn_id: u64,
        code: ActionResolutionCode,
        value: Value,
        claimant: ?*const [app_call.handle_bytes]u8 = null,
        stop_texts: bool = false,
    };
    pub const Value = union(enum) { text: []const u8, saved: struct { content_id: u64, sized: history_totals.Sized } };
    pub const Failure = error{ StaleActionAttemptBinding, SessionPositionExhausted, CorruptStore, StopTextUnread };
    pub const Identities = struct { second: u64, admission_id: u64, command_seq: u64, inbox_id: u64 };
    pub const Result = ActionSettlement;
    pub const Effect = void;
    const stop_runners = [_]tool_defs.Runner{ .bash, .read_image, .github_pr_watch, .timer, .app, .core };
    const Keyed = content_domain.Interning(1 + 1 + stop_runners.len);
    const Final = struct { position: u64, key: Bounded(final_key_bytes), digest: [32]u8 };
    pub const Values = struct {
        input: Input,
        code: ActionResolutionCode,
        contents: content_domain.Interning(1),
        saved: ?u64,
        position: u64,
        background: bool,
        stopped: bool,
        kept: bool,
        group: ?u64,
        final: ?Final,
        close: ?struct { position: u64, parent: ?change_ring.Id, ending: Ending },
        claim: store_access.Positions,
        sized: history_totals.Sized,

        fn change(values: *const Values, ids: Identities) error{CorruptStore}!?store_access.HeadChange {
            var claim = values.claim;
            if (values.final != null) claim.event(.{ .input_admitted = .{ .admission = ids.admission_id, .at = ids.second, .weight = .{ .bytes = values.sized.bytes, .parts = @intFromBool(values.sized.part) } } });
            if (values.close != null) claim.event(.turn_closed);
            claim.event(.{ .continuation_recorded = .{ .turn = values.input.turn_id } });
            return store_access.HeadChange.of(&claim);
        }
    };

    fn keyed(input: *const Input) Keyed {
        var texts: Keyed = .{};
        if (input.value == .text) _ = texts.add(input.value.text, false);
        if (input.stop_texts) {
            _ = texts.add(attempt_settlement.direct_stop_text, false);
            for (stop_runners) |runner| _ = texts.add(runner.stoppedText(false, ""), false);
        }
        return texts;
    }

    pub fn lookupCounts(input: *const Input) [1]usize {
        return .{keyed(input).count()};
    }

    pub fn lookupKeys(input: *const Input, keys: *transition.Plan(@This()).LookupKeys) void {
        keyed(input).keys(input.id, &keys[0]);
    }

    pub fn decide(row: *const Read.Row, input: Input, found: ?rsql.HeadsRead.Found, matches: transition.Plan(@This()).Matches) transition.Plan(@This()).Decision {
        return settle(row, input, found, matches) catch |err| .{ .failed = err };
    }

    fn settle(row: *const Read.Row, input: Input, found: ?rsql.HeadsRead.Found, matches: transition.Plan(@This()).Matches) Failure!transition.Plan(@This()).Decision {
        const facts: attempt_settlement.Facts = .{
            .turn_id = row.turn_id.get(),
            .runner = row.runner,
            .held = if (row.sender_handle) |*held| held.slice() else null,
            .stopped = row.stopped,
            .direct_stop = row.direct_stop,
        };
        var values: Values = .{
            .input = input,
            .code = input.code,
            .contents = .{},
            .saved = null,
            .position = undefined,
            .background = row.background,
            .stopped = row.stopped,
            .kept = true,
            .group = null,
            .final = null,
            .close = null,
            .claim = store_access.Positions.of(row.head, found),
            .sized = undefined,
        };
        const reported: ?[]const u8 = switch (input.value) {
            .text => |text| text,
            .saved => null,
        };
        const text = switch (try attempt_settlement.settle(facts, input.turn_id, if (input.claimant) |handle| handle else null, reported orelse "")) {
            .as_reported => reported,
            .stopped => |replaced| replaced: {
                values.code = .cancelled;
                values.kept = false;
                break :replaced replaced;
            },
        };
        var texts = keyed(&input);
        try texts.found(matches[0]);
        const sized = if (text) |bytes| interned: {
            const slot = texts.slotOf(bytes) orelse return error.StopTextUnread;
            _ = values.contents.adopt(&texts, slot);
            break :interned values.contents.sized(0);
        } else saved: {
            values.saved = input.value.saved.content_id;
            break :saved input.value.saved.sized;
        };
        values.sized = sized;
        const claim = &values.claim;
        values.position = try claim.take(1);
        if (!row.background) claim.added(.{ .result = sized });
        claim.event(.{ .call_answered = .{ .operation = input.parent_operation_id, .background = row.background, .attempted = true } });
        if (!row.background and row.group_complete) values.group = row.turn_id.get();
        if (row.background and !row.stopped) {
            var final: Final = .{ .position = undefined, .key = .{}, .digest = undefined };
            final.key.len = (std.fmt.bufPrint(&final.key.bytes, final_key_prefix ++ "{d}", .{input.id}) catch unreachable).len;
            final.digest = content_string.digest(final.key.slice());
            final.position = try claim.take(1);
            values.final = final;
        }
        if (row.completes_stop) {
            values.close = .{ .position = try claim.take(1), .parent = if (!row.forwards) null else if (row.parent_ref) |parent| (parent.slice()[0..change_ring.id_bytes].*) else return error.CorruptStore, .ending = Ending.of(row.forward_delivered != null, row.parent_archived) };
        }
        _ = try values.change(.{ .second = 1, .admission_id = 1, .command_seq = 1, .inbox_id = 1 });
        return .{ .proceed = values };
    }

    pub fn needs(values: *const Values, comptime name: []const u8) bool {
        if (comptime std.mem.eql(u8, name, "inbox_id")) return if (values.close) |close| close.parent != null else false;
        return values.final != null;
    }

    pub fn rows(values: *const Values, ids: Identities) transition.Plan(@This()).Writes {
        const input = &values.input;
        const content_id = values.saved orelse values.contents.contentId(0);
        return .{
            .{ .id = input.id, .session = input.session, .parent_operation_id = input.parent_operation_id, .code = values.code, .content_id = content_id, .position = values.position },
            if (values.group) |turn_id| .{ .session = input.session, .position = values.position, .turn_id = turn_id, .operation = input.parent_operation_id } else null,
            if (values.final) |*final| .{ .session = input.session, .command_key = .{ .bytes = final.key.slice() }, .digest = final.digest, .content_id = content_id, .seq = ids.command_seq } else null,
            if (values.final) |*final| .{ .session = input.session, .admission_id = ids.admission_id, .seq = ids.command_seq, .position = final.position, .action_id = input.id } else null,
            if (values.close) |close| .{ .session = input.session, .turn_id = input.turn_id, .position = close.position } else null,
            if (values.close) |close| if (close.parent) |parent| .{ .session = parent, .source_session = input.session, .inbox_id = ids.inbox_id, .turn_id = input.turn_id, .ending = close.ending } else null else null,
            values.change(ids) catch unreachable,
        };
    }

    pub fn result(values: Values) Result {
        return .{ .outcome = if (values.stopped) .session_stop else .effect, .kept = values.kept };
    }

    pub fn effect(_: Input, _: Identities) Effect {}
};

const uncertain_actions = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT action.action_id,action.sender_handle FROM action_operation action @index(action_operation_ready) " ++
        "JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "WHERE action.resolved_at=0 AND action." ++ action_attempted_sql ++
        " AND NOT (action.sender_handle IS NOT NULL AND action.sender_handle>=?1 AND action.sender_handle<?2 AND " ++ builtinCallSql(.app) ++ ")" ++
        " AND action.task_handed_at IS NULL ORDER BY action.action_id",
    .Args = struct { live_low: []const u8, live_high: []const u8 },
    .Row = HeldRow,
    .cardinality = .each,
});

const HeldRow = struct { action_id: rsql.Positive, sender_handle: ?Bounded(app_call.handle_bytes) };

const line_claims = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT action.action_id,action.sender_handle FROM action_operation action " ++
        "JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "WHERE action.sender_handle>=?1 AND action.sender_handle<?2 AND action.resolution_code IS NULL AND action." ++ action_attempted_sql ++
        " AND " ++ builtinCallSql(.app) ++ " ORDER BY action.action_id",
    .Args = struct { low: []const u8, high: []const u8 },
    .Row = HeldRow,
    .cardinality = .each,
});

pub const held_facts = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ rsql.session_head_columns ++ ",action.parent_operation_id,operation.turn_id,action.background_position IS NOT NULL AS background," ++ attemptRunnerSql() ++ " AS runner," ++ rules.render(actionStopped("action", "operation")) ++ " AS stopped," ++ rules.render(directStop("action")) ++ " AS direct_stop,action.app_restarts_left AS restarts_left FROM action_operation action " ++
        "JOIN model_call operation ON operation.operation_id=action.parent_operation_id JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "WHERE action.action_id=?1 AND action.resolution_code IS NULL AND action." ++ action_attempted_sql,
    .Args = struct { action_id: u64 },
    .Row = struct { session: rsql.SessionHead, parent_operation_id: rsql.Positive, turn_id: rsql.Positive, background: bool, runner: ?tool_defs.Runner, stopped: bool, direct_stop: bool, restarts_left: ?u64 },
    .cardinality = .optional,
});

const resolve_uncertain = rsql.Write(.{
    .sql = "UPDATE action_operation SET resolution_code=?5,resolution_content_id=?2,acceptance_position=?3,resolved_at=@now " ++
        "WHERE action_id=?1 AND session_ref=@session(?4) AND resolution_code IS NULL AND " ++ action_attempted_sql,
    .Args = struct { action_id: u64, content_id: u64, position: u64, session: rsql.SessionHead, code: ActionResolutionCode },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.ActionSelectionChanged } },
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
        inline .bash, .core, .mcp, .read_image, .github_pr_watch, .timer => |kind| comptime blk: {
            @setEvalBranchQuota(1_000_000);
            break :blk .ofBytes(kind.indeterminateText(), false);
        },
        .app => comptime blk: {
            @setEvalBranchQuota(1_000_000);
            break :blk .ofBytes(tool_defs.Runner.app.indeterminateText(), false);
        },
        .imported => error.CorruptStore,
        .provider => unreachable,
    };
}

fn attemptRunnerSql() []const u8 {
    return "(" ++ offeredCallSelectSql("action", "operation", tool_defs.sql.runnerOf("tool.owner", "tool.name")) ++ ")";
}

pub const stopped_text = "Action was stopped.";

pub fn endHeld(r: anytype, final_input: *sourced_input.Final, action_id: u64, found: *const held_facts.Row, completion: turn_domain.stopped_turn.Result, content_id: u64, sized: history_totals.Sized, otherwise: ActionResolutionCode) !void {
    const turn_id = found.turn_id.get();
    const positions = try r.positions(found.session);
    const position = try positions.take(1);
    if (!found.background) positions.added(.{ .result = sized });
    r.write(resolve_uncertain, .{ .action_id = action_id, .content_id = content_id, .position = position, .session = found.session, .code = if (found.direct_stop) .cancelled else otherwise });
    positions.event(.{ .call_answered = .{ .operation = found.parent_operation_id.get(), .background = found.background, .attempted = true } });
    if (!found.background) tool_fulfillment.placeGroup(r, positions, found.parent_operation_id.get(), position);
    try final_input.admit(r, &found.session, action_id, content_id, sized, .{ .background = found.background, .stopped = found.stopped });
    try turn_domain.queueStopCompletion(r, completion, turn_id);
    try turn_domain.queueContinuation(r, turn_id, found.session);
}

const UncertainChoice = struct {
    active: ActiveOperationFilter,
    open: ?app_call.OpenLine = null,
    chosen: ?u64 = null,

    pub fn visit(choice: *UncertainChoice, row: *const HeldRow) bool {
        if (choice.active.contains(row.action_id.get())) return true;
        if (choice.open) |open| {
            const handle = row.sender_handle orelse return true;
            if (open.holds(handle.slice())) return true;
        }
        choice.chosen = row.action_id.get();
        return false;
    }
};

pub const RecoverUncertain = struct {
    pub const rounds = transition.rounds(.{ .scan = .{.always}, .facts = .{.always}, .completion = .{.branch} });
    pub const round_budget = 3;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .facts;
    pub const Scope = union(enum) { host: app_call.Range, closed: Closed };
    pub const Closed = struct { instance: app_call.Range, open: app_call.OpenLine };
    pub const Input = struct { active: ActiveOperationFilter, scope: Scope };
    pub const Result = bool;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{ActionSelectionChanged};
    pub const Declined = error{};

    input: Input,
    final_input: sourced_input.Final = .{},
    choice: UncertainChoice = undefined,
    facts: held_facts.Result = undefined,
    cut: app_call.CutOff = .indeterminate,
    content: content_domain.Import = undefined,
    completion: turn_domain.stopped_turn.Result = undefined,

    pub fn step(t: *RecoverUncertain, r: *transition.Round(RecoverUncertain), ran: ?rounds.At) !transition.Next(RecoverUncertain) {
        const at = ran orelse {
            t.choice = .{ .active = t.input.active };
            const limit = try std.math.add(u64, t.input.active.maximum_exclusions, 1);
            switch (t.input.scope) {
                .host => |*live| r.readEach(uncertain_actions, .{ .live_low = &live.low, .live_high = &live.high }, limit, &t.choice),
                .closed => |*closed| {
                    t.choice.open = closed.open;
                    r.readEach(line_claims, .{ .low = &closed.instance.low, .high = &closed.instance.high }, std.math.maxInt(u64), &t.choice);
                },
            }
            return .{ .round = .scan };
        };
        const action_id = t.choice.chosen orelse return .{ .done = false };
        switch (at) {
            .scan => {
                r.read(held_facts, .{ .action_id = action_id }, &t.facts);
                return .{ .round = .facts };
            },
            .facts => {
                const found = t.facts orelse return error.ActionSelectionChanged;
                t.cut = if (found.direct_stop or found.stopped or found.runner != .app) .indeterminate else app_call.cutOff(r, action_id, found.session, found.restarts_left);
                if (t.cut == .offer_again) {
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
            .completion => {
                const found = &t.facts.?;
                const text = if (found.direct_stop) stopped_text else if (t.cut == .restart_limit) app_call.restart_limit_text else switch (t.input.scope) {
                    .host => indeterminateText(found.runner),
                    .closed => app_call.cut_off_text,
                };
                const content_id = try content_domain.importBytes(r, &t.content, text);
                try endHeld(r, &t.final_input, action_id, found, t.completion, content_id, t.content.sized(), if (t.cut == .restart_limit) .failed else .indeterminate);
                return .commit;
            },
        }
    }

    pub fn committed(_: *const RecoverUncertain) Result {
        return true;
    }
};

const ready_facts_sql = "SELECT action.action_id,action.parent_operation_id,operation.turn_id," ++ rsql.session_head_columns ++ ",action.background_position IS NOT NULL AS background,";
const ready_facts_from_sql = "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
    "JOIN turn active ON active.turn_id=operation.turn_id JOIN session s ON s.session_ref=action.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref ";
const ReadyFacts = struct { action_id: rsql.Positive, parent_operation_id: rsql.Positive, turn_id: rsql.Positive, session: rsql.SessionHead, background: bool, timeout_override_ms: ?rsql.Positive };

fn readyFacts(comptime runner: tool_defs.Runner) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = ready_facts_sql ++ (if (runner == .bash) "action.bash_timeout_override_ms" else "NULL") ++ " AS timeout_override_ms " ++ ready_facts_from_sql ++
            "WHERE action.action_id=?1 AND " ++ ready_sql ++ " AND " ++ builtinCallSql(runner),
        .Args = struct { action_id: u64 },
        .Row = ReadyFacts,
        .cardinality = .optional,
    });
}

pub const ReadyAction = struct {
    action_id: u64,
    runner: tool_defs.Runner,
    background: bool = false,
    server: Bounded(tool_defs.max_server_bytes) = .{},
};

pub fn nextAction(a: anytype, comptime runner: tool_defs.Runner, capacity: Capacity, picks: ?*const Picks, missed: *Picks.Miss) !?ReadyAction {
    if (runner == .core or runner == .provider or runner == .app or runner == .imported) @compileError("only Action runners can select Actions");
    var next: next_ready_action.Result = undefined;
    queueReadyCall(a, capacity, picks, &next);
    try a.run();
    if (picks) |chosen| if (chosen.call != null and next == null) {
        missed.* = .{ .call = true };
        return null;
    };
    const found = if (next) |*row| row else return null;
    if (found.runner != runner or found.arguments_gone) return null;
    return readyAction(found);
}

fn queueReadyFacts(a: anytype, selected: ReadyAction, facts: *?ReadyFacts) void {
    switch (selected.runner) {
        inline .core, .bash, .mcp, .read_image, .github_pr_watch, .timer => |runner| a.read(readyFacts(runner), .{ .action_id = selected.action_id }, facts),
        .provider, .app, .imported => unreachable,
    }
}

pub const ResolveSelected = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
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
            queueReadyFacts(r, t.input.selected, &t.facts);
            content_domain.lookup(r, &t.content);
            return .{ .round = .facts };
        }
        const found = if (t.facts) |*row| row else return .commit;
        if (r.faults().content_import) return error.InjectedContentImportFailure;
        const content_id = try content_domain.importBytes(r, &t.content, t.input.text);
        try queueResolution(r, .{ .action_id = t.input.selected.action_id, .parent_operation_id = found.parent_operation_id.get(), .turn_id = found.turn_id.get(), .session = found.session.ref }, found.session, t.input.code, content_id, t.content.sized(), .call_line, found.background);
        try t.final_input.admit(r, &found.session, t.input.selected.action_id, content_id, t.content.sized(), .{ .background = found.background, .stopped = false });
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    pub fn committed(_: *const ResolveSelected) Result {}
};

pub const AdmitSelected = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { io: std.Io, selected: ReadyAction, timeout_ms: u64 };
    pub const Result = ?ActionAttemptAdmission;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{ActionSelectionChanged};
    pub const Declined = error{};

    input: Input,
    facts: ?ReadyFacts = undefined,
    sender: [32]u8 = undefined,

    pub fn step(t: *AdmitSelected, r: *transition.Round(AdmitSelected), ran: ?rounds.At) !transition.Next(AdmitSelected) {
        if (ran == null) {
            queueReadyFacts(r, t.input.selected, &t.facts);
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
        try queueAttempt(r, .{ .action_id = t.input.selected.action_id, .sender_handle = &t.sender, .session = found.session, .timeout_ms = if (found.timeout_override_ms) |value| value.get() else t.input.timeout_ms });
        if (r.faults().attempt_before_commit) return error.InjectedAttemptCommitFailure;
        return .commit;
    }

    pub fn committed(t: *const AdmitSelected) Result {
        const found = t.facts orelse return null;
        return .{ .permit = .{ .binding = .{ .action_id = t.input.selected.action_id, .parent_operation_id = found.parent_operation_id.get(), .turn_id = found.turn_id.get(), .session = found.session.ref } } };
    }
};
const mcp_input = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT tool_call.session_position AS position,action.session_ref AS session,action.sender_handle," ++ content_domain.Field.bytes("name") ++ " AS name,tool.remote_name,tool.server," ++ content_domain.Field.textColumns("input_schema", "tool.input_schema_content_id") ++ ",action.attempt_timeout_ms AS timeout_ms," ++
        "EXISTS(SELECT 1 FROM tool_set_member bash_member JOIN tool_record bash_tool ON bash_tool.tool_record_id=bash_member.tool_record_id " ++
        "WHERE bash_member.tool_set_id=operation.tool_set_id AND bash_tool.name='bash') AS bash_offered," ++
        "(SELECT m.metadata_content_id FROM session_revision m WHERE m.session_ref=action.session_ref AND m.revision=operation.settings_revision) AS metadata_id FROM action_operation action " ++
        "JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN model_output_item tool_call ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++
        content_domain.Field.joinStored("name", "tool_call.name_content_id") ++
        "JOIN tool_set_member member ON member.tool_set_id=operation.tool_set_id " ++
        "JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id " ++ mcp_name_sql ++ " " ++
        content_domain.Field.join("input_schema", "tool.input_schema_content_id") ++
        "WHERE action.action_id=?1 AND action.parent_operation_id=?2 AND operation.turn_id=?3 AND action." ++ action_attempted_sql ++
        " AND action.resolution_code IS NULL AND " ++ mcpCallSql("action", "operation"),
    .Args = struct { action_id: u64, parent_operation_id: u64, turn_id: u64 },
    .Row = struct { position: ?rsql.Positive, session: *Bounded(session_id.max_reference_bytes), sender_handle: *Bounded(32), name: *Bounded(tool_name.max_bytes), remote_name: *Bounded(tool_name.max_bytes), server: *Bounded(tool_defs.max_server_bytes), input_schema_ref: rsql.Positive, input_schema_length: ?u64, input_schema_digest: ?[32]u8, input_schema_private: ?bool, timeout_ms: rsql.Positive, bash_offered: bool, metadata_id: ?rsql.Positive },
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
    out.binding = binding;
    out.runner = .{ .mcp = .{ .bash_offered = false, .parent = null, .root = .{ .len = 0 }, .name = .{ .len = 0 }, .remote_name = .{ .len = 0 }, .server = .{ .len = 0 }, .input_schema = null, .metadata = null } };
    const specific = &out.runner.mcp;
    var row: mcp_input.Row = .{ .position = null, .session = &out.session, .sender_handle = &out.sender_handle, .name = &specific.name, .remote_name = &specific.remote_name, .server = &specific.server, .input_schema_ref = undefined, .input_schema_length = null, .input_schema_digest = null, .input_schema_private = null, .timeout_ms = undefined, .bash_offered = undefined, .metadata_id = null };
    var found: store_access.Found = undefined;
    a.readInto(mcp_input, .{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id, .turn_id = binding.turn_id }, &row, &found);
    try a.run();
    if (!found.get()) return error.StaleActionAttemptBinding;
    specific.input_schema = switch (try content_domain.Field.of(&row, "input_schema")) {
        .present => |schema| if (schema.metadata.private) return error.CorruptStore else .{ .length = schema.metadata.byte_length, .digest = schema.metadata.digest },
        .unavailable => null,
    };
    specific.bash_offered = row.bash_offered;
    if (row.metadata_id) |id| {
        var metadata: content_domain.content_field.Result = null;
        a.read(content_domain.content_field, .{ .content_id = id.get() }, &metadata);
        try a.run();
        if (metadata) |saved| {
            if (saved.private) return error.CorruptStore;
            specific.metadata = .{ .length = saved.byte_length, .digest = saved.digest };
        }
    }
    out.timeout_ms = row.timeout_ms.get();
    const position = (row.position orelse return error.CorruptStore).get();
    const reference = (try reads_domain.proposal(a, out.session.slice(), position)).fields[@backingInt(tool_proposal.Field.arguments)] orelse return error.CorruptStore;
    out.arguments = .{ .length = reference.length, .digest = reference.digest };
    specific.root = out.session;
    specific.parent = null;
    var first = true;
    while (true) {
        var ancestry: session_parent.Result = undefined;
        a.read(session_parent, .{ .session = specific.root.slice() }, &ancestry);
        try a.run();
        const parent = (ancestry orelse break).parent;
        if (first) specific.parent = parent;
        first = false;
        specific.root = parent orelse break;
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
