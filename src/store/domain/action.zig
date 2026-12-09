const std = @import("std");
pub const Capacity = @import("../../execution.zig").DispatchCapacity;
const attempt = @import("../../attempt.zig");
const tool_presentation = @import("../../tool_presentation.zig");
const turn_ending = @import("../../turn_ending.zig");
const tool_proposal = @import("../../tool_proposal.zig");
const workspace_path = @import("../../workspace_path.zig");
const outcome_code = @import("../../outcome_code.zig");
const content_string = @import("../../content_string.zig");
const tool_name = @import("../../tool_name.zig");
const idempotency_key = @import("../../idempotency_key.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const change_ring = @import("../../change_ring.zig");
const ready_set = @import("../../ready_set.zig");
const session_id = @import("../../session_id.zig");
const app_call = @import("app_call.zig");
const tool_defs = @import("../../tool_record.zig");
const store_core = @import("../Store.zig");
const sourced_input = @import("sourced_input.zig");
const rsql = @import("../rsql.zig");
const rules = @import("../rules/rule.zig");
const content_domain = @import("content.zig");
const reads_domain = @import("reads.zig");
const sqlite = @import("../sqlite.zig");
const store_access = @import("../access.zig");
const transition = @import("../transition.zig");
const turn_domain = @import("turn.zig");
const forward_domain = @import("forward.zig");
const session_link = @import("session_link.zig");
const agents_md = @import("agents_md.zig");
const ContentReference = content_domain.ContentReference;
const Faults = store_core.Faults;

fn handleSql(comptime projection: []const u8, comptime extra: []const u8) []const u8 {
    return "SELECT " ++ projection ++ " FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN session s ON s.session_ref=action.session_ref WHERE action.sender_handle=?1 AND action.attempt_ordinal=1 " ++ extra ++ " LIMIT 1";
}

pub const live_by_handle = rsql.Read(.{
    .sql = handleSql("action.action_id,s.session_ref,s.workspace_key,s.next_position,s.head,action.background_position IS NOT NULL AS background,action.resolution_code IS NOT NULL AS resolved," ++ rules.render(actionStopped("action", "operation")) ++ " AS stopped", ""),
    .Args = struct { handle: []const u8 },
    .Row = struct { action_id: rsql.Positive, session: rsql.SessionHead, background: bool, resolved: bool, stopped: bool },
    .cardinality = .optional,
});

pub const peer_by_handle = rsql.Read(.{
    .sql = handleSql("s.session_ref,s.workspace_key,s.next_position,s.head", "AND action.resolution_code IS NULL AND NOT " ++ rules.render(actionStopped("action", "operation"))),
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

/// An offered MCP tool named by `name_bytes`, an SQL expression for a name's bytes.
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

/// A person's or peer's Message arrived after the approval was asked, which declines it; `index` names the hint the statement reads it by.
fn messageDeclinesApproval(comptime action: []const u8, comptime index: ?[]const u8) rules.Expr {
    return rules.of("EXISTS(SELECT 1 FROM admission m @index({index}) WHERE m.session_ref={action}.session_ref AND {message} AND m.admission_position>{action}.approval_position)", .{
        .index = index,
        .action = action,
        .message = sourced_input.message("m"),
    });
}

/// An approval can still take a person's decision: unauthorized, unresolved, its Turn open or the Action backgrounded, and no Message declined it.
pub fn externalDecisionEligible(comptime action: []const u8, comptime turn: []const u8) rules.Expr {
    return rules.of("{action}.authorized=0 AND {action}.resolution_code IS NULL AND ({turn}.outcome_code IS NULL OR {action}.background_position IS NOT NULL) AND NOT {declines}", .{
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
        "a.authorized=0 AND a.resolution_code IS NULL AND (t.outcome_code IS NULL OR a.background_position IS NOT NULL) AND NOT EXISTS(SELECT 1 FROM admission m @index(admission_position) WHERE m.session_ref=a.session_ref AND m.source_kind IN (1,2) AND m.admission_position>a.approval_position)",
        comptime rules.render(externalDecisionEligible("a", "t")),
    );
}

fn stopSelects(comptime action: []const u8, comptime operation: []const u8) rules.Expr {
    return rules.of("(source_stop.action_cutoff>={action}.action_id OR source_stop.selected_turn_id={operation}.turn_id)", .{ .action = action, .operation = operation });
}

fn sessionStop(comptime action: []const u8, comptime operation: []const u8) rules.Expr {
    return rules.of("source_stop.session_ref={action}.session_ref AND {selects}", .{ .action = action, .selects = stopSelects(action, operation) });
}

/// A Session is stopped for what `selected` picks: a stop of that Session that selects it, or an unsettled stop owed to it as a child.
pub fn sessionStopped(comptime session: rules.Expr, comptime selected: rules.Expr) rules.Expr {
    return rules.of("(EXISTS(SELECT 1 FROM command source_stop WHERE source_stop.session_ref={session} AND {selected}) OR EXISTS(SELECT 1 FROM session_link owed WHERE owed.child_ref={session} AND owed.settled=0))", .{ .session = session, .selected = selected });
}

pub fn actionStopKeysSql(comptime action: []const u8, comptime operation: []const u8) []const u8 {
    return "SELECT source_stop.command_key FROM command source_stop WHERE " ++ rules.render(sessionStop(action, operation));
}

/// An Action is stopped directly by another Action's stop_action call, or by an accepted action_stop command that
/// selected it rather than answering with its final Resolution.
///
/// The command probe names `command_action`: almost every command row leaves `action_id` null, so MySQL's statistics
/// give that index one distinct value and cost a keyed probe the same as reading the whole table.
pub fn directStop(comptime action: []const u8) rules.Expr {
    return rules.of("(EXISTS(SELECT 1 FROM action_stop direct_stop WHERE direct_stop.target_action_id={action}.action_id) OR " ++
        "EXISTS(SELECT 1 FROM command direct_command @index(command_action) WHERE direct_command.action_id={action}.action_id AND direct_command.kind=9 AND direct_command.accepted=1 AND direct_command.resolution_position IS NULL))", .{ .action = action });
}

pub fn actionStopped(comptime action: []const u8, comptime operation: []const u8) rules.Expr {
    return rules.of("({session} OR {direct})", .{
        .session = sessionStopped(rules.of("{action}.session_ref", .{ .action = action }), stopSelects(action, operation)),
        .direct = directStop(action),
    });
}

/// A stop is complete once its selected Turn has ended by `end` and every Action it covers was accepted by then.
pub fn stopCompleted(comptime stop: []const u8, comptime turn: []const u8, comptime end: rules.Expr) rules.Expr {
    return rules.of("({stop}.selected_turn_id IS NULL OR ({turn}.outcome_position IS NOT NULL AND ({end} IS NULL OR {turn}.outcome_position<={end}))) AND " ++
        "NOT EXISTS(SELECT 1 FROM action_operation selected_action WHERE selected_action.session_ref={stop}.session_ref AND selected_action.action_id<={stop}.action_cutoff AND " ++
        "(selected_action.acceptance_position IS NULL OR ({end} IS NOT NULL AND selected_action.acceptance_position>{end})))", .{ .stop = stop, .turn = turn, .end = end });
}

test "stop rules render the text the stop statements were built from" {
    try std.testing.expectEqualStrings("((EXISTS(SELECT 1 FROM command source_stop WHERE source_stop.session_ref=action.session_ref AND (source_stop.action_cutoff>=action.action_id OR source_stop.selected_turn_id=operation.turn_id)) OR EXISTS(SELECT 1 FROM session_link owed WHERE owed.child_ref=action.session_ref AND owed.settled=0)) OR (EXISTS(SELECT 1 FROM action_stop direct_stop WHERE direct_stop.target_action_id=action.action_id) OR EXISTS(SELECT 1 FROM command direct_command @index(command_action) WHERE direct_command.action_id=action.action_id AND direct_command.kind=9 AND direct_command.accepted=1 AND direct_command.resolution_position IS NULL)))", comptime rules.render(actionStopped("action", "operation")));
    try std.testing.expectEqualStrings("((EXISTS(SELECT 1 FROM command source_stop WHERE source_stop.session_ref=a.session_ref AND (source_stop.action_cutoff>=a.action_id OR source_stop.selected_turn_id=operation.turn_id)) OR EXISTS(SELECT 1 FROM session_link owed WHERE owed.child_ref=a.session_ref AND owed.settled=0)) OR (EXISTS(SELECT 1 FROM action_stop direct_stop WHERE direct_stop.target_action_id=a.action_id) OR EXISTS(SELECT 1 FROM command direct_command @index(command_action) WHERE direct_command.action_id=a.action_id AND direct_command.kind=9 AND direct_command.accepted=1 AND direct_command.resolution_position IS NULL)))", comptime rules.render(actionStopped("a", "operation")));
    try std.testing.expectEqualStrings("(stop.selected_turn_id IS NULL OR (t.outcome_position IS NOT NULL AND (NULL IS NULL OR t.outcome_position<=NULL))) AND NOT EXISTS(SELECT 1 FROM action_operation selected_action WHERE selected_action.session_ref=stop.session_ref AND selected_action.action_id<=stop.action_cutoff AND (selected_action.acceptance_position IS NULL OR (NULL IS NOT NULL AND selected_action.acceptance_position>NULL)))", comptime rules.render(stopCompleted("stop", "t", rules.of("NULL", .{}))));
    try std.testing.expectEqualStrings("(s.selected_turn_id IS NULL OR (t.outcome_position IS NOT NULL AND (?3 IS NULL OR t.outcome_position<=?3))) AND NOT EXISTS(SELECT 1 FROM action_operation selected_action WHERE selected_action.session_ref=s.session_ref AND selected_action.action_id<=s.action_cutoff AND (selected_action.acceptance_position IS NULL OR (?3 IS NOT NULL AND selected_action.acceptance_position>?3)))", comptime rules.render(stopCompleted("s", "t", rules.of("?3", .{}))));
    try std.testing.expectEqualStrings("SELECT source_stop.command_key FROM command source_stop WHERE source_stop.session_ref=action.session_ref AND (source_stop.action_cutoff>=action.action_id OR source_stop.selected_turn_id=operation.turn_id)", comptime actionStopKeysSql("action", "operation"));
    try std.testing.expectEqualStrings("(EXISTS(SELECT 1 FROM command source_stop WHERE source_stop.session_ref=m.session_ref AND m.admission_id<=source_stop.admission_cutoff) OR EXISTS(SELECT 1 FROM session_link owed WHERE owed.child_ref=m.session_ref AND owed.settled=0))", comptime rules.render(sessionStopped(rules.of("m.session_ref", .{}), rules.of("m.admission_id<=source_stop.admission_cutoff", .{}))));
}

pub fn unresolved(comptime action: []const u8) rules.Expr {
    return rules.of("{action}.resolution_code IS NULL", .{ .action = action });
}

/// An Action may still run: unresolved, its Turn open or the Action backgrounded, and not stopped.
pub fn eligible(comptime action: []const u8, comptime operation: []const u8, comptime turn: []const u8) rules.Expr {
    return rules.of("{unresolved} AND ({turn}.outcome_code IS NULL OR {action}.background_position IS NOT NULL) AND NOT {stopped}", .{
        .unresolved = unresolved(action),
        .turn = turn,
        .action = action,
        .stopped = actionStopped(action, operation),
    });
}

/// An authorized call that has not been attempted may still run.
pub const ready_sql = "action.authorized=1 AND action.attempt_ordinal=0 AND " ++ rules.render(eligible("action", "operation", "active"));

fn runnerIs(comptime runner: tool_defs.Runner) []const u8 {
    return tool_defs.sql.runnerTest("tool.owner", "tool.name", runner);
}

/// Each call's runner must be ready for it: provider, app and imported calls are not the Host's to start, an MCP call
/// waits for an open MCP lane, a Bash call for the Bash preparation lane, and a built-in stop_action for its targets.
const runner_ready_sql = "NOT (" ++ runnerIs(.provider) ++ " OR " ++ runnerIs(.app) ++ " OR " ++ runnerIs(.imported) ++ ") " ++
    "AND (?2=1 OR NOT " ++ runnerIs(.mcp) ++ ") AND (?3=1 OR NOT " ++ runnerIs(.bash) ++ ") " ++
    "AND (NOT " ++ runnerIs(.core) ++ " OR " ++ stop_targets_settled_sql ++ ")";

const stop_targets_settled_sql = "NOT EXISTS(SELECT 1 FROM action_stop waiting JOIN action_operation target ON target.action_id=waiting.target_action_id " ++
    "WHERE waiting.source_action_id=action.action_id AND target.resolution_code IS NULL)";

/// Which ready-set lane a call's runner starts it in; a lane that is not open now holds its calls back.
fn laneSql(comptime lane: ready_set.Lane) []const u8 {
    return switch (lane) {
        .core => runnerIs(.core) ++ " AND " ++ stop_targets_settled_sql,
        .mcp => runnerIs(.mcp),
        .bash => runnerIs(.bash),
        .local => "NOT (" ++ runnerIs(.provider) ++ " OR " ++ runnerIs(.app) ++ " OR " ++ runnerIs(.core) ++ " OR " ++ runnerIs(.mcp) ++ " OR " ++ runnerIs(.bash) ++ ")",
    };
}

/// The Session's oldest call ready in `lane`, packed as its action_id times two plus one when a database team deleted
/// its arguments (#2371); `ready_set_row.unpackCall` reads it back.
pub fn readyCallSql(comptime session: []const u8, comptime lane: ready_set.Lane) []const u8 {
    return "(SELECT min(action.action_id*2+(CASE WHEN arguments.content_id IS NULL THEN 1 ELSE 0 END)) " ++ ready_call_from_sql ++
        "WHERE action.session_ref=" ++ session ++ " AND " ++ ready_sql ++ " AND " ++ offered_name_sql ++ " AND " ++ laneSql(lane) ++ ")";
}

/// What a ready-call read joins: each Action with its Operation, Turn and call, the tools its Operation offered (a read
/// keeps those `offered_name_sql` matches), and its arguments, NULL when a database team deleted them.
pub const ready_call_from_sql = "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
    "JOIN turn active ON active.turn_id=operation.turn_id " ++
    "JOIN model_output_item tool_call ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++ callOfferJoinsSql("operation") ++
    content_domain.Field.join("arguments", "tool_call.arguments_content_id");

/// Every call takes a free execution slot to start, whatever its runner (Divyansh 12-05: no exemption for stop_action).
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
};

/// The oldest call any runner can start now, read in one walk of the ready index, and whether a database team
/// deleted its arguments (#2371).
fn NextReadyAction(comptime from: []const u8, comptime scope: []const u8, comptime Args: type) type {
    return rsql.Read(.{
        .sql = "SELECT action.action_id,action.parent_operation_id,operation.turn_id,s.session_ref,s.workspace_key,s.next_position,s.head,action.background_position IS NOT NULL AS background," ++
            "action.bash_timeout_override_ms," ++ tool_defs.sql.runnerOf("tool.owner", "tool.name") ++ " AS runner,tool.name,tool.server,arguments.content_id IS NULL AS arguments_gone " ++
            "FROM action_operation action" ++ from ++ " JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
            "JOIN turn active ON active.turn_id=operation.turn_id JOIN session s ON s.session_ref=action.session_ref " ++
            "JOIN model_output_item tool_call ON tool_call.operation_id=action.parent_operation_id AND tool_call.call_ordinal=action.call_ordinal " ++ callOfferJoinsSql("operation") ++
            content_domain.Field.join("arguments", "tool_call.arguments_content_id") ++
            "WHERE " ++ scope ++ ready_sql ++ " AND " ++ offered_name_sql ++ " AND " ++ slot_sql ++ " AND " ++ runner_ready_sql ++ " " ++
            "ORDER BY action.action_id LIMIT 1",
        .Args = Args,
        .Row = ReadyActionRow,
        .cardinality = .optional,
    });
}
const next_ready_action = NextReadyAction(" @index(action_operation_executable)", "", struct { slot_free: bool, mcp_open: bool, bash_open: bool });
/// The call the ready set picked, if it is still the one any runner can start now.
const ready_action_at = NextReadyAction("", "action.action_id=?4 AND ", struct { slot_free: bool, mcp_open: bool, bash_open: bool, action_id: u64 });
pub const next_ready_action_sql = next_ready_action.sql;

fn queueNextReady(a: anytype, capacity: Capacity, next: *next_ready_action.Result) void {
    const work = capacity.workInput();
    a.read(next_ready_action, .{ .slot_free = work.hasCredit(), .mcp_open = work.mcp_open, .bash_open = work.bash_open }, next);
}

/// Reads the oldest ready call: every Session's when `picks` is null, else only the one the ready set picked.
fn queueReadyCall(a: anytype, capacity: Capacity, picks: ?*const Picks, next: *next_ready_action.Result) void {
    const chosen = picks orelse return queueNextReady(a, capacity, next);
    const action_id = chosen.call orelse {
        next.* = null;
        return;
    };
    const work = capacity.workInput();
    a.read(ready_action_at, .{ .slot_free = work.hasCredit(), .mcp_open = work.mcp_open, .bash_open = work.bash_open, .action_id = action_id }, next);
}

/// What the ready set picked for the action lanes: the oldest ready call among the open lanes and the oldest
/// declined approval, by action id, each read again before it is used.
pub const Picks = struct {
    call: ?u64,
    declined: ?u64,

    /// Which picks' reads found nothing: the set held work a commit that did not touch its Session ended.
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

/// A Message that arrived after an approval was asked declines it; the Host records that decline, which is not a tool call.
/// The Session's oldest approval that a later Message declines.
pub fn readyDeclineSql(comptime session: []const u8) []const u8 {
    return "(SELECT min(action.action_id) FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN turn active ON active.turn_id=operation.turn_id WHERE action.session_ref=" ++ session ++ " AND " ++ declined_sql ++ ")";
}

const declined_sql = "action.authorized=0 AND action.resolution_code IS NULL AND action.approval_position IS NOT NULL " ++
    "AND ((active.outcome_code IS NULL AND active.operation_id=operation.operation_id) OR action.background_position IS NOT NULL) AND NOT " ++ rules.render(actionStopped("action", "operation")) ++ " " ++
    "AND " ++ rules.render(messageDeclinesApproval("action", null));

fn MessageDeclinedAction(comptime scope: []const u8, comptime Args: type) type {
    return rsql.Read(.{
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
/// The declined approval the ready set picked, if a later Message still declines it.
const declined_action_at = MessageDeclinedAction("action.action_id=?1 AND ", struct { action_id: u64 });

pub const CoreTool = tool_defs.CoreTool;

pub const CoreActionInput = struct {
    binding: ActionAttemptBinding,
    tool: CoreTool,
    session: Bounded(session_id.max_reference_bytes),
    arguments: ContentReference,
};

pub const OwedStop = struct {
    session: Bounded(session_id.bytes),
    key: Bounded(idempotency_key.max_bytes),
};

pub const OwedEnding = struct {
    turn_id: u64,
    child: Bounded(session_id.bytes),
    parent: Bounded(session_id.bytes),
    ending: turn_ending.TurnEnding,
    answer: ?ContentReference,
    quiet: bool,
};

pub const CoreWork = union(enum) {
    stop: OwedStop,
    ending: OwedEnding,
    forward: u64,
    auto_deny: struct { action_id: u64, session: Bounded(session_id.max_reference_bytes) },
    action: CoreActionInput,
    mcp: ReadyAction,
    read_image: ReadyAction,
    github_pr_watch: ReadyAction,
    timer: ReadyAction,
    /// A ready call whose arguments a database team deleted (#2371): it never runs, and its result says so.
    unavailable_arguments: ReadyAction,
};

/// The result of a call refused because its arguments are gone: the model sees `{}` as the call's
/// arguments and this as its result, so it never reads a result of arguments it did not write.
pub const unavailable_arguments_text = "Failed, not run: this call's arguments are no longer in the Store.";

pub const ending_stop_sql = "EXISTS(SELECT 1 FROM command st WHERE st.selected_turn_id=e.source_id) AS stopped," ++
    "(e.suppress_message=1 OR EXISTS(SELECT 1 FROM command st WHERE st.selected_turn_id=e.source_id AND st.parent_caused=1)) AS quiet";

const owed_ending = rsql.Read(.{
    .sql = "SELECT e.source_id AS turn_id,t.session_ref,e.target_ref AS parent,t.outcome_code,t.outcome_content_id,c.byte_length,c.digest," ++ ending_stop_sql ++ " " ++
        "FROM session_link e @index(session_link_message) JOIN turn t ON t.turn_id=e.source_id JOIN session child ON child.session_ref=t.session_ref " ++
        content_domain.Field.join("c", "t.outcome_content_id") ++
        "WHERE e.message_delivered=0 AND " ++ session_link.forwardPresent("e") ++ " ORDER BY e.source_id LIMIT 1",
    .Args = struct {},
    .Row = struct {
        turn_id: rsql.Positive,
        session_ref: Bounded(session_id.bytes),
        parent: Bounded(session_id.bytes),
        outcome_code: Bounded(outcome_code.max_bytes),
        outcome_content_id: ?rsql.Positive,
        byte_length: ?u64,
        digest: ?[32]u8,
        stopped: bool,
        quiet: bool,
    },
    .cardinality = .optional,
});

const owed_stop = rsql.Read(.{
    .sql = "SELECT child_ref,target_ref AS cause_ref,cause_position FROM session_link owed WHERE settled=0 AND " ++ session_link.owedStopPresent("owed") ++ " ORDER BY child_ref LIMIT 1",
    .Args = struct {},
    .Row = struct { child_ref: Bounded(session_id.bytes), cause_ref: Bounded(session_id.bytes), cause_position: u64 },
    .cardinality = .optional,
});

pub fn owedStopKey(buffer: []u8, child: []const u8, cause: []const u8, position: u64) ![]const u8 {
    return std.fmt.bufPrint(buffer, "rui.core/stop/{s}/{s}/{d}", .{ child, cause, position });
}

/// The core lane's work, oldest first: owed stops, endings and forwards, a Message's decline, then the oldest ready call.
pub const CoreSelection = struct {
    links: WorkProbe = .{},
    declined: message_declined_action.Result = undefined,
    ready: next_ready_action.Result = undefined,

    /// Reads every Session's work when `picks` is null, else the links and only what the ready set picked.
    pub fn queue(selection: *CoreSelection, a: anytype, capacity: Capacity, picks: ?*const Picks) void {
        selection.links.queue(a);
        if (picks) |chosen| {
            if (chosen.declined) |action_id| a.read(declined_action_at, .{ .action_id = action_id }, &selection.declined) else selection.declined = null;
        } else a.read(message_declined_action, .{}, &selection.declined);
        queueReadyCall(a, capacity, picks, &selection.ready);
    }
};

/// Work whose writers touch other Sessions than the one it waits in (an owed stop, a child's ending, a forward),
/// which the ready set does not hold, so the survey reads it.
pub const WorkProbe = struct {
    stop: owed_stop.Result = undefined,
    ending: owed_ending.Result = undefined,
    forward: forward_domain.next.Result = undefined,

    pub fn queue(probe: *WorkProbe, a: anytype) void {
        a.read(owed_stop, .{}, &probe.stop);
        a.read(owed_ending, .{}, &probe.ending);
        a.read(forward_domain.next, .{}, &probe.forward);
    }

    pub fn linked(probe: *const WorkProbe) bool {
        return probe.stop != null or probe.ending != null or probe.forward != null;
    }
};

fn readyAction(found: *const @typeInfo(next_ready_action.Result).optional.child) ReadyAction {
    return .{ .action_id = found.action_id.get(), .runner = found.runner, .background = found.background, .server = if (found.runner == .mcp) found.server else .{} };
}

/// The work the core lane takes next: owed stops, endings and forwards first, then a Message's decline, then the
/// oldest ready call when its runner is not Bash; a Bash call is the Bash lane's. A ready call whose arguments are
/// gone is the core lane's whatever its runner.
pub fn nextCoreWork(a: anytype, capacity: Capacity, picks: ?*const Picks, missed: *Picks.Miss) !?CoreWork {
    var selection: CoreSelection = .{};
    selection.queue(a, capacity, picks);
    try a.run();
    if (picks) |chosen| if (!selection.links.linked()) {
        missed.* = chosen.missed(selection.ready, selection.declined);
        if (missed.any()) return null;
    };
    if (selection.links.stop) |owed| {
        var work: OwedStop = .{ .session = owed.child_ref, .key = .{} };
        var buffer: [idempotency_key.max_bytes]u8 = undefined;
        try work.key.set(try owedStopKey(&buffer, owed.child_ref.slice(), owed.cause_ref.slice(), owed.cause_position));
        return .{ .stop = work };
    }
    if (selection.links.ending) |owed| {
        const outcome = try turn_domain.TurnOutcome.decode(owed.outcome_code.slice(), if (owed.outcome_content_id) |id| @intCast(id.get()) else null);
        return .{ .ending = .{
            .turn_id = owed.turn_id.get(),
            .child = owed.session_ref,
            .parent = owed.parent,
            .ending = outcome.ending(owed.stopped),
            .answer = switch (try outcome.answer(owed.byte_length, owed.digest)) {
                .present => |found| .{ .length = found.length, .digest = found.digest },
                .none, .unavailable => null,
            },
            .quiet = owed.quiet,
        } };
    }
    if (selection.links.forward) |owed| return .{ .forward = owed.link_id.get() };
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
                .binding = .{ .turn_id = found.turn_id.get(), .parent_operation_id = found.parent_operation_id.get(), .action_id = found.action_id.get() },
                .tool = tool_defs.coreTool(found.name.slice()) orelse return error.CorruptStore,
                .session = try .from(&found.session.ref),
                // The same read found the arguments present, so a missing row now is damage, not a deletion (#2371).
                .arguments = actionContent(a, &found.session.ref, found.action_id.get(), .arguments) catch |err| return if (err == error.ContentNotFound) error.CorruptStore else err,
            },
        },
        .provider, .app, .imported => error.CorruptStore,
    };
}

pub const attempt_action = rsql.Write(.{
    .sql = "UPDATE action_operation SET " ++ action_attempted_sql ++ ",attempt_at=@now,attempt_timeout_ms=?2,sender_handle=?3 " ++
        "WHERE action_id=?1 AND session_ref=@session(?4) AND authorized=1 AND resolution_code IS NULL AND attempt_ordinal=0",
    .Args = struct { action_id: u64, timeout_ms: u64, sender_handle: []const u8, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.ActionSelectionChanged } },
});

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
        bash: struct { workspace: Bounded(workspace_path.max_bytes) },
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
            /// The tool's input schema; null when a database team deleted it (#2371), and the call carries
            /// `tool_record.unavailable(.mcp, .input_schema)`, the stand-in the offer showed.
            input_schema: ?ContentReference,
            /// The Session's app metadata at the calling Operation's settings revision (#1654); null when none is set
            /// or a database team deleted its content.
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
    // A field a database team deleted (#2371) has no content to read.
    const reference = (try reads_domain.proposal(a, session_ref, position)).fields[@backingInt(field)] orelse return error.ContentNotFound;
    return .{ .length = reference.length, .digest = reference.digest };
}

/// Takes the oldest ready call when it is a Bash call, as the Bash lane does.
pub const AdmitNextAttempt = struct {
    pub const rounds = transition.rounds(.{ .candidate = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = null;
    pub const Input = struct { io: std.Io, timeout_ms: u64, capacity: Capacity };
    pub const Result = ?ActionAttemptAdmission;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{ActionSelectionChanged};
    pub const Declined = error{};

    input: Input,
    next: next_ready_action.Result = undefined,
    sender_handle: [32]u8 = undefined,

    pub fn step(t: *AdmitNextAttempt, r: *transition.Round(AdmitNextAttempt), ran: ?rounds.At) !transition.Next(AdmitNextAttempt) {
        if (ran == null) {
            queueNextReady(r, t.input.capacity, &t.next);
            return .{ .round = .candidate };
        }
        if (t.next != null and (t.next.?.runner != .bash or t.next.?.arguments_gone)) t.next = null;
        const found = t.next orelse return .{ .done = null };
        var random: [16]u8 = undefined;
        try std.Io.randomSecure(t.input.io, &random);
        t.sender_handle = std.fmt.bytesToHex(random, .lower);
        r.write(attempt_action, .{
            .action_id = found.action_id.get(),
            .timeout_ms = if (found.bash_timeout_override_ms) |override| override.get() else t.input.timeout_ms,
            .sender_handle = &t.sender_handle,
            .session = found.session,
        });
        if (r.faults().attempt_before_commit) return error.InjectedAttemptCommitFailure;
        return .commit;
    }

    pub fn committed(t: *const AdmitNextAttempt) Result {
        const found = t.next.?;
        return .{ .permit = .{ .binding = .{
            .turn_id = found.turn_id.get(),
            .parent_operation_id = found.parent_operation_id.get(),
            .action_id = found.action_id.get(),
        } } };
    }
};

fn localInput(comptime runner: tool_defs.Runner) type {
    return rsql.Read(.{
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

pub fn readBashExecutionInput(a: anytype, binding: ActionAttemptBinding, out: *ActionExecutionInput) !void {
    return readLocalExecutionInput(a, .bash, binding, out);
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
    // Selection refuses a call whose arguments a database team deleted before its attempt (#2371); a row
    // deleted after the attempt committed is not yet settled for a running call, and still fences.
    const reference = proposal.fields[@backingInt(tool_proposal.Field.arguments)] orelse return error.CorruptStore;
    out.arguments = .{ .length = reference.length, .digest = reference.digest };
    out.timeout_ms = row.timeout_ms.get();
}

pub const core_facts = rsql.Read(.{
    .sql = "SELECT s.session_ref,s.workspace_key,s.next_position,s.head,action.background_position IS NOT NULL AS background," ++
        rules.render(actionStopped("action", "operation")) ++ " AS stopped," ++ coreCaseSql(4) ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN session s ON s.session_ref=action.session_ref " ++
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

/// `background` says the Action's result was already published by moving it to the background.
pub fn queueResolution(a: anytype, binding: ActionAttemptBinding, session: rsql.SessionHead, code: ActionResolutionCode, content_id: u64, shown: Shown, background: bool) !void {
    const outcome: ?ShownOutcome = switch (shown) {
        .call_line => null,
        .outcome => |value| value,
    };
    a.write(resolve_unattempted_action, .{
        .action_id = binding.action_id,
        .code = code,
        .content_id = content_id,
        .position = try (try a.positions(session)).take(1),
        .parent_operation_id = binding.parent_operation_id,
        .session = session,
        .outcome_text = if (outcome) |value| value.words else null,
        .outcome_link_at = if (outcome) |value| value.words.len else null,
        .outcome_link_session = if (outcome) |value| value.session else null,
        .outcome_completion = if (outcome) |value| @backingInt(value.completion) else null,
    });
    if (!background) (try a.positions(session)).event(.{ .call_answered = .{ .operation = binding.parent_operation_id } });
    try turn_domain.queueContinuation(a, binding.turn_id, session);
}

const attempt_session = rsql.Read(.{
    .sql = "SELECT s.session_ref,s.workspace_key,s.next_position,s.head FROM action_operation action JOIN session s ON s.session_ref=action.session_ref " ++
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

const dispatch_facts = rsql.Read(.{
    .sql = "SELECT operation.turn_id,action.session_ref AS session,coalesce((SELECT max(m.admission_id) FROM admission m WHERE m.session_ref=action.session_ref),0) AS message_cutoff," ++ rules.render(actionStopped("action", "operation")) ++ " AS stopped " ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "WHERE action.action_id=?1 AND action.parent_operation_id=?2 AND action." ++ action_attempted_sql ++ " AND action.resolution_code IS NULL",
    .Args = struct { action_id: u64, parent_operation_id: u64 },
    .Row = struct { turn_id: rsql.Positive, session: Bounded(change_ring.id_bytes), message_cutoff: u64, stopped: bool },
    .cardinality = .optional,
});

pub fn validateActionDispatch(a: anytype, binding: ActionAttemptBinding) !attempt.MessageCutoff {
    var facts: dispatch_facts.Result = undefined;
    a.read(dispatch_facts, .{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id }, &facts);
    try a.run();
    const found = facts orelse return error.StaleActionAttemptBinding;
    if (found.turn_id.get() != binding.turn_id) return error.StaleActionAttemptBinding;
    if (found.stopped) return error.SupersededByControl;
    if (found.session.len != change_ring.id_bytes) return error.CorruptStore;
    return .{ .cutoff = found.message_cutoff, .session = found.session.bytes };
}

const message_after_launch = rsql.Read(.{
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
    .sql = "SELECT s.session_ref,s.workspace_key,s.next_position,s.head,operation.turn_id,action.background_position IS NOT NULL AS background," ++
        attemptRunnerSql() ++ " AS runner," ++
        rules.render(actionStopped("action", "operation")) ++ " AS stopped," ++ rules.render(directStop("action")) ++ " AS direct_stop,action.sender_handle " ++
        "FROM action_operation action JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "JOIN session s ON s.session_ref=action.session_ref " ++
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
    pub const rounds = transition.rounds(.{ .facts = .{.always}, .content = .{.always}, .parts = .{.paged}, .capture = .{.paged} });
    pub const round_budget = 3;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .facts;
    /// `captures` holds the AGENTS.md files the call reached; they commit with its result or not at all.
    /// `claimant` is set when an app answers a call it claimed: the answer counts only while the claim is still its own.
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
            return .{ .round = .facts };
        };
        const found = if (t.facts) |*row| row else return error.StaleActionAttemptBinding;
        switch (at) {
            .facts => {
                if (found.turn_id.get() != binding.turn_id) return error.StaleActionAttemptBinding;
                // An app call settles only by its claimant's answer, and only an app call has a claimant.
                if (found.runner == .app) {
                    const claimant = t.input.claimant orelse return error.StaleActionAttemptBinding;
                    const held = found.sender_handle orelse return error.StaleActionAttemptBinding;
                    if (!std.mem.eql(u8, held.slice(), claimant)) return error.StaleActionAttemptBinding;
                } else if (t.input.claimant != null) return error.StaleActionAttemptBinding;
                const stopped = found.direct_stop or (found.stopped and found.runner != tool_defs.Runner.mcp);
                t.code = if (stopped) .cancelled else t.input.code;
                if (stopped) {
                    t.kept = false;
                    const text = if (found.runner) |runner| (if (found.direct_stop) "Action was stopped." else runner.stoppedText(t.input.code, t.input.result)) else "Action was stopped.";
                    t.input.saving.* = try .init(.{ .text = .{ .slice = text } });
                }
                if (try t.input.saving.step(r, t.input.io, r.faults()) != .round) return error.ContentChanged;
                if (found.stopped) r.read(turn_domain.stopped_turn, .{ .turn_id = binding.turn_id, .resolving_action_id = binding.action_id }, &t.completion);
                return .{ .round = .content };
            },
            .content, .parts => {
                if (r.faults().content_import) return error.InjectedContentImportFailure;
                const content_id = switch (try t.input.saving.step(r, t.input.io, r.faults())) {
                    .round => return .{ .round = .parts },
                    .saved => |saved| saved.content_id,
                };
                const positions = try r.positions(found.session);
                r.write(resolve_action, .{
                    .action_id = binding.action_id,
                    .code = t.code,
                    .content_id = content_id,
                    .position = try positions.take(1),
                    .parent_operation_id = binding.parent_operation_id,
                    .session = found.session,
                });
                if (!found.background) positions.event(.{ .call_answered = .{ .operation = binding.parent_operation_id } });
                try t.final_input.admit(r, &found.session, binding.action_id, content_id, .{ .background = found.background, .stopped = found.stopped });
                try turn_domain.queueStopCompletion(r, t.completion, binding.turn_id);
                try turn_domain.queueContinuation(r, binding.turn_id, found.session);
                t.input.captures.begin(&found.session);
            },
            .capture => try t.input.captures.save(r, r.faults()),
        }
        if (t.input.captures.lookupNext(r)) return .{ .round = .capture };
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    pub fn committed(t: *const SettleAttempt) Result {
        return .{ .outcome = if (t.facts.?.stopped) .session_stop else .effect, .kept = t.kept };
    }
};

/// Every attempted call no runner holds, after a Host start. App calls this Host instance's lines
/// claimed (handles in `live`) are still held by their apps. Opening the Store clears every handle, so an
/// earlier instance's claim has none: `IS NOT NULL` keeps the exclusion from going unknown, which would skip it.
const uncertain_actions = rsql.Read(.{
    .sql = "SELECT action.action_id,action.sender_handle FROM action_operation action @index(action_operation_unresolved_attempt) " ++
        "JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "WHERE action.resolution_code IS NULL AND action." ++ action_attempted_sql ++
        " AND NOT (action.sender_handle IS NOT NULL AND action.sender_handle>=?1 AND action.sender_handle<?2 AND " ++ builtinCallSql(.app) ++ ")" ++
        " AND action.task_handed_at IS NULL ORDER BY action.action_id",
    .Args = struct { live_low: []const u8, live_high: []const u8 },
    .Row = HeldRow,
    .cardinality = .each,
});

/// One held call and its sender, so a sweep of closed lines can tell which line holds it.
const HeldRow = struct { action_id: rsql.Positive, sender_handle: ?Bounded(app_call.handle_bytes) };

/// The app calls a Host instance's claimant lines hold. A sweep rescans them from the start each
/// pass: they number at most the open and just-closed lines' calls in flight.
const line_claims = rsql.Read(.{
    .sql = "SELECT action.action_id,action.sender_handle FROM action_operation action " ++
        "JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "WHERE action.sender_handle>=?1 AND action.sender_handle<?2 AND action.resolution_code IS NULL AND action." ++ action_attempted_sql ++
        " AND " ++ builtinCallSql(.app) ++ " ORDER BY action.action_id",
    .Args = struct { low: []const u8, high: []const u8 },
    .Row = HeldRow,
    .cardinality = .each,
});

/// `restarts_left` is an app call's (`app_call.cutOff`); null for any other runner.
pub const held_facts = rsql.Read(.{
    .sql = "SELECT s.session_ref,s.workspace_key,s.next_position,s.head,action.parent_operation_id,operation.turn_id,action.background_position IS NOT NULL AS background," ++ attemptRunnerSql() ++ " AS runner," ++ rules.render(actionStopped("action", "operation")) ++ " AS stopped," ++ rules.render(directStop("action")) ++ " AS direct_stop,action.app_restarts_left AS restarts_left FROM action_operation action " ++
        "JOIN model_call operation ON operation.operation_id=action.parent_operation_id JOIN session s ON s.session_ref=action.session_ref " ++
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
        inline .bash, .mcp, .read_image, .github_pr_watch, .timer => |kind| comptime blk: {
            @setEvalBranchQuota(1_000_000);
            break :blk .ofBytes(kind.indeterminateText(), false);
        },
        .app => comptime blk: {
            @setEvalBranchQuota(1_000_000);
            break :blk .ofBytes(tool_defs.Runner.app.indeterminateText(), false);
        },
        .imported => error.CorruptStore,
        .core, .provider => unreachable,
    };
}

/// NULL when no offered tool carries the call's name, as when its name content was deleted.
fn attemptRunnerSql() []const u8 {
    return "(" ++ offeredCallSelectSql("action", "operation", tool_defs.sql.runnerOf("tool.owner", "tool.name")) ++ ")";
}

pub const stopped_text = "Action was stopped.";

/// Resolves an attempted call that no runner will settle: its Host restarted, its claimant line
/// closed, or its claimed wait passed. A stopped call resolves `cancelled`, any other `otherwise`.
/// `found` comes from `held_facts`, and `completion` from `turn_domain.stopped_turn`, in earlier rounds.
pub fn endHeld(r: anytype, final_input: *sourced_input.Final, action_id: u64, found: *const held_facts.Row, completion: turn_domain.stopped_turn.Result, content_id: u64, otherwise: ActionResolutionCode) !void {
    const turn_id = found.turn_id.get();
    const positions = try r.positions(found.session);
    r.write(resolve_uncertain, .{ .action_id = action_id, .content_id = content_id, .position = try positions.take(1), .session = found.session, .code = if (found.direct_stop) .cancelled else otherwise });
    if (!found.background) positions.event(.{ .call_answered = .{ .operation = found.parent_operation_id.get() } });
    try final_input.admit(r, &found.session, action_id, content_id, .{ .background = found.background, .stopped = found.stopped });
    try turn_domain.queueStopCompletion(r, completion, turn_id);
    try turn_domain.queueContinuation(r, turn_id, found.session);
}

const UncertainChoice = struct {
    active: ActiveOperationFilter,
    /// Skips the claims of lines still open.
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
    /// Which held calls have lost their runner: after a start, every attempted call except the app
    /// claims this Host instance's lines hold; after its lines close, the claims of every one of its
    /// lines no longer open. An app call among them ends as `app_call.cutOff` says.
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
                // A stopped call is never offered again, so a stop still wins.
                t.cut = if (found.direct_stop or found.stopped or found.runner != .app) .indeterminate else app_call.cutOff(r, action_id, found.session, found.restarts_left);
                if (t.cut == .offer_again) {
                    r.write(offer_again, .{ .action_id = action_id, .session = found.session });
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
                try endHeld(r, &t.final_input, action_id, found, t.completion, content_id, if (t.cut == .restart_limit) .failed else .indeterminate);
                return .commit;
            },
        }
    }

    pub fn committed(_: *const RecoverUncertain) Result {
        return true;
    }
};

const ready_facts_sql = "SELECT action.action_id,action.parent_operation_id,operation.turn_id,s.session_ref,s.workspace_key,s.next_position,s.head,action.background_position IS NOT NULL AS background,";
const ready_facts_from_sql = "FROM action_operation action @index(action_operation_executable) JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
    "JOIN turn active ON active.turn_id=operation.turn_id JOIN session s ON s.session_ref=action.session_ref ";
const ReadyFacts = struct { action_id: rsql.Positive, parent_operation_id: rsql.Positive, turn_id: rsql.Positive, session: rsql.SessionHead, background: bool, timeout_override_ms: ?rsql.Positive };

/// What taking a call `runner` runs re-reads by id: the call is still ready and still that runner's.
fn readyFacts(comptime runner: tool_defs.Runner) type {
    return rsql.Read(.{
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

/// The oldest ready call when `runner` runs it; null when there is none or another runner's call comes first.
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
        try queueResolution(r, .{ .action_id = t.input.selected.action_id, .parent_operation_id = found.parent_operation_id.get(), .turn_id = found.turn_id.get() }, found.session, t.input.code, content_id, .call_line, found.background);
        try t.final_input.admit(r, &found.session, t.input.selected.action_id, content_id, .{ .background = found.background, .stopped = false });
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
        r.write(attempt_action, .{ .action_id = t.input.selected.action_id, .sender_handle = &t.sender, .session = found.session, .timeout_ms = if (found.timeout_override_ms) |value| value.get() else t.input.timeout_ms });
        if (r.faults().attempt_before_commit) return error.InjectedAttemptCommitFailure;
        return .commit;
    }

    pub fn committed(t: *const AdmitSelected) Result {
        const found = t.facts orelse return null;
        return .{ .permit = .{ .binding = .{ .action_id = t.input.selected.action_id, .parent_operation_id = found.parent_operation_id.get(), .turn_id = found.turn_id.get() } } };
    }
};
const mcp_input = rsql.Read(.{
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
    const name_bytes = "CASE WHEN name.content_id IS NOT NULL THEN coalesce((SELECT bytes FROM content_chunk WHERE content_chunk.content_id=name.content_id AND content_chunk.chunk_index=0),X'') END";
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
    // Selection refuses a call whose arguments a database team deleted before its attempt (#2371); a row
    // deleted after the attempt committed is not yet settled for a running call, and still fences.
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
