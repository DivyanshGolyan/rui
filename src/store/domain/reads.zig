const transition = @import("../transition.zig");
const connection = @import("../../connection.zig");
const std = @import("std");
const agents_md_domain = @import("agents_md.zig");
const tool_fulfillment = @import("tool_fulfillment.zig");
const command_reply = @import("../../command_reply.zig");
const word_search = @import("../../word_search.zig");
const packed_parts = @import("../../packed_parts.zig");
const pages = @import("../../os/pages.zig");
const activity_facts = @import("../../activity_facts.zig");
const activity_window = @import("../../activity_window.zig");
const SourceKind = @import("../../source_kind.zig").SourceKind;
const content_value = @import("../../content_value.zig");
const conversation_read = @import("../../conversation_read.zig");
const activity_read = @import("../../activity_read.zig");
const session_settings = @import("../../session_settings.zig");
const tool_proposal = @import("../../tool_proposal.zig");
const workspace_path = @import("../../workspace_path.zig");
const outcome_code = @import("../../outcome_code.zig");
const content_string = @import("../../content_string.zig");
const action_domain = @import("action.zig");
const rules = @import("../rules/rule.zig");
const tool_presentation = @import("../../tool_presentation.zig");
const saved_label = @import("../../saved_label.zig");
const tool_line = @import("../../tool_line.zig");
const tool_record = @import("../../tool_record.zig");
const hosted_action = @import("../../hosted_action.zig");
const idempotency_key = @import("../../idempotency_key.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const provider_name = @import("../../provider_name.zig");
const session_archive = @import("../../session_archive.zig");
const session_id = @import("../../session_id.zig");
const session_work = @import("../../session_work.zig");
const codec_abi = @import("../../codec_abi.zig");
const output_format = @import("../../output_format.zig");
const model_capability = @import("../../model_capability.zig");
const codecs = @import("../../codecs.zig");
const model_evidence = @import("../../model_evidence.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const configuration_domain = @import("configuration.zig");
const content_domain = @import("content.zig");
const content_parts = @import("content_parts.zig");
const compaction_writer = @import("compaction_writer.zig");
const sourced_input = @import("sourced_input.zig");
const skills_domain = @import("skills.zig");
const skill_reference = @import("../../skill_reference.zig");
const report_domain = @import("report.zig");
const store_schema = @import("../schema.zig");
const rsql = @import("../rsql.zig");
const store_access = @import("../access.zig");
const turn_domain = @import("turn.zig");
const AttemptBinding = store_core.AttemptBinding;
const ContentLocation = content_domain.ContentLocation;
const ContentReference = content_domain.ContentReference;
const CurrentConfiguration = configuration_domain.CurrentConfiguration;
const TurnOutcome = turn_domain.TurnOutcome;
const failure_report = @import("../../failure_report.zig");
const accepted_resolutions = store_schema.accepted_resolutions;
const content_metadata = content_domain.content_metadata;

pub const ReadAccess = store_access.Access(.read, error{});
pub const EdgeReadAccess = store_access.EdgeAccess(.read, error{});

const SessionText = Bounded(session_id.max_reference_bytes);

fn Collected(comptime Row: type, comptime max: usize) type {
    return struct {
        decoded: Row = undefined,
        items: [max]Row = undefined,
        len: usize = 0,

        pub fn visit(rows: *@This(), row: *const Row) bool {
            rows.items[rows.len] = row.*;
            rows.len += 1;
            return rows.len < max;
        }

        fn slice(rows: *const @This()) []const Row {
            return rows.items[0..rows.len];
        }
    };
}

pub fn First(comptime Row: type) type {
    return struct {
        row: ?Row = null,

        pub fn visit(first: *@This(), row: *const Row) bool {
            first.row = row.*;
            return false;
        }
    };
}

pub const RowCount = struct {
    rows: u8 = 0,
    failure: ?error{CorruptStore} = null,

    pub fn found(count: RowCount) error{CorruptStore}!bool {
        if (count.failure) |err| return err;
        return count.rows != 0;
    }
};

pub fn readRow(a: anytype, comptime S: type, args: S.Args, visitor: anytype) void {
    visitor.count = .{};
    a.readEach(S, args, if (S.single_row) 1 else 2, visitor);
}

pub fn readFirst(a: anytype, comptime S: type, args: S.Args, visitor: anytype) void {
    visitor.count = .{};
    a.readEach(S, args, 1, visitor);
}

pub fn visitRow(visitor: anytype, row: anytype) bool {
    return countRow(&visitor.count, visitor, row);
}

pub fn countRow(count: *RowCount, visitor: anytype, row: anytype) bool {
    count.rows += 1;
    if (count.rows > 1) {
        count.failure = error.CorruptStore;
        return false;
    }
    visitor.keep(row) catch |err| {
        count.failure = err;
        return false;
    };
    return true;
}

pub const read_failures = .{
    .{ missing_assistant_entry, error.ConversationReadFailed },
    .{ activity_forward, error.ActivityReadFailed },
    .{ activity_backward, error.ActivityReadFailed },
    .{ public_entry, error.ConversationReadFailed },
    .{ activity_entry, error.ActivityReadFailed },
    .{ public_tool_result, error.PublicContentReadFailed },
    .{ published_results, error.PublicContentReadFailed },
    .{ hosted_call, error.ActivityReadFailed },
    .{ hosted_targets, error.ActivityReadFailed },
    .{ activity_item, error.ActivityReadFailed },
    .{ answer_entry, error.ActivityReadFailed },
    .{ approval_request, error.ActivityReadFailed },
    .{ session_change, error.ActivityReadFailed },
    .{ compaction_row, error.ActivityReadFailed },
    .{ model_call_row, error.ActivityReadFailed },
    .{ reasoning_forward, error.ActivityReadFailed },
    .{ reasoning_backward, error.ActivityReadFailed },
    .{ parts_forward, error.ActivityReadFailed },
    .{ parts_backward, error.ActivityReadFailed },
    .{ reasoning_metadata, error.ActivityReadFailed },
    .{ peer_label, error.SessionReadFailed },
    .{ proposal_row, error.StatementFailed },
    .{ call_activity, error.CallReadFailed },
    .{ call_outcomes, error.CallReadFailed },
    .{ operation_outcome, error.CallReadFailed },
    .{ queued, error.ActivityReadFailed },
    .{ ending_details, error.ActivityReadFailed },
    .{ action_details, error.ActivityReadFailed },
} ++ report_domain.work_failures;

fn runRows(a: anytype) !void {
    return store_access.runNamed(a, read_failures, error.CorruptStore);
}

fn toolGroupCompletesAtLast(comptime operation: []const u8, comptime position: []const u8) []const u8 {
    return "(SELECT 1 FROM model_call op WHERE op.operation_id=" ++ operation ++ " AND op.session_ref=?1 AND " ++
        store_schema.resolutionIs("op.resolution_code", .tool_proposals) ++ ")=1 " ++
        "AND " ++ callsWrittenSql(operation, "?1") ++ " " ++
        "AND (SELECT 1 FROM model_output_item c @index(model_output_compaction_anchor) LEFT JOIN action_operation a ON a.parent_operation_id=c.operation_id AND a.call_ordinal=c.call_ordinal " ++
        "WHERE c.operation_id=" ++ operation ++ " AND c.item_kind=3 AND (" ++ rules.render(tool_fulfillment.position("c", "a")) ++ " IS NULL " ++
        "OR " ++ rules.render(tool_fulfillment.content("c", "a")) ++ " IS NULL OR " ++ rules.render(tool_fulfillment.position("c", "a")) ++ ">" ++ position ++ ") LIMIT 1) IS NULL";
}

const ActivityRange = fn (comptime []const u8, comptime ?[]const u8) []const u8;

fn activityToolSources(comptime range: ActivityRange, comptime kinds: []const u8, comptime order: []const u8) []const u8 {
    const enabled = kindOn(kinds, 5);
    return "completed_groups AS (SELECT last.acceptance_position AS position,last.operation_id FROM model_output_item last @index(model_output_call_acceptance) " ++
        "WHERE last.session_ref=?1 AND last.call_ordinal IS NOT NULL AND " ++ enabled ++ " AND " ++ range("last.acceptance_position", null) ++ " AND " ++ toolGroupCompletesAtLast("last.operation_id", "last.acceptance_position") ++
        " UNION ALL SELECT last.acceptance_position,last.parent_operation_id FROM action_operation last @index(action_operation_acceptance) " ++
        "WHERE last.session_ref=?1 AND last.background_position IS NULL AND " ++ enabled ++ " AND " ++ range("last.acceptance_position", null) ++ " AND " ++ toolGroupCompletesAtLast("last.parent_operation_id", "last.acceptance_position") ++
        " UNION ALL SELECT last.background_position,last.parent_operation_id FROM action_operation last @index(action_operation_background) " ++
        "WHERE last.session_ref=?1 AND last.background_position IS NOT NULL AND " ++ enabled ++ " AND " ++ range("last.background_position", null) ++ " AND " ++ toolGroupCompletesAtLast("last.parent_operation_id", "last.background_position") ++
        "), tool_completions AS (SELECT g.position,tool_call.call_ordinal+1 AS ordinal,5 AS kind FROM completed_groups g " ++
        "LEFT JOIN model_output_item tool_call @index(model_output_compaction_anchor) ON tool_call.operation_id=g.operation_id " ++
        "WHERE @same(tool_call.item_kind,3) AND " ++ range("g.position", "tool_call.call_ordinal+1") ++ order ++ ")";
}

fn visibleEntrySql(comptime entry: []const u8) []const u8 {
    return "NOT EXISTS(SELECT 1 FROM admission hidden WHERE hidden.admission_id=" ++ entry ++ ".source_admission_id AND hidden.source_kind=4)";
}

fn activityVisibleInputs(comptime range: ActivityRange, comptime kinds: []const u8, comptime users: bool, comptime sources: []const u8) []const u8 {
    comptime var sql: []const u8 = "";
    inline for (sources, 0..) |source, index| {
        const kind = std.fmt.comptimePrint("{d}", .{source});
        if (index != 0) sql = sql ++ " UNION ALL ";
        if (users) {
            sql = sql ++ "SELECT e.session_position AS position,0 AS ordinal,2 AS kind,e.source_admission_id AS id FROM conversation_entry e @index(conversation_entry_activity_user) " ++
                "WHERE e.session_ref=?1 AND e.entry_kind=1 AND e.source_kind=" ++ kind ++ " AND (" ++ kinds ++ "/4)%2=1 AND " ++ range("e.session_position", "0");
        } else {
            sql = sql ++ "SELECT admission_position AS position,0 AS ordinal,CASE WHEN admitted_at>0 THEN " ++ (if (source == 1) "1" else "11") ++ " END AS kind,admission_id AS id FROM admission @index(admission_activity) " ++
                "WHERE session_ref=?1 AND source_kind=" ++ kind ++ " AND (" ++ kinds ++ (if (source == 1) "/2" else "/2048") ++ ")%2=1 AND " ++ range("admission_position", "0");
        }
    }
    return sql;
}

const input_kinds: []const u8 = &.{ 1, 2, 3, 5 };

fn activityValueInputs(comptime range: ActivityRange, comptime kinds: []const u8, comptime order: []const u8) []const u8 {
    return activityVisibleInputs(range, kinds, false, &.{4}) ++ " UNION ALL " ++ activityVisibleInputs(range, kinds, true, &.{4}) ++ order;
}

fn kindOn(comptime kinds: []const u8, comptime kind: u5) []const u8 {
    return std.fmt.comptimePrint("({s}/{d})%2=1", .{ kinds, @as(u64, 1) << kind });
}

fn activityDeliveredEntries(comptime range: ActivityRange, comptime kinds: []const u8, comptime order: []const u8) []const u8 {
    return "SELECT e.session_position AS position,0 AS ordinal,3 AS kind,e.source_admission_id AS id FROM conversation_entry e @index(conversation_entry_activity_assistant) " ++
        "WHERE e.session_ref=?1 AND e.entry_kind=3 AND " ++ kindOn(kinds, 3) ++ " AND " ++ range("e.session_position", "0") ++
        " UNION ALL SELECT e.session_position,0,CASE WHEN e.content_id IS NOT NULL THEN 16 END,NULL FROM conversation_entry e @index(conversation_entry_activity_assistant) " ++
        "WHERE e.session_ref=?1 AND e.entry_kind=2 AND " ++ kindOn(kinds, 16) ++ " AND " ++ range("e.session_position", "0") ++
        " UNION ALL SELECT e.session_position,0,CASE WHEN e.content_id IS NOT NULL THEN 17 END,NULL FROM conversation_entry e @index(conversation_entry_activity_assistant) " ++
        "WHERE e.session_ref=?1 AND e.entry_kind=4 AND " ++ kindOn(kinds, 17) ++ " AND " ++ range("e.session_position", "0") ++
        " UNION ALL SELECT e.session_position,0,CASE WHEN e.content_id IS NOT NULL THEN 18 END,NULL FROM conversation_entry e @index(conversation_entry_activity_assistant) " ++
        "WHERE e.session_ref=?1 AND e.entry_kind=5 AND " ++ kindOn(kinds, 18) ++ " AND " ++ range("e.session_position", "0") ++ order;
}

fn activitySettingChanges(comptime range: ActivityRange, comptime kinds: []const u8, comptime order: []const u8) []const u8 {
    const on = kindOn(kinds, 13);
    return "SELECT r.change_position AS position," ++ change_ordinal ++ " AS ordinal,13 AS kind,r.revision AS id FROM session_revision r @index(session_revision_change) " ++
        "JOIN revision_fields f ON (r.changed_fields/f.weight)%2=1 WHERE r.session_ref=?1 AND r.change_position IS NOT NULL AND " ++ on ++ " AND " ++ range("r.change_position", change_ordinal) ++
        " UNION ALL SELECT refused_position,0,CASE WHEN refused_at IS NOT NULL THEN 13 END,revision FROM session_revision @index(session_revision_refusal) WHERE session_ref=?1 AND refused_position IS NOT NULL AND " ++ on ++ " AND " ++ range("refused_position", "0") ++ order;
}

fn activitySources(comptime range: ActivityRange, comptime kinds: []const u8, comptime order: []const u8) [4][]const u8 {
    const on = struct {
        fn of(comptime kind: u5) []const u8 {
            return kindOn(kinds, kind);
        }
    }.of;
    return .{
        "SELECT position,ordinal,kind,id FROM visible_admissions UNION ALL SELECT position,ordinal,kind,id FROM visible_users" ++
            " UNION ALL SELECT position,ordinal,kind,id FROM delivered_entries" ++
            " UNION ALL SELECT session_position,0,CASE WHEN call_ordinal IS NOT NULL THEN 4 END,NULL FROM model_output_item @index(model_output_kind_history) " ++
            "WHERE session_ref=?1 AND item_kind=3 AND " ++ on(4) ++ " AND " ++ range("session_position", "0") ++ order,
        "SELECT position,ordinal,kind,NULL AS id FROM tool_completions UNION ALL SELECT position,ordinal,kind,id FROM visible_values" ++
            " UNION ALL SELECT outcome_position,0,6,turn_id FROM turn @index(turn_outcome_position) WHERE session_ref=?1 AND outcome_code IS NOT NULL AND " ++ on(6) ++ " AND " ++ range("outcome_position", "0") ++
            " UNION ALL SELECT stop_position,0,CASE WHEN stopped_at IS NOT NULL THEN 7 END,NULL FROM command @index(command_stop_position) WHERE session_ref=?1 AND " ++ on(7) ++ " AND " ++ range("stop_position", "0") ++ order,
        "SELECT session_position AS position,0 AS ordinal,CASE WHEN hosted_action IS NOT NULL THEN 10 END AS kind,NULL AS id FROM model_output_item @index(model_output_kind_history) " ++
            "WHERE session_ref=?1 AND item_kind=5 AND " ++ on(10) ++ " AND " ++ range("session_position", "0") ++
            " UNION ALL SELECT approval_position,1,CASE WHEN parent_operation_id>0 THEN 12 END,action_id FROM action_operation @index(action_operation_approval) " ++
            "WHERE session_ref=?1 AND approval_position IS NOT NULL AND " ++ on(12) ++ " AND " ++ range("approval_position", "1") ++
            " UNION ALL SELECT summary.session_position,0,14,o.operation_id FROM model_call o @index(model_call_compaction_bases) " ++
            "LEFT JOIN model_output_item summary @index(model_output_compaction_anchor) ON summary.operation_id=o.operation_id AND summary.item_kind=2 " ++
            "AND summary.session_ref=o.session_ref AND " ++ range("summary.session_position", "0") ++ " " ++
            "WHERE o.session_ref=?1 AND @in_index(o, model_call_compaction_bases) AND " ++ on(14) ++ " AND " ++ compaction_writer.hostWroteSql("o", null) ++
            " AND @same(summary.operation_id,o.operation_id)" ++ order,
        "SELECT position,ordinal,kind,id FROM setting_changes" ++
            " UNION ALL SELECT session_position,0,CASE WHEN attempt_ordinal>0 THEN 14 END,operation_id FROM model_output_item @index(model_output_kind_history) " ++
            "WHERE session_ref=?1 AND item_kind=4 AND " ++ on(14) ++ " AND " ++ range("session_position", "0") ++
            " UNION ALL SELECT position,0,CASE kind WHEN 'approval' THEN 12 ELSE 6 END,source_id FROM session_inbox @mysql_primary(target_ref) " ++
            "WHERE target_ref=?1 AND (kind='approval' AND " ++ on(12) ++ " OR kind='ending' AND " ++ on(6) ++ ") AND " ++ range("position", "0") ++
            " UNION ALL SELECT admission_position,0,15,operation_id FROM model_call @index(model_call_admission) " ++
            "WHERE session_ref=?1 AND resolution_code IS NOT NULL AND " ++ on(15) ++ " AND " ++ range("admission_position", "0") ++ order,
    };
}

const change_ordinal = "(SELECT count(*) FROM revision_fields lower WHERE lower.bit<f.bit AND (r.changed_fields/lower.weight)%2=1)";

const all_activity_kinds = std.fmt.comptimePrint("{d}", .{(@as(u64, 1) << 20) - 2});

fn activityKindCode(kind: activity_facts.Item.Kind) u5 {
    return switch (kind) {
        .admission => 1,
        .user => 2,
        .assistant => 3,
        .call => 4,
        .tool_result => 5,
        .turn_ended => 6,
        .stop => 7,
        .hosted_call => 10,
        .received => 11,
        .approval_requested => 12,
        .session_changed => 13,
        .compacted => 14,
        .model_call => 15,
        .instruction => 16,
        .skill => 17,
        .agents_md => 18,
        .reasoning => 19,
    };
}

fn activityKinds(kinds: activity_read.ActivityPage.Kinds) u64 {
    var bits: u64 = 0;
    var iterator = kinds.iterator();
    while (iterator.next()) |kind| bits |= @as(u64, 1) << activityKindCode(kind);
    return bits;
}

fn atActivityPosition(comptime position: []const u8, comptime ordinal: ?[]const u8) []const u8 {
    _ = ordinal;
    return position ++ "=?3";
}

const activity_item = blk: {
    const sources = activitySources(atActivityPosition, all_activity_kinds, "");
    break :blk rsql.Read(.{
        .loop_debt = true,
        .sql = std.fmt.comptimePrint("WITH RECURSIVE {s}, setting_changes AS ({s}), {s}, visible_admissions AS ({s}), visible_values AS ({s}), visible_users AS ({s}), delivered_entries AS ({s}), entries AS ({s}), completions AS ({s}), others AS ({s}), changes AS ({s}), " ++
            "activity AS (SELECT position,ordinal,kind,id FROM entries UNION ALL SELECT position,ordinal,kind,id FROM completions UNION ALL SELECT position,ordinal,kind,id FROM others " ++
            "UNION ALL SELECT position,ordinal,kind,id FROM changes) " ++
            "SELECT kind,id FROM activity WHERE position=?3 AND ordinal=?4 AND position<=?2", .{ session_settings.revision_fields_cte, activitySettingChanges(atActivityPosition, all_activity_kinds, ""), activityToolSources(atActivityPosition, all_activity_kinds, ""), activityVisibleInputs(atActivityPosition, all_activity_kinds, false, input_kinds), activityValueInputs(atActivityPosition, all_activity_kinds, ""), activityVisibleInputs(atActivityPosition, all_activity_kinds, true, input_kinds), activityDeliveredEntries(atActivityPosition, all_activity_kinds, ""), sources[0], sources[1], sources[2], sources[3] }),
        .Args = struct { session: []const u8, end: u64, position: u64, ordinal: u64 },
        .Row = struct { kind: u8, id: ?rsql.Positive },
        .cardinality = .optional,
        .compound = true,
    });
};

fn ActivityPage(comptime forward: bool) type {
    const Range = struct {
        fn after(comptime position: []const u8, comptime ordinal: ?[]const u8) []const u8 {
            const bounds = position ++ ">=?3 AND " ++ position ++ "<=?2";
            const field = ordinal orelse return bounds;
            return bounds ++ " AND (" ++ position ++ ">?3 OR " ++ field ++ ">?4)";
        }
        fn before(comptime position: []const u8, comptime ordinal: ?[]const u8) []const u8 {
            const bounds = position ++ ">=?5 AND " ++ position ++ "<=?2";
            const field = ordinal orelse return bounds;
            return bounds ++ " AND (" ++ position ++ "<?2 OR " ++ field ++ "<?3)";
        }
    };
    const order = if (forward) " ORDER BY 1,2 LIMIT 17" else " ORDER BY 1 DESC,2 DESC LIMIT 17";
    const sources = activitySources(if (forward) Range.after else Range.before, if (forward) "?5" else "?4", order);
    return rsql.Read(.{
        .loop_debt = true,
        .sql = std.fmt.comptimePrint("WITH RECURSIVE {s}, setting_changes AS ({s}), {s}, visible_admissions AS ({s}), visible_values AS ({s}), visible_users AS ({s}), delivered_entries AS ({s}), entries AS ({s}), completions AS ({s}), others AS ({s}), changes AS ({s}) SELECT position,ordinal,kind FROM entries " ++
            "UNION ALL SELECT position,ordinal,kind FROM completions UNION ALL SELECT position,ordinal,kind FROM others UNION ALL SELECT position,ordinal,kind FROM changes{s}", .{ session_settings.revision_fields_cte, activitySettingChanges(if (forward) Range.after else Range.before, if (forward) "?5" else "?4", order), activityToolSources(if (forward) Range.after else Range.before, if (forward) "?5" else "?4", order), activityVisibleInputs(if (forward) Range.after else Range.before, if (forward) "?5" else "?4", false, input_kinds), activityValueInputs(if (forward) Range.after else Range.before, if (forward) "?5" else "?4", order), activityVisibleInputs(if (forward) Range.after else Range.before, if (forward) "?5" else "?4", true, input_kinds), activityDeliveredEntries(if (forward) Range.after else Range.before, if (forward) "?5" else "?4", order), sources[0], sources[1], sources[2], sources[3], order }),
        .Args = if (forward) struct { session: []const u8, end: u64, position: u64, ordinal: u64, kinds: u64 } else struct { session: []const u8, position: u64, ordinal: u64, kinds: u64, lower: u64 },
        .Row = ActivityPageRow,
        .cardinality = .each,
        .compound = true,
    });
}
const activity_forward = ActivityPage(true);
const activity_backward = ActivityPage(false);

const PublicationArgs = struct { session: []const u8, lower: u64, upper: u64 };

const FeedRole = activity_window.FeedRole;

fn feedSources(comptime delivered: bool, comptime steps_only: bool) []const u8 {
    var list: []const u8 = "";
    for (std.enums.values(SourceKind)) |source| {
        const role = FeedRole.input(source, delivered);
        if (role == .hidden or (steps_only and role != .step)) continue;
        if (list.len != 0) list = list ++ ",";
        list = list ++ std.fmt.comptimePrint("{d}", .{@backingInt(source)});
    }
    return list;
}

const publication_source = "FROM conversation_entry e @index(conversation_entry_activity_assistant) " ++
    "LEFT JOIN model_call op ON op.operation_id=e.source_operation_id AND op.session_ref=e.session_ref AND " ++ store_schema.resolutionIs("op.resolution_code", .tool_proposals) ++ " " ++
    "LEFT JOIN action_operation a @index(action_operation_acceptance) ON a.session_ref=e.session_ref AND a.acceptance_position=e.session_position AND a.background_position IS NULL " ++
    "LEFT JOIN action_operation b @index(action_operation_background) ON b.session_ref=e.session_ref AND b.background_position=e.session_position " ++
    "WHERE e.session_ref=?1 AND e.entry_kind=7 AND e.session_position ";

const published_calls = "(SELECT CASE WHEN coalesce(b.parent_operation_id,a.parent_operation_id)=op.operation_id " ++
    "OR c.acceptance_position=e.session_position THEN c.call_ordinal+1 END FROM model_output_item c WHERE c.operation_id=op.operation_id " ++
    "AND c.call_ordinal IS NOT NULL ORDER BY c.operation_id DESC,c.call_ordinal DESC LIMIT 1)";

const published_batch = rsql.Read(.{
    .sql = "SELECT " ++ published_calls ++ " AS calls " ++ publication_source ++ "=?2",
    .Args = struct { session: []const u8, position: u64 },
    .Row = struct { calls: ?u64 },
    .cardinality = .optional,
});

const PublicationRow = struct {
    position: u64,
    ordinal: u64,
    steps: ?u64,
    at: ?u64,
    source_ref: ?SessionText,
    source_id: ?u64,
    digest: ?[32]u8,
    frame: ?rsql.Blob(2048),

    fn visible(row: *const PublicationRow) !bool {
        const turn = row.source_id orelse return true;
        const source = row.source_ref orelse return error.CorruptStore;
        const result = try forwardedEnding(try forwardedBytes(row), source.slice(), turn);
        return FeedRole.ending(result.facts.outcome_code.eql(TurnOutcome.completed_code)) != .hidden;
    }
};

fn Publications(comptime forward: bool) type {
    const change = std.fmt.comptimePrint("(changed_fields/{d})%2=1", .{@as(u64, 1) << @backingInt(FeedRole.setting)});
    const ended = if (FeedRole.ending(true) == .hidden) "outcome_code<>'" ++ TurnOutcome.completed_code ++ "'" else "outcome_code IS NOT NULL";
    comptime std.debug.assert(FeedRole.ending(false) == .row and FeedRole.published_tool == .step);
    comptime std.debug.assert(@backingInt(FeedRole.setting) == 0);
    // MySQL: with a one-row estimate, FORCE INDEX can scan an entire covering index.
    // Checking each publication's payload keeps these reads on the position range.
    return rsql.Read(.{
        .sql = "WITH messages(position,ordinal,steps,at) AS (SELECT e.session_position,0,CASE WHEN e.content_id IS NOT NULL THEN 0 END,NULL FROM conversation_entry e @index(conversation_entry_activity_user) " ++
            "WHERE e.session_ref=?1 AND e.entry_kind=1 AND e.source_kind IN (" ++ feedSources(true, false) ++ ") AND e.session_position BETWEEN ?2 AND ?3 " ++
            "UNION ALL SELECT e.session_position,0,CASE WHEN item.message_content_id IS NOT NULL THEN 0 END,NULL FROM conversation_entry e @index(conversation_entry_activity_assistant) " ++
            "LEFT JOIN model_output_item item ON item.operation_id=e.source_operation_id AND item.item_ordinal=e.source_item_ordinal " ++
            "WHERE e.session_ref=?1 AND e.entry_kind=3 AND e.session_position BETWEEN ?2 AND ?3 " ++
            "UNION ALL SELECT e.session_position,1," ++ published_calls ++ "," ++
            "coalesce(b.background_at,a.resolved_at,op.resolved_at) " ++ publication_source ++ "BETWEEN ?2 AND ?3 " ++
            "UNION ALL SELECT i.session_position,0,CASE WHEN i.hosted_action IS NOT NULL THEN 1 END,op.resolved_at FROM model_output_item i @index(model_output_kind_history) LEFT JOIN model_call op ON op.operation_id=i.operation_id " ++
            "WHERE i.session_ref=?1 AND i.item_kind=5 AND i.session_position BETWEEN ?2 AND ?3 " ++
            "), events(position,ordinal,steps,at) AS (SELECT admission_position,0,CASE WHEN source_kind IN (" ++ feedSources(false, true) ++ ") THEN 1 ELSE 0 END,admitted_at FROM admission @index(admission_activity) " ++
            "WHERE session_ref=?1 AND source_kind IN (" ++ feedSources(false, false) ++ ") AND admission_position BETWEEN ?2 AND ?3 " ++
            "UNION ALL SELECT outcome_position,0,0,NULL FROM turn @index(turn_outcome_position) WHERE session_ref=?1 AND " ++ ended ++ " AND outcome_position BETWEEN ?2 AND ?3 " ++
            "UNION ALL SELECT stop_position,0,CASE WHEN stopped_at IS NOT NULL THEN 0 END,NULL FROM command @index(command_stop_position) WHERE session_ref=?1 AND stop_position BETWEEN ?2 AND ?3 " ++
            ") SELECT position,ordinal,steps,at,NULL AS source_ref,NULL AS source_id,NULL AS digest,NULL AS frame FROM messages " ++
            "UNION ALL SELECT position,ordinal,steps,at,NULL,NULL,NULL,NULL FROM events " ++
            "UNION ALL SELECT change_position,0,0,NULL,NULL,NULL,NULL,NULL FROM session_revision @index(session_revision_change) WHERE session_ref=?1 AND " ++ change ++ " AND change_position BETWEEN ?2 AND ?3 " ++
            "UNION ALL SELECT f.position,0,0,NULL,f.source_ref,CASE WHEN f.frame_content_id IS NOT NULL THEN f.source_id END," ++ forwarded_frame ++
            "FROM session_inbox f @mysql_primary(target_ref) " ++ content_domain.Field.join("c", "f.frame_content_id") ++
            "LEFT JOIN turn t ON f.frame_content_id IS NULL AND t.turn_id=f.source_id AND t.session_ref=f.source_ref " ++
            "WHERE f.target_ref=?1 AND f.kind='ending' AND f.position BETWEEN ?2 AND ?3 AND (t.outcome_code IS NULL OR t." ++ ended ++ ")" ++ (if (forward) " ORDER BY 1,2" else " ORDER BY 1 DESC,2 DESC"),
        .Args = PublicationArgs,
        .Row = PublicationRow,
        .cardinality = .each,
        .compound = true,
    });
}
const publications_forward = Publications(true);
const publications_backward = Publications(false);

fn Occupied(comptime forward: bool) type {
    const way = if (forward) "" else " DESC";
    const Nearest = struct {
        fn of(comptime table: []const u8, comptime key: []const u8, comptime position: []const u8, comptime filter: []const u8) []const u8 {
            return "(SELECT " ++ position ++ " FROM " ++ table ++ " WHERE " ++ filter ++ " AND " ++ position ++ " BETWEEN ?2 AND ?3 " ++
                "ORDER BY " ++ key ++ way ++ "," ++ position ++ way ++ " LIMIT 1)";
        }
    };
    return rsql.Read(.{
        .sql = "SELECT " ++
            Nearest.of("conversation_entry @index(conversation_entry_activity_user)", "session_ref", "session_position", "session_ref=?1 AND entry_kind=1 AND source_kind IN (" ++ feedSources(true, false) ++ ")") ++ " AS typed," ++
            Nearest.of("conversation_entry @index(conversation_entry_activity_assistant)", "session_ref", "session_position", "session_ref=?1 AND entry_kind=3") ++ " AS answered," ++
            Nearest.of("conversation_entry @index(conversation_entry_activity_assistant)", "session_ref", "session_position", "session_ref=?1 AND entry_kind=7") ++ " AS called," ++
            Nearest.of("model_output_item @index(model_output_kind_history)", "session_ref", "session_position", "session_ref=?1 AND item_kind=5") ++ " AS hosted," ++
            Nearest.of("admission @index(admission_activity)", "session_ref", "admission_position", "session_ref=?1 AND source_kind IN (" ++ feedSources(false, false) ++ ")") ++ " AS admitted," ++
            Nearest.of("turn @index(turn_outcome_position)", "session_ref", "outcome_position", "session_ref=?1") ++ " AS ended," ++
            Nearest.of("command @index(command_stop_position)", "session_ref", "stop_position", "session_ref=?1") ++ " AS stopped," ++
            Nearest.of("session_revision @index(session_revision_change)", "session_ref", "change_position", "session_ref=?1") ++ " AS changed," ++
            Nearest.of("session_inbox @mysql_primary(target_ref)", "target_ref", "position", "target_ref=?1") ++ " AS forwarded",
        .Args = PublicationArgs,
        .Row = struct { typed: ?u64, answered: ?u64, called: ?u64, hosted: ?u64, admitted: ?u64, ended: ?u64, stopped: ?u64, changed: ?u64, forwarded: ?u64 },
        .cardinality = .optional,
    });
}
const occupied_forward = Occupied(true);
const occupied_backward = Occupied(false);

fn nearest(comptime forward: bool, row: anytype) ?u64 {
    var found: ?u64 = null;
    for ([_]?u64{ row.typed, row.answered, row.called, row.hosted, row.admitted, row.ended, row.stopped, row.changed, row.forwarded }) |occupied| {
        const position = occupied orelse continue;
        found = if (found) |best| (if (forward) @min(best, position) else @max(best, position)) else position;
    }
    return found;
}

pub const unpositioned_admission = "admission @index(admission_activity) WHERE session_ref=?1 AND source_kind IN (" ++ source_kinds ++ ") AND admission_position IS NULL";
const source_kinds = kinds: {
    var list: []const u8 = "";
    for (std.enums.values(SourceKind), 0..) |kind, at| list = list ++ (if (at == 0) "" else ",") ++ std.fmt.comptimePrint("{d}", .{@backingInt(kind)});
    break :kinds list;
};

pub const activity_sequence_guard = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT admitted_at>0 AS found FROM " ++ unpositioned_admission ++ " " ++
        "UNION ALL SELECT 1 FROM command @index(command_stop_position) WHERE session_ref=?1 AND stop_position IS NULL " ++
        "UNION ALL SELECT 1 FROM turn @index(turn_open) WHERE outcome_at IS NULL AND session_ref=?1 AND outcome_position IS NOT NULL " ++
        "UNION ALL SELECT 1 FROM turn @index(turn_outcome_position) WHERE session_ref=?1 AND outcome_position IS NULL AND outcome_at IS NOT NULL LIMIT 1",
    .Args = struct { session: []const u8 },
    .Row = struct { found: bool },
    .cardinality = .optional,
    .compound = true,
});

pub const queued = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT m.admission_id,m.admission_position," ++ content_domain.Field.columns("c", "m.content_id") ++ " " ++
        "FROM admission m @index(admission_activity) " ++ content_domain.Field.join("c", "m.content_id") ++ "WHERE m.session_ref=?1 AND " ++ rules.render(sourced_input.person("m")) ++ " " ++
        "AND m.admission_position<=?2 AND m.admission_position>coalesce((SELECT CASE WHEN prior.admitted_at>0 THEN prior.admission_position END FROM admission prior @index(admission_activity) " ++
        "WHERE prior.session_ref=?1 AND " ++ rules.render(sourced_input.person("prior")) ++ " AND prior.admission_position<=?2 AND (" ++
        "EXISTS(SELECT 1 FROM conversation_entry e WHERE e.source_admission_id=prior.admission_id AND e.session_position<=?2) OR " ++
        "EXISTS(SELECT 1 FROM command s WHERE s.session_ref=?1 AND s.admission_cutoff>=prior.admission_id AND s.stop_position<=?2 AND s.kind>0)) " ++
        "ORDER BY prior.admission_position DESC LIMIT 1),0) ORDER BY m.admission_position DESC",
    .Args = struct { session: []const u8, position: u64 },
    .Row = struct { admission_id: rsql.Positive, admission_position: rsql.Positive, c_ref: rsql.Positive, c_length: ?u64, c_digest: ?[32]u8, c_private: ?bool, c_form: ?u8 },
    .cardinality = .each,
});

pub const MessageObservation = command_reply.MessageObservation;

pub const Recovery = command_reply.Recovery;

pub const UnknownOutcome = command_reply.UnknownOutcome;

pub const AcceptedMessageQueue = command_reply.AcceptedMessageQueue;

pub const SessionObservation = struct {
    found: bool = false,
    archive_state: session_archive.State = .active,
    session: Bounded(session_id.max_reference_bytes) = .{},
    workspace: Bounded(workspace_path.max_bytes) = .{},
    provider: ?connection.Name = null,
    codec: ?provider_name.Codec = null,
    model: Bounded(model_capability.max_model_bytes) = .{},
    revision: u64 = 0,
    tool_set_id: u64 = 0,
    compaction_trigger: ?u64 = null,
    output_reservation: u64 = 0,
    compaction_trigger_override: ?u64 = null,
    output_reservation_override: ?u64 = null,
    reasoning_effort: ?model_capability.ReasoningEffort = null,
    reasoning_effort_override: ?model_capability.ReasoningEffort = null,
    permission_mode: Bounded(16) = .{},
    instructions: ContentReference = .{ .length = 0, .digest = @splat(0) },
    output_schema: ?ContentReference = null,
    pending_messages: u64 = 0,
    action_count: u64 = 0,
    rejected_call_count: u64 = 0,
};

pub fn inspectSession(a: *EdgeReadAccess, session_ref: []const u8, observation: *SessionObservation) !void {
    var read: Inspection = .{ .session = session_ref, .out = observation };
    read.start(a);
    try a.run();
    if (!try read.settings(a)) return;
    try runCounts(a);
    read.pending(a);
    try runCounts(a);
    try read.finish();
}

pub const Inspection = struct {
    session: []const u8,
    out: *SessionObservation,
    current: CurrentConfiguration = .{ .workspace = .{ .len = 0 }, .model = .{ .len = 0 } },
    found: store_access.Found = undefined,
    instructions: content_metadata.Row = undefined,
    output_schema: content_metadata.Row = undefined,
    counts: report_domain.SessionCounts = undefined,
    archive: report_domain.archive_state.Result = undefined,

    pub fn start(self: *Inspection, a: anytype) void {
        configuration_domain.readSaved(a, self.session, &self.current, &self.found);
    }

    pub fn settings(self: *Inspection, a: anytype) !bool {
        const current = &self.current;
        const observation = self.out;
        const session_ref = self.session;
        if (!self.found.get()) {
            observation.* = .{};
            return false;
        }
        try configuration_domain.checkSaved(current);
        const policy = model_capability.compactionPolicy(current.model.slice(), configuration_domain.compacts(current), current.compaction_trigger, current.output_reservation);
        observation.* = .{
            .found = true,
            .revision = current.revision,
            .tool_set_id = current.tool_set_id,
            .compaction_trigger = policy.compaction_trigger,
            .output_reservation = policy.output_reservation,
            .compaction_trigger_override = current.compaction_trigger,
            .output_reservation_override = current.output_reservation,
            .reasoning_effort = configuration_domain.effectiveReasoningEffort(current),
            .reasoning_effort_override = current.reasoning_effort,
        };
        try observation.session.set(session_ref);
        observation.workspace = current.workspace;
        observation.provider = current.provider;
        observation.codec = current.codec;
        observation.model = current.model;
        try observation.permission_mode.set(if (current.permission_mode == 0) "ask" else "bypass");
        const instructions_id = current.instructions_id.?;
        self.counts = .{ .session = session_ref };
        a.read(report_domain.archive_state, .{ .session = session_ref }, &self.archive);
        a.read(content_metadata, .{ .content_id = instructions_id }, &self.instructions);
        if (current.output_schema_id) |content_id| a.read(content_metadata, .{ .content_id = content_id }, &self.output_schema);
        self.counts.queue(a);
        return true;
    }

    pub fn pending(self: *Inspection, a: anytype) void {
        const observation = self.out;
        observation.archive_state = if (self.archive) |row| row.archive_state else .active;
        observation.instructions = .{ .length = self.instructions.byte_length, .digest = self.instructions.digest };
        if (self.current.output_schema_id != null) observation.output_schema = .{ .length = self.output_schema.byte_length, .digest = self.output_schema.digest };
        self.counts.queuePending(a);
    }

    pub fn finish(self: *Inspection) !void {
        const observation = self.out;
        const counted = try self.counts.judge();
        observation.pending_messages = counted.pending;
        observation.action_count = counted.actions;
        observation.rejected_call_count = counted.rejected;
    }
};

fn runCounts(a: anytype) !void {
    return store_access.runNamed(a, report_domain.session_count_failures ++ report_domain.work_failures, error.CorruptStore);
}

const answer_entry = blk: {
    const Phase = codec_abi.Phase;
    const final_answer = std.fmt.comptimePrint("{d}", .{@backingInt(Phase.final_answer)});
    const unphased = std.fmt.comptimePrint("{d}", .{@backingInt(Phase.unphased)});
    const message = std.fmt.comptimePrint("{d}", .{@backingInt(output_format.OutputItemKind.message)});
    break :blk rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT 1 AS final FROM conversation_entry e JOIN turn t ON t.turn_id=e.turn_id " ++
            "JOIN model_output_item item ON item.operation_id=e.source_operation_id AND item.item_ordinal=e.source_item_ordinal " ++
            "WHERE e.session_ref=?1 AND e.session_position=?2 AND e.entry_kind=3 AND t.session_ref=e.session_ref " ++
            "AND t.outcome_code='" ++ TurnOutcome.completed_code ++ "' AND t.outcome_position<=?3 AND e.source_operation_id=t.operation_id " ++
            "AND ((item.phase=" ++ final_answer ++ " AND NOT EXISTS(SELECT 1 FROM model_output_item later WHERE later.operation_id=item.operation_id " ++
            "AND later.item_ordinal>item.item_ordinal AND later.item_kind=" ++ message ++ " AND later.phase=" ++ final_answer ++ ")) " ++
            "OR (NOT EXISTS(SELECT 1 FROM model_output_item other WHERE other.operation_id=item.operation_id AND other.item_kind=" ++ message ++ " AND other.phase<>" ++ unphased ++ ") " ++
            "AND NOT EXISTS(SELECT 1 FROM model_output_item later WHERE later.operation_id=item.operation_id " ++
            "AND later.item_ordinal>item.item_ordinal AND later.item_kind=" ++ message ++ ")))",
        .Args = struct { session: []const u8, position: u64, end: u64 },
        .Row = struct { final: bool },
        .cardinality = .optional,
    });
};

pub const missing_assistant_entry = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT 1 AS missing FROM model_output_item item @index(model_output_kind_history) LEFT JOIN model_call op ON op.operation_id=item.operation_id " ++
        "AND op.purpose=0 AND " ++ store_schema.oneOf("op.resolution_code", &accepted_resolutions) ++ " " ++
        "LEFT JOIN conversation_entry e ON e.session_ref=item.session_ref AND e.session_position=item.session_position " ++
        "WHERE item.session_ref=?1 AND item.session_position>=?2 AND item.session_position<=?3 AND item.item_kind=2 " ++
        "AND @same(op.operation_id,item.operation_id) AND CASE WHEN e.entry_kind=3 AND e.source_operation_id=item.operation_id AND e.source_item_ordinal=item.item_ordinal " ++
        "AND e.turn_id=op.turn_id AND op.session_ref=item.session_ref " ++
        "AND item.attempt_ordinal=op.attempt_ordinal THEN 0 ELSE 1 END=1 LIMIT 1",
    .Args = struct { session: []const u8, lower: u64, upper: u64 },
    .Row = struct { missing: bool },
    .cardinality = .optional,
});

pub fn publicEntryRead(comptime columns: []const u8, comptime also: []const u8, comptime rest: []const u8) []const u8 {
    return "SELECT " ++ columns ++ "," ++ publicEntryColumns(also) ++ " FROM conversation_entry e " ++ public_entry_joins ++ " " ++ rest;
}

pub fn publicEntryColumns(comptime also: []const u8) []const u8 {
    return "CASE WHEN (c.content_id IS NULL OR c.private=0) AND (" ++ also ++ "(t.session_ref=e.session_ref AND " ++
        "((e.entry_kind=1 AND m.session_ref=e.session_ref AND m.turn_id=e.turn_id AND m.content_id=e.content_id AND " ++ rules.render(sourced_input.actionConsistent("m")) ++ ") OR " ++
        "(e.entry_kind=3 AND o.purpose=0 AND o.session_ref=e.session_ref AND o.turn_id=e.turn_id " ++
        "AND item.item_kind=2 AND item.session_ref=e.session_ref " ++
        "AND item.session_position=e.session_position AND item.attempt_ordinal=o.attempt_ordinal " ++
        "AND " ++ store_schema.oneOf("o.resolution_code", &accepted_resolutions) ++ ")))) THEN 1 ELSE 0 END AS consistent";
}

pub const public_entry_joins = "LEFT JOIN turn t ON t.turn_id=e.turn_id " ++
    "LEFT JOIN admission m ON m.admission_id=e.source_admission_id " ++
    "LEFT JOIN model_call o ON o.operation_id=e.source_operation_id " ++
    "LEFT JOIN model_output_item item ON item.operation_id=e.source_operation_id AND item.item_ordinal=e.source_item_ordinal " ++
    content_domain.Field.join("c", content_domain.entryContentSql("e", "item"));

const instruction_entry_consistent = "(e.entry_kind=2 AND ((e.catalog_content_id IS NULL AND e.turn_id IS NOT NULL AND t.session_ref=e.session_ref AND " ++
    "EXISTS(SELECT 1 FROM session_revision r WHERE r.session_ref=e.session_ref AND r.revision=e.source_revision AND r.instructions_content_id=e.content_id)) OR " ++ skills_domain.instructionConsistentSql("e") ++ ")) OR ";

pub const skill_entry_consistent = "(e.entry_kind=4 AND t.session_ref=e.session_ref AND EXISTS(SELECT 1 FROM context_capture skill " ++
    "JOIN admission owner ON owner.admission_id=skill.admission_id WHERE skill.admission_id=e.source_skill_admission_id AND skill.position=e.source_skill_position " ++
    "AND skill.content_id=e.content_id AND owner.session_ref=e.session_ref AND owner.turn_id=e.turn_id)) OR ";

fn entryRead(comptime hide_values: bool) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = publicEntryRead(content_domain.entryContentSql("e", "item") ++ " AS content_id,e.turn_id,e.source_revision,CASE WHEN e.entry_kind=1 THEN m.admitted_at END AS admitted_at," ++
            "CASE WHEN e.entry_kind=1 THEN m.sender_session_ref END AS sender," ++
            "CASE WHEN e.entry_kind=1 THEN " ++ rules.render(sourced_input.actionId("m")) ++ " END AS source_action," ++
            "CASE WHEN e.entry_kind=1 THEN e.source_admission_id END AS admission,e.source_skill_admission_id AS skill_admission,e.source_skill_position AS skill_position," ++
            "(SELECT skill.name FROM context_capture skill WHERE skill.admission_id=e.source_skill_admission_id AND skill.position=e.source_skill_position) AS skill_name,e.recorded_at", if (hide_values) "" else instruction_entry_consistent ++ skill_entry_consistent ++ agents_md_domain.entry_consistent_sql, "WHERE e.session_ref=?1 AND e.session_position=?2 AND e.entry_kind IN(" ++ (if (hide_values) "1,3" else "1,2,3,4,5") ++ ")" ++
            (if (hide_values) " AND " ++ visibleEntrySql("e") else "")),
        .Args = struct { session: []const u8, position: u64 },
        .Row = struct { content_id: rsql.Positive, turn_id: ?rsql.Positive, source_revision: ?rsql.Positive, admitted_at: ?rsql.Positive, sender: ?SessionText, source_action: ?rsql.Positive, admission: ?rsql.Positive, skill_admission: ?rsql.Positive, skill_position: ?rsql.Positive, skill_name: ?Bounded(skill_reference.max_name_bytes), recorded_at: rsql.Positive, consistent: bool },
        .cardinality = .each,
    });
}

const public_entry = entryRead(true);
const activity_entry = entryRead(false);

fn resolutionActionSql(comptime call: []const u8, comptime action: []const u8) []const u8 {
    return "CASE WHEN " ++ call ++ ".rejection_content_id IS NULL AND " ++ action ++ ".background_content_id IS NULL THEN " ++ action ++ ".action_id END";
}

fn timeSql(comptime action: []const u8, comptime operation: []const u8) []const u8 {
    return "coalesce(" ++ action ++ ".background_at," ++ action ++ ".resolved_at," ++ operation ++ ".resolved_at)";
}

fn codeSql(comptime call: []const u8, comptime action: []const u8) []const u8 {
    return "coalesce(" ++ call ++ ".rejection_code,CASE WHEN " ++ action ++ ".background_position IS NOT NULL THEN 'background' ELSE " ++ action ++ ".resolution_code END)";
}

const public_tool_result = rsql.Read(.{
    .loop_debt = true,
    .sql = "WITH last AS (SELECT session_ref,operation_id FROM model_output_item @index(model_output_call_acceptance) WHERE session_ref=?1 AND acceptance_position=?2 AND call_ordinal IS NOT NULL " ++
        "UNION ALL SELECT session_ref,parent_operation_id FROM action_operation @index(action_operation_acceptance) WHERE session_ref=?1 AND acceptance_position=?2 AND background_position IS NULL UNION ALL SELECT session_ref,parent_operation_id FROM action_operation @index(action_operation_background) WHERE session_ref=?1 AND background_position=?2) " ++
        "SELECT " ++ rules.render(tool_fulfillment.content("tool_call", "action")) ++ " AS content_id,NOT EXISTS(SELECT 1 FROM model_output_item linked " ++
        "LEFT JOIN turn t ON t.turn_id=op.turn_id " ++
        content_domain.Field.join("rejection", "linked.rejection_content_id") ++
        "LEFT JOIN action_operation a ON a.parent_operation_id=linked.operation_id AND a.call_ordinal=linked.call_ordinal " ++
        content_domain.Field.join("result", rules.render(tool_fulfillment.actionContent("a"))) ++
        "WHERE linked.operation_id=op.operation_id AND linked.item_kind=3 AND CASE WHEN linked.session_ref=op.session_ref AND t.session_ref=op.session_ref " ++
        "AND linked.attempt_ordinal=op.attempt_ordinal AND " ++
        "((linked.rejection_code IS NOT NULL AND a.action_id IS NULL AND (rejection.content_id IS NULL OR rejection.private=0)) OR (linked.rejection_code IS NULL AND a.action_id IS NOT NULL AND a.session_ref=op.session_ref AND (result.content_id IS NULL OR result.private=0))) THEN 0 ELSE 1 END=1) AS consistent,op.operation_id," ++
        "(SELECT " ++ timeSql("a", "op") ++ " FROM model_output_item c LEFT JOIN action_operation a ON a.parent_operation_id=c.operation_id AND a.call_ordinal=c.call_ordinal " ++
        "WHERE c.operation_id=op.operation_id AND c.item_kind=3 ORDER BY " ++ rules.render(tool_fulfillment.position("c", "a")) ++ " DESC LIMIT 1) AS at," ++
        resolutionActionSql("tool_call", "action") ++ " AS resolution_action " ++
        "FROM last LEFT JOIN model_call op ON op.operation_id=last.operation_id AND op.session_ref=last.session_ref AND " ++ store_schema.resolutionIs("op.resolution_code", .tool_proposals) ++ " " ++
        "LEFT JOIN model_output_item tool_call ON tool_call.operation_id=op.operation_id AND tool_call.call_ordinal+1=?3 " ++
        "LEFT JOIN action_operation action ON action.parent_operation_id=tool_call.operation_id AND action.call_ordinal=tool_call.call_ordinal " ++
        "WHERE @same(tool_call.operation_id,last.operation_id) " ++
        "AND (SELECT max(" ++ rules.render(tool_fulfillment.position("c", "a")) ++ ") FROM model_output_item c " ++
        "LEFT JOIN action_operation a ON a.parent_operation_id=c.operation_id AND a.call_ordinal=c.call_ordinal WHERE c.operation_id=op.operation_id AND c.item_kind=3)=?2 " ++
        "AND " ++ callsWrittenSql("op.operation_id", "op.session_ref") ++ " " ++
        "AND (SELECT 1 FROM model_output_item c LEFT JOIN action_operation a " ++
        "ON a.parent_operation_id=c.operation_id AND a.call_ordinal=c.call_ordinal WHERE c.operation_id=op.operation_id AND c.item_kind=3 " ++
        "AND (" ++ rules.render(tool_fulfillment.position("c", "a")) ++ " IS NULL OR " ++ rules.render(tool_fulfillment.content("c", "a")) ++ " IS NULL) LIMIT 1) IS NULL",
    .Args = struct { session: []const u8, position: u64, ordinal: u64 },
    .Row = struct { content_id: rsql.Positive, consistent: bool, operation_id: rsql.Positive, at: rsql.Positive, resolution_action: ?rsql.Positive },
    .cardinality = .each,
    .compound = true,
});

const published_results = rsql.Read(.{
    .sql = "SELECT k.slot," ++ rules.render(tool_fulfillment.content("c", "a")) ++ " AS content_id," ++
        "c.session_ref=e.session_ref AND " ++ rules.render(tool_fulfillment.position("c", "a")) ++ "<=e.session_position AS consistent," ++
        "c.operation_id,k.publication_at AS at," ++ resolutionActionSql("c", "a") ++ " AS resolution_action " ++
        "FROM @rows(?1) k LEFT JOIN conversation_entry e @index(conversation_entry_activity_assistant) " ++
        "ON e.session_ref=k.session AND e.entry_kind=7 AND e.session_position=k.position " ++
        "LEFT JOIN model_output_item c @sqlite_index(model_output_call_order) ON c.session_ref=k.session AND c.operation_id=e.source_operation_id AND c.call_ordinal=k.ordinal AND c.item_kind=3 " ++
        "LEFT JOIN action_operation a ON a.parent_operation_id=c.operation_id AND a.call_ordinal=c.call_ordinal",
    .Args = rsql.RowListOf(struct { slot: u64, session: SessionId, position: u64, ordinal: u64, publication_at: u64 }, page_size),
    .Row = struct { slot: u64, content_id: rsql.Positive, consistent: bool, operation_id: rsql.Positive, at: rsql.Positive, resolution_action: ?rsql.Positive },
    .cardinality = .each,
});

pub const PublicContent = struct { id: i64, value: content_value.Available, tool_operation: ?u64, admitted_at: ?u64, at: u64, source_action: ?u64 = null, owner: ?content_value.Owner = null, turn: ?u64 = null, revision: ?u64 = null };

const PublicContentRead = struct {
    position: u64,
    ordinal: u64,
    sender: ?*?activity_facts.NamedPeer = null,
    skill: ?*activity_facts.Item.Skill = null,
    content: PublicContent = undefined,
    metadata: content_domain.content_field.Result = null,
    published: bool = false,
    outcome: ToolOutcomeCheck = .{},
    count: RowCount = .{},
    values: bool = false,

    fn queue(read: *PublicContentRead, a: anytype, session: []const u8) void {
        if (read.ordinal == 0) {
            if (read.values) readRow(a, activity_entry, .{ .session = session, .position = read.position }, read) else readRow(a, public_entry, .{ .session = session, .position = read.position }, read);
        } else readFirst(a, public_tool_result, .{ .session = session, .position = read.position, .ordinal = read.ordinal }, read);
    }

    pub fn visit(read: *PublicContentRead, row: anytype) bool {
        return visitRow(read, row);
    }

    fn keep(read: *PublicContentRead, row: anytype) error{CorruptStore}!void {
        if (!row.consistent) return error.CorruptStore;
        if (@TypeOf(row.*) == public_entry.Row or @TypeOf(row.*) == activity_entry.Row) {
            read.content = .{ .id = @intCast(row.content_id.get()), .value = undefined, .tool_operation = null, .admitted_at = if (row.admitted_at) |second| second.get() else null, .at = row.recorded_at.get(), .source_action = if (row.source_action) |action| action.get() else null, .owner = if (row.admission) |admission| .{ .message = admission.get() } else null, .turn = if (row.turn_id) |turn| turn.get() else null, .revision = if (row.source_revision) |revision| revision.get() else null };
            if (row.skill_admission) |admission| {
                const skill = read.skill orelse return error.CorruptStore;
                skill.* = .{ .admission = admission.get(), .turn = (row.turn_id orelse return error.CorruptStore).get(), .ordinal = (row.skill_position orelse return error.CorruptStore).get(), .name = row.skill_name orelse return error.CorruptStore, .content = undefined };
            } else if (read.skill != null) return error.CorruptStore;
            if (read.sender) |sender| sender.* = if (row.sender) |session| .{ .session = session } else null;
        } else {
            read.content = .{ .id = @intCast(row.content_id.get()), .value = undefined, .tool_operation = row.operation_id.get(), .admitted_at = null, .at = row.at.get(), .owner = if (row.resolution_action) |action| .{ .action = action.get() } else null };
        }
    }

    fn found(read: *const PublicContentRead) !void {
        if (!try read.count.found()) return error.ContentNotFound;
    }

    fn unverifiedOperation(read: *const PublicContentRead) ?u64 {
        return if (read.published) null else read.content.tool_operation;
    }

    fn queueMetadata(read: *PublicContentRead, a: anytype) void {
        if (read.unverifiedOperation()) |operation| a.readEach(operation_outcome, .{ .operation = operation }, std.math.maxInt(u64), &read.outcome);
        a.read(content_domain.content_field, .{ .content_id = @intCast(read.content.id) }, &read.metadata);
    }

    fn takeMetadata(read: *PublicContentRead) !void {
        if (read.unverifiedOperation() != null) try read.outcome.finish();
        read.content.value = try content_parts.publicAvailable(.ofMetadata(@intCast(read.content.id), read.metadata), read.content.owner);
    }
};

fn publicConversationContent(a: anytype, session: []const u8, position: u64, ordinal: u64) !PublicContent {
    var read: PublicContentRead = .{ .position = position, .ordinal = ordinal };
    read.queue(a, session);
    try runRows(a);
    try read.found();
    read.queueMetadata(a);
    try runRows(a);
    try read.takeMetadata();
    return read.content;
}

const stored_presentation = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ call_line_columns("tool_call", "call_name", "call_subject", "call_") ++ "," ++ codeSql("tool_call", "a") ++ " AS code,a.authorized,tool_call.session_ref,tool_call.session_position," ++ outcome_columns ++ " " ++
        "FROM model_output_item tool_call " ++ call_line_joins("tool_call", "call_name", "call_subject") ++ " LEFT JOIN action_operation a ON a.parent_operation_id=tool_call.operation_id AND a.call_ordinal=tool_call.call_ordinal " ++
        outcome_join ++ " " ++
        "WHERE tool_call.operation_id=?1 AND tool_call.call_ordinal=?2",
    .Args = struct { operation: u64, ordinal: u64 },
    .Row = struct {
        call_tool: ?CallTool,
        call_gone_name: ?[32]u8,
        call_rejection: ?tool_proposal.Rejection,
        call_label: ?Bounded(tool_presentation.max_description_bytes),
        call_subject: ?CallSubject,
        call_subject_label: ?Bounded(tool_presentation.max_label_bytes),
        code: ?tool_presentation.ToolPresentation.Code,
        authorized: ?bool,
        session_ref: Bounded(session_id.bytes),
        session_position: rsql.Positive,
        outcome_text: ?Bounded(tool_presentation.max_description_bytes),
        outcome_link_at: ?u64,
        outcome_link_session: ?SessionText,
        outcome_label: ?Bounded(tool_presentation.max_label_bytes),
        outcome_completion: ?u8,
    },
    .cardinality = .each,
});

pub const outcome_columns = "a.outcome_text,a.outcome_link_at,a.outcome_link_session,outcome_session.label AS outcome_label,a.outcome_completion";
pub const outcome_join = "LEFT JOIN session outcome_session ON outcome_session.session_ref=a.outcome_link_session";

pub const StoredOutcome = struct {
    text: ?Bounded(tool_presentation.max_description_bytes) = null,
    link_at: ?u64 = null,
    link_session: ?SessionText = null,
    label: ?Bounded(tool_presentation.max_label_bytes) = null,
    completion: ?u8 = null,

    fn line(self: *const StoredOutcome) error{CorruptStore}!?tool_presentation.Line {
        const text = self.text orelse return null;
        const session = self.link_session orelse {
            if (self.link_at != null) return error.CorruptStore;
            return tool_presentation.Line.plain(text.slice()) catch return error.CorruptStore;
        };
        const at = std.math.cast(usize, self.link_at orelse return error.CorruptStore) orelse return error.CorruptStore;
        if (at > text.len) return error.CorruptStore;
        var peer: tool_presentation.NamedPeer = .{ .session = session };
        if (saved_label.labelWords(self.label)) |label| peer.label = label;
        return tool_presentation.Line.fromParts(text.slice()[0..at], peer, text.slice()[at..]) catch return error.CorruptStore;
    }
};

pub fn call_line_columns(comptime call: []const u8, comptime name: []const u8, comptime subject: []const u8, comptime prefix: []const u8) []const u8 {
    return "CASE WHEN " ++ name ++ ".byte_length<=" ++ std.fmt.comptimePrint("{d}", .{activity_read.CallText.max_tool_bytes}) ++ " THEN " ++ content_domain.Field.bytes(name) ++ " END AS " ++ prefix ++ "tool," ++
        "CASE WHEN " ++ name ++ ".content_id IS NULL THEN " ++ activity_read.FieldCertificate.digestSql(call ++ ".field_metadata", @backingInt(tool_proposal.Field.name)) ++ " END AS " ++ prefix ++ "gone_name," ++
        call ++ ".rejection_code AS " ++ prefix ++ "rejection," ++ call ++ ".call_label AS " ++ prefix ++ "label," ++ call ++ ".call_subject AS " ++ prefix ++ "subject," ++
        subject ++ ".label AS " ++ prefix ++ "subject_label";
}

pub fn call_line_joins(comptime call: []const u8, comptime name: []const u8, comptime subject: []const u8) []const u8 {
    return content_domain.Field.join(name, call ++ ".name_content_id") ++ call_subject_join(call, subject);
}

pub fn call_subject_join(comptime call: []const u8, comptime subject: []const u8) []const u8 {
    return "LEFT JOIN session " ++ subject ++ " ON " ++ subject ++ ".session_ref=" ++ call ++ ".call_subject";
}

pub const CallTool = activity_read.CallText.Tool;
pub const CallSubject = Bounded(session_id.bytes);

const CallDescription = struct {
    text: ?activity_read.CallText.Description = null,
    linked: bool = false,
};

pub const StoredCall = struct {
    tool: ?CallTool = null,
    gone_name: ?[32]u8 = null,
    rejection: ?tool_proposal.Rejection = null,
    label: ?Bounded(tool_presentation.max_description_bytes) = null,
    subject: ?CallSubject = null,
    subject_label: ?Bounded(tool_presentation.max_label_bytes) = null,

    pub fn of(row: anytype, comptime prefix: []const u8) StoredCall {
        return .{
            .tool = @field(row, prefix ++ "tool"),
            .gone_name = @field(row, prefix ++ "gone_name"),
            .rejection = @field(row, prefix ++ "rejection"),
            .label = @field(row, prefix ++ "label"),
            .subject = @field(row, prefix ++ "subject"),
            .subject_label = @field(row, prefix ++ "subject_label"),
        };
    }

    pub fn line(self: *const StoredCall) error{CorruptStore}!?tool_presentation.Line {
        const name = if (self.tool) |*tool| tool.slice() else if (self.gone_name) |*digest|
            if (tool_record.storedBuiltIn(digest)) |built_in| built_in.name else ""
        else
            return if (self.rejection != null) null else error.CorruptStore;
        return tool_line.of(.{
            .name = name,
            .rejection = self.rejection,
            .label = if (self.label) |*label| label.slice() else null,
            .subject = if (self.subject) |*subject| subject.slice() else null,
            .subject_label = self.subject_label,
        }) catch return error.CorruptStore;
    }

    pub fn text(self: *const StoredCall) error{CorruptStore}!?Bounded(tool_presentation.max_description_bytes) {
        return (try self.describe()).text;
    }

    fn describe(self: *const StoredCall) error{CorruptStore}!CallDescription {
        const shown = try self.line() orelse return .{};
        return .{ .text = shown.description() orelse return error.CorruptStore, .linked = shown.link != null };
    }
};

const PresentationRead = struct {
    operation: u64,
    ordinal: u64,
    out: *tool_presentation.ToolPresentation,
    session: Bounded(session_id.bytes) = undefined,
    proposal: ProposalRead = undefined,
    count: RowCount = .{},

    fn init(operation: u64, ordinal: u64, publication_position: ?u64, out: *tool_presentation.ToolPresentation) PresentationRead {
        out.* = unread(publication_position);
        return .{ .operation = operation, .ordinal = ordinal, .out = out };
    }

    fn unread(publication_position: ?u64) tool_presentation.ToolPresentation {
        return .{ .line = null, .code = .unresolved, .sign = .active, .publication_position = publication_position };
    }

    fn queue(read: *PresentationRead, a: anytype) void {
        readRow(a, stored_presentation, .{ .operation = read.operation, .ordinal = read.ordinal }, read);
    }

    pub fn visit(read: *PresentationRead, row: *const stored_presentation.Row) bool {
        return visitRow(read, row);
    }

    fn keep(read: *PresentationRead, row: *const stored_presentation.Row) error{CorruptStore}!void {
        read.session = row.session_ref;
        read.proposal = .{ .position = row.session_position.get() };
        const call: StoredCall = .of(row, "call_");
        const outcome: StoredOutcome = .{ .text = row.outcome_text, .link_at = row.outcome_link_at, .link_session = row.outcome_link_session, .label = row.outcome_label, .completion = row.outcome_completion };
        read.out.* = try presentationOf(call, outcome, row.code, row.authorized, read.out.publication_position);
    }

    fn checkCall(read: *const PresentationRead) !void {
        if (!try read.count.found()) return error.CorruptStore;
    }

    fn queueProposal(read: *PresentationRead, a: anytype) void {
        readProposal(a, read.session.slice(), &read.proposal);
    }

    fn finish(read: *PresentationRead) !void {
        try read.proposal.found();
    }
};

pub fn presentationOf(
    call: StoredCall,
    outcome: StoredOutcome,
    code: ?tool_presentation.ToolPresentation.Code,
    authorized: ?bool,
    publication_position: ?u64,
) error{CorruptStore}!tool_presentation.ToolPresentation {
    const derived: tool_presentation.ToolPresentation.Code = code orelse if (authorized orelse false) .unresolved else .pending_permission;
    if (try outcome.line()) |shown| return tool_presentation.ToolPresentation.of(shown, derived, std.enums.fromInt(tool_presentation.Completion, outcome.completion orelse return error.CorruptStore) orelse return error.CorruptStore, publication_position);
    return tool_presentation.ToolPresentation.of(try call.line(), derived, .done, publication_position);
}

const HostedPrefix = rsql.Blob(tool_line.WebSearchCall.excerpt_bytes);

const hosted_call = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT item.hosted_action,item.call_failed,item.hosted_pattern_content_id AS pattern_content_id,op.resolved_at," ++
        "op.session_ref=item.session_ref AND op.attempt_ordinal=item.attempt_ordinal AND op.purpose=0 AND " ++
        store_schema.oneOf("op.resolution_code", &accepted_resolutions) ++
        " AND (entry.source_operation_id IS NULL OR orphan.operation_id IS NULL) AND NOT EXISTS(" ++
        "SELECT 1 FROM model_output_page extra WHERE extra.operation_id=item.operation_id AND extra.item_ordinal=item.item_ordinal AND extra.first_ordinal NOT IN (0,32)) AS consistent," ++
        "coalesce(entry.item_parts,orphan.item_parts) AS first_parts,overflow_page.item_parts AS more_parts " ++
        "FROM model_output_item item @index(model_output_kind_history) LEFT JOIN model_call op ON op.operation_id=item.operation_id " ++
        "LEFT JOIN conversation_entry entry ON entry.source_operation_id=item.operation_id AND entry.source_item_ordinal=item.item_ordinal " ++
        "LEFT JOIN model_output_page orphan ON orphan.operation_id=item.operation_id AND orphan.item_ordinal=item.item_ordinal AND orphan.first_ordinal=0 " ++
        "LEFT JOIN model_output_page overflow_page ON overflow_page.operation_id=item.operation_id AND overflow_page.item_ordinal=item.item_ordinal AND overflow_page.first_ordinal=32 " ++
        "WHERE item.session_ref=?1 AND item.session_position=?2 AND item.item_kind=5",
    .Args = struct { session: []const u8, position: u64 },
    .Row = struct {
        hosted_action: u8,
        call_failed: bool,
        pattern_content_id: ?rsql.Positive,
        resolved_at: ?rsql.Positive,
        consistent: bool,
        first_parts: ?PartBytes,
        more_parts: ?PartBytes,
    },
    .cardinality = .each,
});

const hosted_targets = rsql.Read(.{
    .sql = "SELECT c.content_id,c.byte_length,c.digest,c.private=0 AND c.form=0 AS public_text," ++
        "CASE WHEN c.content_id IN (?1,?9) THEN " ++ content_domain.Field.publicTextHead("c", 400) ++ " END AS prefix" ++
        content_domain.IdBatch(9).from,
    .Args = struct { t0: ?u64, t1: ?u64, t2: ?u64, t3: ?u64, t4: ?u64, t5: ?u64, t6: ?u64, t7: ?u64, pattern: ?u64 },
    .Row = struct { content_id: rsql.Positive, byte_length: u64, digest: [32]u8, public_text: bool, prefix: ?HostedPrefix },
    .cardinality = .each,
});

const HostedRead = struct {
    position: u64,
    presentation: *tool_presentation.ToolPresentation,
    action: *activity_facts.Item.HostedAction,
    decoded: *hosted_call.Row = undefined,
    at: u64 = 0,
    count: RowCount = .{},
    failed: bool = false,
    served: ServedTargets = .{},

    const ServedTargets = struct {
        action: *activity_facts.Item.HostedAction = undefined,
        ids: [activity_facts.Item.HostedAction.Targets.max_served]?u64 = @splat(null),
        pattern_id: ?u64 = null,
        target: HostedPrefix = .{},
        pattern: HostedPrefix = .{},
        failure: ?error{CorruptStore} = null,

        pub fn visit(read: *ServedTargets, row: *const hosted_targets.Row) bool {
            if (!row.public_text) {
                read.failure = error.CorruptStore;
                return false;
            }
            const id = row.content_id.get();
            const text: activity_facts.Item.HostedAction.Text = .{ .text = .{ .length = row.byte_length, .digest = row.digest } };
            for (read.ids, 0..) |target, i| if (id == target) {
                read.action.targets.list[i] = text;
                if (i == 0) read.target = row.prefix orelse .{};
            };
            if (id == read.pattern_id) {
                read.action.pattern = text;
                read.pattern = row.prefix orelse .{};
            }
            return true;
        }
    };

    fn queue(read: *HostedRead, a: anytype, session: []const u8, round: u8) void {
        if (round == 1) {
            readRow(a, hosted_call, .{ .session = session, .position = read.position }, read);
            return;
        }
        const ids = read.served.ids;
        a.readEach(hosted_targets, .{ .t0 = ids[0], .t1 = ids[1], .t2 = ids[2], .t3 = ids[3], .t4 = ids[4], .t5 = ids[5], .t6 = ids[6], .t7 = ids[7], .pattern = read.served.pattern_id }, ids.len + 1, &read.served);
    }

    pub fn visit(read: *HostedRead, row: *const hosted_call.Row) bool {
        return visitRow(read, row);
    }

    fn keep(read: *HostedRead, row: *const hosted_call.Row) error{CorruptStore}!void {
        if (!row.consistent) return error.CorruptStore;
        read.at = (row.resolved_at orelse return error.CorruptStore).get();
        read.failed = row.call_failed;
        const action = read.action;
        action.kind = std.enums.fromInt(hosted_action.HostedAction, row.hosted_action) orelse return error.CorruptStore;
        read.served.action = action;
        read.served.pattern_id = rsql.Positive.optional(row.pattern_content_id);
        if (row.pattern_content_id != null) action.pattern = .unavailable;
        for ([_]*const ?PartBytes{ &row.first_parts, &row.more_parts }, 0..) |page, index| {
            const bytes = if (page.*) |*value| value.slice() else continue;
            var parts: [packed_parts.capacity]packed_parts.Part = undefined;
            for (try packed_parts.decode(index, bytes, &parts)) |part| {
                if (part.array != 3 or part.ordinal != action.targets_total or part.ordinal >= hosted_action.max_targets) return error.CorruptStore;
                if (part.ordinal < read.served.ids.len) {
                    read.served.ids[action.targets.len] = part.extras_content_id;
                    action.targets.append(.unavailable) catch return error.CorruptStore;
                }
                action.targets_total += 1;
            }
        }
        if (action.kind == .none and (action.targets_total != 0 or action.pattern != null)) return error.CorruptStore;
    }

    fn finish(read: *const HostedRead) !void {
        if (read.served.failure) |err| return err;
        const line = tool_line.ofHosted(read.action.kind, read.served.target.slice(), read.served.pattern.slice());
        read.presentation.* = try tool_presentation.ToolPresentation.of(tool_presentation.Line.ofSaved(line.slice()), if (read.failed) .failed else .succeeded, .done, read.position);
    }

    fn content(read: *const HostedRead, field: u8) ?struct { id: u64, reference: content_value.Reference } {
        const served = read.action.targets.served();
        if (field < served.len) return .{ .id = read.served.ids[field] orelse return null, .reference = served[field].reference() orelse return null };
        if (field == served.len) if (read.action.pattern) |pattern| return .{ .id = read.served.pattern_id orelse return null, .reference = pattern.reference() orelse return null };
        return null;
    }
};

const page_session = rsql.Read(.{
    .sql = "SELECT head.model,head.permission_mode,session.revision,(SELECT state.next_position FROM session_state state WHERE state.session_ref=session.session_ref) AS next_position,head.compaction_trigger,head.output_reservation,head.reasoning_effort,session.created_at,session.provider,session.workspace,session.creator_ref," ++
        "EXISTS(SELECT 1 FROM model_output_item item @index(model_output_kind_history) WHERE item.session_ref=session.session_ref AND item.item_kind=1) AS has_reasoning " ++
        "FROM session" ++ rsql.headRevisionSql("session", "head") ++ "WHERE session.session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct {
        model: Bounded(model_capability.max_model_bytes),
        permission_mode: u1,
        revision: rsql.Positive,
        next_position: rsql.Positive,
        compaction_trigger: ?u64,
        output_reservation: ?u64,
        reasoning_effort: ?model_capability.ReasoningEffort,
        created_at: rsql.Positive,
        provider: connection.Name,
        workspace: *Bounded(workspace_path.max_bytes),
        creator_ref: ?Bounded(session_id.bytes),
        has_reasoning: bool,
    },
    .cardinality = .optional,
});

pub const ActivityPreview = struct {
    stored: ?content_domain.StoredContent = null,
    fields: [activity_facts.Item.HostedAction.Targets.max_served + 1]?content_domain.StoredContent = @splat(null),
    bytes: [100]u8 = undefined,
    reference: ?ContentReference = null,
    len: usize = 0,

    fn queue(entry: *ActivityPreview, read: *const ItemRead, r: anytype) !bool {
        entry.* = .{};
        const item = read.item;
        if (read.content) |body| entry.stored = .{ .content_id = body.id, .reference = body.value.identity() };
        if (item.value == .hosted_call) {
            var field: u8 = 0;
            var index: usize = 0;
            while (field < entry.fields.len) : (field += 1) {
                const piece = read.state.hosted.content(field) orelse continue;
                entry.fields[index] = .{ .content_id = piece.id, .reference = piece.reference };
                index += 1;
            }
        }
        const id = switch (item.value) {
            .call, .tool_result => name: {
                const call_data = if (item.value == .call) &read.state.call.proposal else &read.state.content.presentation.proposal;
                if (item.value == .call) entry.fields[1] = entry.stored;
                entry.reference = call_data.name orelse return false;
                entry.fields[0] = .{ .content_id = call_data.name_content_id, .reference = entry.reference.? };
                entry.len = @intCast(@min(entry.reference.?.length, activity_read.CallText.max_tool_bytes));
                break :name call_data.name_content_id;
            },
            else => text: {
                if (item.body() != .value or item.body().value != .text) return false;
                const content = read.content orelse return error.CorruptStore;
                entry.reference = item.body().value.text;
                entry.len = @intCast(@min(entry.reference.?.length, entry.bytes.len));
                break :text content.id;
            },
        };
        if (entry.len == 0) return false;
        try r.readRaw(id, 0, entry.bytes[0..entry.len]);
        return true;
    }

    fn verify(entry: *const ActivityPreview) !void {
        var check: content_domain.DigestCheck = .{};
        if (!check.absorb(entry.reference.?, 0, entry.bytes[0..entry.len])) return error.CorruptStore;
    }
};

pub const ActivityQuery = struct {
    pub const Ordinary = error{ SessionNotFound, InvalidCursor };

    pub const path: transition.Path = .activity;
    pub const max_statements = 2 * activity_read.ActivityPage.items + CallRows.max_operations + activity_facts.CallActivity.max_entries;
    pub const rounds = transition.rounds(.{
        .session = .{ .always, error.CorruptStore, .{ .{ page_session, error.SessionReadFailed }, .{ published_batch, error.ActivityReadFailed } } ++ report_domain.work_failures },
        .rows = .{ .paged, error.CorruptStore, read_failures },
        .earlier = .{ .branch, error.CorruptStore, read_failures },
        .publications = .{ .paged, error.CorruptStore, .{ .{ publications_forward, error.ActivityReadFailed }, .{ publications_backward, error.ActivityReadFailed }, .{ occupied_forward, error.ActivityReadFailed }, .{ occupied_backward, error.ActivityReadFailed } } },
        .work = .{ .paged, error.CorruptStore, report_domain.report_failures },
        .reasoning = .{ .paged, error.CorruptStore, read_failures },
        .items = .{ .paged, error.CorruptStore, read_failures },
        .preview = .{.raw},
    });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .none;
    pub const begin: ?rounds.At = null;
    pub const Result = void;
    const Round = transition.Round(ActivityQuery);
    const Next = transition.Next(ActivityQuery);
    const capacity = activity_read.ActivityPage.items + 1;
    pub const Scratch = struct {
        session: page_session.Row = undefined,
        found: store_access.Found = undefined,
        guard: activity_sequence_guard.Result = undefined,
        work: report_domain.WorkRead,
        window: activity_window.Window = undefined,
        lower: u64 = 0,
        rows: Collected(ActivityPageRow, capacity) = .{},
        projection: activity_window.Projection = undefined,
        publication_failure: ?error{CorruptStore} = null,
        seeking: bool = false,
        ahead: occupied_forward.Result = null,
        behind: occupied_backward.Result = null,
        decoded: PublicationRow = undefined,
        batch: published_batch.Result = null,
        results: published_results.Args.Buffer = .{},
        at: [capacity]ItemAt = undefined,
        missing: missing_assistant_entry.Result = null,
        calls: CallRows = undefined,
        waiting: QueuedMessages = .{},
        items: Items = undefined,

        pub fn visit(s: *Scratch, row: *const PublicationRow) bool {
            return s.include(row) catch {
                s.publication_failure = error.CorruptStore;
                return false;
            };
        }

        fn include(s: *Scratch, row: *const PublicationRow) !bool {
            if (!try row.visible()) return true;
            return s.projection.visit(.{ .position = row.position, .ordinal = row.ordinal, .steps = row.steps orelse return error.CorruptStore, .at = row.at });
        }
    };

    io: std.Io,
    item_reads: *ActivityItemReads,
    request: *const activity_read.ActivityPage,
    page: *activity_facts.Page,
    scratch: *Scratch,
    scan: ReasoningScan.Storage = .{},
    details: ?*Details = null,
    previews: ?[]ActivityPreview = null,
    next_preview: usize = 0,

    pub fn restart(t: *ActivityQuery) void {
        t.deinit();
        t.* = .{ .io = t.io, .item_reads = t.item_reads, .request = t.request, .page = t.page, .scratch = t.scratch, .previews = t.previews };
    }

    pub fn deinit(t: *ActivityQuery) void {
        t.scan.deinit();
        if (t.details) |details| std.heap.page_allocator.destroy(details);
    }

    pub fn step(t: *ActivityQuery, r: *Round, ran: ?rounds.At) !Next {
        const s = t.scratch;
        const request = t.request;
        const page = t.page;
        const session = request.session.slice();
        switch (ran orelse {
            page.* = .{ .end = 0, .direction = request.direction, .work = .{ .workspace = .{ .len = 0 } } };
            s.* = .{ .work = .{ .session = session } };
            s.session.workspace = &page.work.workspace;
            r.readInto(page_session, .{ .session = session }, &s.session, &s.found);
            if (request.view != .raw and request.ordinal != null) r.read(published_batch, .{ .session = session, .position = request.position }, &s.batch);
            r.read(activity_sequence_guard, .{ .session = session }, &s.guard);
            _ = s.work.queue(r);
            return .{ .round = .session };
        }) {
            .session => return t.queueRows(r),
            .rows => {
                if (request.ordinal != null and s.batch == null and try t.cursor(r)) return .{ .round = .rows };
                if (request.view != .raw) {
                    s.projection = .start(s.window, request, page);
                    return t.queuePublications(r);
                }
                if (s.lower > 1 and s.rows.len <= request.limit) {
                    s.rows.len = 0;
                    t.backward(r, 0);
                    return .{ .round = .earlier };
                }
            },
            .publications => if (s.seeking) {
                const found = switch (s.window.direction) {
                    .forward => if (s.ahead) |row| nearest(true, row) else null,
                    .backward => if (s.behind) |row| nearest(false, row) else null,
                };
                if (s.projection.seek(found)) return t.queuePublications(r);
            } else {
                if (s.publication_failure) |err| return err;
                switch (s.projection.advance()) {
                    .done => {},
                    .read => return t.queuePublications(r),
                    .seek => return t.queueOccupied(r),
                }
            },
            .earlier, .work => {},
            .reasoning => return t.merge(r),
            .items => {
                const round = s.items.round;
                const more = try s.items.advance(r, &t.scan);
                if (round == 2) {
                    t.details = try s.items.queueDetails(r, page.items[0..page.count]);
                    if (t.details != null) return .{ .round = .items };
                }
                if (more) return .{ .round = .items };
                if (t.details) |details| attachActionDetails(page.items[0..page.count], details.results.slice());
                try t.finish();
                return t.preview(r);
            },
            .preview => {
                try t.previews.?[t.next_preview - 1].verify();
                return t.preview(r);
            },
        }
        try s.work.advance();
        if (s.work.queue(r)) return .{ .round = .work };
        page.work.work = try s.work.work(s.session.created_at.get(), std.math.cast(u64, try store_core.readUnixMilliseconds(t.io)) orelse return error.IntegerOutOfRange);
        if (request.view != .raw) {
            const selection = s.projection.selection();
            for (selection.items, s.at[0..page.count]) |row, *item| item.* = .{ .position = row.key.position, .ordinal = row.key.ordinal, .publication_at = row.publication_at };
            return t.hydrate(r, selection.continuation);
        }
        for (s.rows.slice(), s.at[0..s.rows.len]) |row, *item| item.* = .{ .position = row.position.get(), .ordinal = row.ordinal };
        const start = s.window.start;
        if (s.session.has_reasoning and request.kinds.contains(.reasoning)) {
            const merged = try t.scan.obtain();
            merged.* = .{ .items = s.at[0 .. @as(usize, request.limit) + 1], .count = s.rows.len, .forward = s.window.direction == .forward };
            if (merged.forward) {
                merged.start(session, .{ .position = start.position, .ordinal = start.ordinal + 1 }, .{ .position = page.end, .ordinal = std.math.maxInt(i64) });
            } else if (start.position != 0) {
                const upper: ReasoningScan.Cursor = if (start.ordinal == 0)
                    .{ .position = start.position - 1, .ordinal = std.math.maxInt(i64) }
                else
                    .{ .position = start.position, .ordinal = start.ordinal - 1 };
                merged.start(session, .{ .position = 1, .ordinal = 0 }, upper);
            } else return t.queueItems(r, s.rows.len);
            return t.merge(r);
        }
        return t.queueItems(r, s.rows.len);
    }

    fn queuePublications(t: *ActivityQuery, r: *Round) Next {
        const s = t.scratch;
        s.seeking = false;
        const band = s.projection.band;
        const args: PublicationArgs = .{ .session = t.request.session.slice(), .lower = band.lower, .upper = band.upper };
        switch (s.window.direction) {
            .forward => r.readEach(publications_forward, args, s.projection.width, s),
            .backward => r.readEach(publications_backward, args, s.projection.width, s),
        }
        return .{ .round = .publications };
    }

    fn queueOccupied(t: *ActivityQuery, r: *Round) Next {
        const s = t.scratch;
        s.seeking = true;
        const band = s.projection.band;
        const args: PublicationArgs = .{ .session = t.request.session.slice(), .lower = band.lower, .upper = band.upper };
        switch (s.window.direction) {
            .forward => r.read(occupied_forward, args, &s.ahead),
            .backward => r.read(occupied_backward, args, &s.behind),
        }
        return .{ .round = .publications };
    }

    fn cursor(t: *ActivityQuery, r: *Round) !bool {
        return t.scratch.items.advance(r, &t.scan) catch |err| switch (err) {
            error.ContentNotFound => error.InvalidCursor,
            else => err,
        };
    }

    fn queueRows(t: *ActivityQuery, r: *Round) !Next {
        const s = t.scratch;
        const request = t.request;
        const session = request.session.slice();
        if (!s.found.get()) return error.SessionNotFound;
        try s.work.advance();
        if (s.session.compaction_trigger == @as(?u64, 0)) return error.CorruptStore;
        s.window = try .of(request, s.session.next_position.get());
        if (s.guard != null) return error.CorruptStore;
        t.page.end = s.window.end;
        const start = s.window.start;
        if (request.view == .raw and !request.kinds.eql(.initOne(.reasoning))) switch (s.window.direction) {
            .forward => r.readEach(activity_forward, .{ .session = session, .end = t.page.end, .position = start.position, .ordinal = start.ordinal, .kinds = activityKinds(request.kinds) }, request.limit + 1, &s.rows),
            .backward => {
                if (request.kinds.eql(.full)) s.lower = start.position -| (2 * t.page.items.len);
                t.backward(r, s.lower);
            },
        };
        _ = s.work.queue(r);
        if (s.batch) |batch| {
            const calls = batch.calls orelse return error.CorruptStore;
            if (request.ordinal.? == 0 or request.ordinal.? > calls) return error.InvalidCursor;
        } else if (request.ordinal) |ordinal| {
            try s.items.start(t.item_reads, session, t.page.end, &.{.{ .position = request.position, .ordinal = ordinal }}, t.page.items[0..1], null);
            _ = try t.cursor(r);
        }
        return .{ .round = .rows };
    }

    fn backward(t: *ActivityQuery, r: *Round, lower: u64) void {
        const start = t.scratch.window.start;
        const request = t.request;
        r.readEach(activity_backward, .{ .session = request.session.slice(), .position = start.position, .ordinal = start.ordinal, .kinds = activityKinds(request.kinds), .lower = lower }, request.limit + 1, &t.scratch.rows);
    }

    fn merge(t: *ActivityQuery, r: *Round) !Next {
        const merged = t.scan.value.?;
        if (try merged.advance(r)) return .{ .round = .reasoning };
        return t.queueItems(r, merged.count);
    }

    fn queueItems(t: *ActivityQuery, r: *Round, count: usize) !Next {
        const s = t.scratch;
        const page = t.page;
        const request = t.request;
        page.count = @min(count, request.limit);
        page.more = count > request.limit;
        return t.hydrate(r, if (page.more) .{ .position = s.at[page.count - 1].position, .ordinal = s.at[page.count - 1].ordinal } else null);
    }

    fn hydrate(t: *ActivityQuery, r: *Round, boundary: ?activity_facts.Search.Cursor) !Next {
        const s = t.scratch;
        const page = t.page;
        const request = t.request;
        const session = request.session.slice();
        const tail = s.window.tail(boundary);
        page.aggregates = .{ .as_of = tail.aggregates_at };
        const through_position = request.view == .grouped or (request.view == .expanded and tail.aggregates_ordinal == null);
        s.calls = .{ .activity = &page.aggregates.?.call_activity, .args = .{ .session = session, .position = tail.aggregates_at, .ordinal = tail.aggregates_ordinal, .first = tail.aggregates_at + @intFromBool(through_position) } };
        if (tail.assistants) |range| r.read(missing_assistant_entry, .{ .session = session, .lower = range.lower, .upper = range.upper }, &s.missing);
        if (request.kinds.eql(.full)) {
            r.readEach(call_activity, s.calls.args, std.math.maxInt(u64), &s.calls);
            r.readEach(queued, .{ .session = session, .position = tail.aggregates_at }, std.math.maxInt(u64), &s.waiting);
        }
        try s.items.start(t.item_reads, session, page.end, s.at[0..page.count], page.items[0..page.count], &s.calls);
        if (request.view != .raw) try s.items.queuePublished(r, s.at[0..page.count], &s.results);
        _ = try s.items.advance(r, &t.scan);
        return .{ .round = .items };
    }

    fn preview(t: *ActivityQuery, r: *Round) !Next {
        const output = t.previews orelse return .{ .done = {} };
        while (t.next_preview < t.page.count) {
            const i = t.next_preview;
            t.next_preview += 1;
            const entry = &output[i];
            if (!try entry.queue(&t.scratch.items.reads[i], r)) continue;
            return .{ .round = .preview };
        }
        return .{ .done = {} };
    }

    fn finish(t: *ActivityQuery) !void {
        const s = t.scratch;
        const page = t.page;
        if (s.missing != null) return error.CorruptStore;
        if (t.request.kinds.eql(.full)) {
            const aggregates = &page.aggregates.?;
            aggregates.queued = s.waiting.queued;
            if (s.waiting.queued.count != 0) aggregates.queued.newest_content = try content_parts.publicAvailable(try s.waiting.newest, .{ .message = s.waiting.queued.newest_admission });
        } else page.aggregates = null;
        page.work.revision = s.session.revision.get();
        page.work.creator = s.session.creator_ref;
    }
};

pub const activity_search_budget = 8 * 1024 * 1024;

const session_birth = @import("command.zig").session_birth;

pub const activity_failures = .{ .{ session_birth, error.SessionReadFailed }, .{ page_session, error.SessionReadFailed }, .{ activity_sequence_guard, error.StatementFailed } } ++ read_failures;

pub const ActivitySearchState = struct {
    pub const Outlines = struct {
        items: *@FieldType(activity_facts.Page, "items"),
        previews: *[activity_read.ActivityPage.items]ActivityPreview,
    };

    request: *const activity_read.ActivitySearch,
    out: *activity_facts.Search,
    outlines: ?Outlines = null,
    session: page_session.Row = undefined,
    workspace: Bounded(workspace_path.max_bytes) = undefined,
    found: store_access.Found = undefined,
    rows: Collected(ActivityPageRow, 17) = .{},
    index: usize = 0,
    position: u64 = undefined,
    ordinal: u64 = undefined,
    missing: missing_assistant_entry.Result = null,
    older_missing: missing_assistant_entry.Result = null,
    budget: usize = activity_search_budget,
    read_bytes: usize = 0,
    buffer: [content_domain.Windows.max_bytes]u8 = undefined,
    windows: content_domain.Windows = undefined,
    fields: [activity_facts.Item.HostedAction.Targets.max_served + 1]content_domain.StoredContent = undefined,
    count: usize = 0,
    next: usize = 0,
    matcher: word_search.Matcher = undefined,
    hits: [3]activity_facts.Search.Hit = undefined,
    hit_count: usize = 0,
    cursor: content_parts.Cursor = undefined,
    part: ?u32 = null,
    report_line: [outcome_code.max_report_bytes]u8 = undefined,
};

pub const ActivityRead = struct {
    pub const Step = enum { rows, raw, done };
    pub const EntryView = union(enum) { full: *ActivityPreview, diagnostic };
    pub const Input = union(enum) {
        search: *ActivitySearchState,
        entry: struct { request: *const activity_read.ReadActivityContent, view: EntryView, birth: session_birth.Result = null },
        body: struct { request: *const activity_read.ReadActivityContent, result: ActivityBody = undefined },
    };
    input: Input,
    scan: ReasoningScan.Storage = .{},
    items: Items = undefined,
    item: activity_facts.Item = undefined,
    details: ?*Details = null,
    guard: activity_sequence_guard.Result = null,
    phase: enum { start, session, cursor, fetch, rows, item, fields, parts, window, complete, preview, missing } = .start,
    end: u64 = std.math.maxInt(i64),

    pub fn validate(t: *const ActivityRead) !void {
        switch (t.input) {
            .search => |search| try search.request.validate(),
            inline .entry, .body => |input| {
                const request = input.request;
                if (request.position == 0 or request.position > std.math.maxInt(i64) or request.ordinal > std.math.maxInt(i64)) return error.ContentNotFound;
            },
        }
    }

    pub fn deinit(t: *ActivityRead) void {
        t.scan.deinit();
        if (t.details) |details| std.heap.page_allocator.destroy(details);
    }

    pub fn restart(t: *ActivityRead) void {
        t.deinit();
        switch (t.input) {
            .search => |s| s.* = .{ .request = s.request, .out = s.out, .outlines = s.outlines },
            .body, .entry => {},
        }
        t.* = .{ .input = t.input };
    }

    pub fn step(t: *ActivityRead, scratch: *ActivityItemReads, r: anytype) !Step {
        const session = switch (t.input) {
            inline else => |input| input.request.session.slice(),
        };
        if (t.phase == .start) {
            t.phase = .session;
            switch (t.input) {
                .search => |s| {
                    s.out.count = 0;
                    s.out.next = null;
                    s.session.workspace = &s.workspace;
                    r.readInto(page_session, .{ .session = session }, &s.session, &s.found);
                },
                .entry => |*entry| r.read(session_birth, .{ .session = session }, &entry.birth),
                .body => {},
            }
            r.read(activity_sequence_guard, .{ .session = session }, &t.guard);
            return .rows;
        }
        if (t.input != .search) {
            switch (t.phase) {
                .session => {
                    if (t.input == .entry and t.input.entry.birth == null) return error.SessionNotFound;
                    if (t.guard != null) return error.CorruptStore;
                    const address = if (t.input == .entry) t.input.entry.request else t.input.body.request;
                    try t.startItem(scratch, session, .{ .position = address.position, .ordinal = address.ordinal, .field = address.field });
                    t.phase = .item;
                },
                .item => {},
                .preview => {
                    try t.input.entry.view.full.verify();
                    return .done;
                },
                .complete => {
                    attachActionDetails((&t.item)[0..1], t.details.?.results.slice());
                    return .done;
                },
                else => unreachable,
            }
            if (try t.items.advance(r, &t.scan)) return .rows;
            const next = try t.projectExact(r);
            switch (next) {
                .raw => t.phase = .preview,
                .rows => t.phase = .complete,
                .done => {},
            }
            return next;
        }
        const s = t.input.search;
        const request = s.request;
        const out = s.out;
        const lower: u64 = while (true) switch (t.phase) {
            .start => unreachable,
            .session => {
                if (!s.found.get()) return error.SessionNotFound;
                if (t.guard != null or s.session.compaction_trigger == @as(?u64, 0)) return error.CorruptStore;
                t.end = s.session.next_position.get() - 1;
                s.position = request.before_position orelse t.end;
                if (s.position > t.end) return error.InvalidCursor;
                s.ordinal = request.before_ordinal orelse if (request.before_position == null) @as(u64, std.math.maxInt(i64)) else 0;
                if (request.before_ordinal == null) {
                    t.phase = .fetch;
                    continue;
                }
                try t.startItem(scratch, session, .{ .position = s.position, .ordinal = s.ordinal });
                t.phase = .cursor;
            },
            .cursor => {
                if (t.items.advance(r, &t.scan) catch |err| return if (err == error.ContentNotFound) error.InvalidCursor else err) return .rows;
                t.phase = .fetch;
            },
            .fetch => {
                t.phase = .rows;
                return t.queueRows(r);
            },
            .rows => {
                if (s.index == 16 and s.rows.len > 16) {
                    t.phase = .fetch;
                    continue;
                }
                if (s.index == s.rows.len) break 0;
                const row = s.rows.items[s.index];
                try t.startItem(scratch, session, .{ .position = row.position.get(), .ordinal = row.ordinal });
                t.phase = .item;
            },
            .item => {
                if (try t.items.advance(r, &t.scan)) return .rows;
                switch (t.project(request)) {
                    .budget => break s.position,
                    .parts => t.phase = .parts,
                    .fields => t.phase = .fields,
                }
            },
            .fields => {
                t.phase = .window;
                if (try t.queueField(r)) return .raw;
                t.collect();
                t.phase = if (s.part != null) .parts else .complete;
            },
            .parts => switch (try s.cursor.step(r)) {
                .raw => return .raw,
                .rows => return .rows,
                .certified => {},
                .part => |part| {
                    if (part.kind != .text) continue;
                    if (s.budget != 0 and s.hit_count < s.hits.len) {
                        s.matcher.init(request.query.slice());
                        s.part = part.ordinal;
                        s.count = 0;
                        s.next = 0;
                        t.add(part.content_id, part.reference);
                        t.phase = .fields;
                    } else t.phase = .complete;
                },
                .done => t.phase = .complete,
            },
            .window => {
                const bytes = try s.windows.window();
                s.read_bytes += bytes.len;
                s.matcher.feed(bytes);
                s.budget -= bytes.len;
                if (try s.windows.nextWithin(r, s.budget)) return .raw;
                t.phase = .fields;
            },
            .complete, .preview => {
                if (t.phase == .preview) {
                    try s.outlines.?.previews[out.count].verify();
                } else if (try t.queuePreview(r)) {
                    t.phase = .preview;
                    return .raw;
                }
                if (t.completeItem()) break s.position;
                t.phase = .rows;
            },
            .missing => return if (s.missing != null) error.CorruptStore else t.finish(),
        };
        const upper = if (request.before_position) |before| before - @intFromBool((request.before_ordinal orelse 0) == 0) else t.end;
        if (!request.kinds.contains(.assistant) or lower > upper) return t.finish();
        t.phase = .missing;
        r.read(missing_assistant_entry, .{ .session = session, .lower = lower, .upper = upper }, &s.missing);
        if (lower > 1 and s.index == s.rows.len) {
            r.read(missing_assistant_entry, .{ .session = session, .lower = 1, .upper = lower - 1 }, &s.older_missing);
        }
        return .rows;
    }

    fn projectExact(t: *ActivityRead, r: anytype) !Step {
        switch (t.input) {
            .body => |*body| body.result = try projectedBody(body.request, &t.item, t.items.reads[0].projected()),
            .entry => |entry| switch (entry.view) {
                .full => |preview| if (try preview.queue(&t.items.reads[0], r)) return .raw,
                .diagnostic => {
                    t.details = try t.items.queueDetails(r, (&t.item)[0..1]);
                    if (t.details != null) return .rows;
                },
            },
            .search => unreachable,
        }
        return .done;
    }

    fn project(t: *ActivityRead, request: *const activity_read.ActivitySearch) enum { fields, parts, budget } {
        const s = t.input.search;
        s.hit_count = 0;
        s.count = 0;
        s.next = 0;
        s.part = null;
        s.matcher.init(request.query.slice());
        const read = &t.items.reads[0];
        switch (t.item.body()) {
            .none, .unavailable => {},
            .call => {
                const call = &read.state.call.proposal;
                if (call.name) |name| t.add(call.name_content_id, name);
                if (call.arguments) |args| t.add(call.arguments_content_id, args);
            },
            .hosted => {
                for (0..s.fields.len) |i| if (read.state.hosted.content(@intCast(i))) |field| {
                    t.add(field.id, field.reference);
                };
            },
            .report => |report| {
                const line = report.joined(&s.report_line);
                const searched = line[0..@min(line.len, s.budget)];
                s.matcher.feed(searched);
                s.budget -= searched.len;
            },
            .value => if (read.content) |content| switch (content.value) {
                .text => |reference| t.add(content.id, reference),
                .parts => |value| {
                    if (value.identity.length > s.budget) {
                        return .budget;
                    }
                    s.budget -= @intCast(value.identity.length);
                    s.cursor.init(.{ .content_id = content.id, .reference = .{ .parts = value.identity } });
                    return .parts;
                },
            },
        }
        return .fields;
    }

    fn startItem(t: *ActivityRead, scratch: *ActivityItemReads, session: []const u8, at: ItemAt) !void {
        try t.items.start(scratch, session, t.end, &.{at}, (&t.item)[0..1], null);
    }

    fn queueRows(t: *ActivityRead, r: anytype) Step {
        const s = t.input.search;
        const request = s.request;
        const kinds = activityKinds(request.kinds) & activityKinds(activity_read.ActivitySearch.searchable);
        s.index = 0;
        s.rows.len = 0;
        r.readEach(activity_backward, .{ .session = request.session.slice(), .position = s.position, .ordinal = s.ordinal, .kinds = kinds, .lower = 0 }, 17, &s.rows);
        return .rows;
    }

    fn add(t: *ActivityRead, id: u64, reference: ContentReference) void {
        const s = t.input.search;
        s.fields[s.count] = .{ .content_id = id, .reference = reference };
        s.count += 1;
    }

    fn queueField(t: *ActivityRead, r: anytype) !bool {
        const s = t.input.search;
        while (s.next < s.count and s.budget != 0) {
            if (s.next != 0) s.matcher.feed("\n");
            const field = s.fields[s.next];
            s.next += 1;
            s.windows = .{ .content_id = field.content_id, .reference = field.reference, .buffer = &s.buffer };
            if (try s.windows.nextWithin(r, s.budget)) return true;
        }
        return false;
    }

    fn collect(t: *ActivityRead) void {
        const s = t.input.search;
        for (s.matcher.finishHits()) |*hit| {
            if (s.hit_count == s.hits.len) return;
            s.hits[s.hit_count] = .{ .snippet = hit.snippet, .offset = hit.offset, .length = hit.length, .part = s.part };
            s.hit_count += 1;
        }
    }

    fn queuePreview(t: *ActivityRead, r: anytype) !bool {
        const s = t.input.search;
        const outlines = s.outlines orelse return false;
        if (s.hit_count == 0) return false;
        outlines.items[s.out.count] = t.item;
        return outlines.previews[s.out.count].queue(&t.items.reads[0], r);
    }

    fn completeItem(t: *ActivityRead) bool {
        const s = t.input.search;
        const out = s.out;
        const row = s.rows.items[s.index];
        s.position = row.position.get();
        s.ordinal = row.ordinal;
        s.index += 1;
        if (s.hit_count != 0) {
            const item = &out.items[out.count];
            item.position = s.position;
            item.ordinal = s.ordinal;
            item.kind = std.meta.stringToEnum(activity_facts.Item.Kind, @tagName(t.item.value)).?;
            item.count = s.hit_count;
            @memcpy(item.hits[0..item.count], s.hits[0..item.count]);
            out.count += 1;
        }
        return s.budget == 0 or out.count == s.request.limit;
    }

    fn finish(t: *ActivityRead) Step {
        const s = t.input.search;
        if (s.index < s.rows.len or s.older_missing != null) s.out.next = .{ .position = s.position, .ordinal = s.ordinal };
        return .done;
    }
};

fn fieldReference(field: activity_read.ProposalFieldReference) ContentReference {
    return .{ .length = field.length, .digest = field.digest };
}

const ActivityPageRow = struct { position: rsql.Positive, ordinal: u64, kind: u8 };

const ItemAt = struct {
    position: u64,
    ordinal: u64,
    field: u8 = 0,
    reasoning: ?Reasoning = null,
    publication_at: ?u64 = null,

    const Reasoning = struct { resolved_at: u64, id: u64, value: activity_facts.Item.Reasoning };
};

const candidate_operations = "FROM ops LEFT JOIN model_call op ON op.operation_id=ops.operation_id AND op.session_ref=?1 AND " ++ store_schema.resolutionIs("op.resolution_code", .tool_proposals) ++ " ";

const call_candidates_sql = "ops AS (SELECT parent_operation_id AS operation_id FROM action_operation WHERE resolved_at IS NULL AND session_ref=?1 AND background_position IS NULL " ++
    "UNION SELECT operation_id FROM model_output_item @index(model_output_call_acceptance) WHERE session_ref=?1 AND acceptance_position>=?4 AND call_ordinal IS NOT NULL " ++
    "UNION SELECT parent_operation_id FROM action_operation @index(action_operation_acceptance) WHERE session_ref=?1 AND acceptance_position>=?4 AND background_position IS NULL UNION SELECT parent_operation_id FROM action_operation @index(action_operation_background) WHERE session_ref=?1 AND background_position>=?4), " ++
    "tool_groups AS (SELECT op.operation_id,max(" ++ rules.render(tool_fulfillment.position("tool_call", "action")) ++ ") AS position " ++
    candidate_operations ++ "LEFT JOIN model_output_item tool_call @index(model_output_compaction_anchor) ON tool_call.operation_id=op.operation_id AND tool_call.item_kind=3 " ++
    "LEFT JOIN action_operation action ON action.parent_operation_id=tool_call.operation_id AND action.call_ordinal=tool_call.call_ordinal " ++
    "WHERE @same(op.operation_id,ops.operation_id)" ++
    " AND " ++ callsWrittenSql("op.operation_id", "op.session_ref") ++ " GROUP BY op.operation_id " ++
    "HAVING count(" ++ rules.render(tool_fulfillment.position("tool_call", "action")) ++ ")=count(*) " ++
    "AND count(" ++ rules.render(tool_fulfillment.content("tool_call", "action")) ++ ")=count(*)), " ++
    "candidates AS (SELECT op.operation_id,tool_call.call_ordinal,tool_groups.position " ++ candidate_operations ++
    "LEFT JOIN model_output_item tool_call ON tool_call.operation_id=op.operation_id AND tool_call.item_kind=3 " ++
    "LEFT JOIN tool_groups ON tool_groups.operation_id=op.operation_id WHERE @same(op.operation_id,ops.operation_id) " ++
    "AND (tool_groups.position IS NULL OR tool_groups.position>?2 OR (tool_groups.position=?2 AND ?3 IS NOT NULL AND tool_call.call_ordinal+1>?3)))";

const CallArgs = struct { session: []const u8, position: u64, ordinal: ?u64, first: u64 };
const CallRow = struct { operation_id: rsql.Positive, call_ordinal: u64, position: ?rsql.Positive };

const call_activity = rsql.Read(.{
    .loop_debt = true,
    .sql = "WITH " ++ call_candidates_sql ++ " SELECT operation_id,call_ordinal,position FROM candidates ORDER BY operation_id DESC,call_ordinal DESC",
    .Args = CallArgs,
    .Row = CallRow,
    .cardinality = .each,
    .compound = true,
});

const call_outcomes = ToolOutcome(call_candidates_sql ++ ", ", "SELECT DISTINCT operation_id," ++ expectedCallsSql("candidates.operation_id") ++ " FROM candidates", CallArgs, true);

const CallRows = struct {
    activity: *activity_facts.CallActivity,
    args: CallArgs,
    operations: [max_operations]u64 = undefined,
    operation_count: usize = 0,
    check: ToolOutcomeCheck = .{},
    presentations: [@typeInfo(@FieldType(activity_facts.CallActivity, "entries")).array.len]PresentationRead = undefined,

    const max_operations = 32;

    pub fn visit(rows: *CallRows, row: *const CallRow) bool {
        const operation = row.operation_id.get();
        const held = @min(rows.operation_count, max_operations);
        if (held == 0 or rows.operations[held - 1] != operation) {
            if (rows.operation_count < max_operations) rows.operations[rows.operation_count] = operation;
            if (rows.operation_count <= max_operations) rows.operation_count += 1;
        }
        const activity = rows.activity;
        activity.total += 1;
        if (activity.count < activity.entries.len) {
            const entry = &activity.entries[activity.count];
            entry.* = .{ .operation = operation, .ordinal = row.call_ordinal, .presentation = PresentationRead.unread(optionalPositive(row.position)) };
            activity.count += 1;
        }
        return true;
    }

    fn presentAscending(rows: *CallRows) void {
        const kept = rows.activity.entries[0..rows.activity.count];
        std.mem.reverse(activity_facts.CallActivity.Entry, kept);
        for (kept, rows.presentations[0..kept.len]) |*entry, *presentation|
            presentation.* = .init(entry.operation, entry.ordinal, entry.presentation.publication_position, &entry.presentation);
    }

    fn queue(rows: *CallRows, a: anytype, round: u8) bool {
        const kept = rows.presentations[0..rows.activity.count];
        switch (round) {
            1 => {
                rows.presentAscending();
                if (rows.operation_count > max_operations)
                    a.readEach(call_outcomes, rows.args, std.math.maxInt(u64), &rows.check)
                else for (rows.operations[0..rows.operation_count]) |operation|
                    a.readEach(operation_outcome, .{ .operation = operation }, std.math.maxInt(u64), &rows.check);
                for (kept) |*presentation| presentation.queue(a);
            },
            2 => for (kept) |*presentation| presentation.queueProposal(a),
            else => return false,
        }
        return kept.len != 0;
    }

    fn take(rows: *CallRows, round: u8) !void {
        const kept = rows.presentations[0..rows.activity.count];
        switch (round) {
            1 => {
                try rows.check.finish();
                for (kept) |*presentation| try presentation.checkCall();
            },
            2 => for (kept) |*presentation| try presentation.finish(),
            else => {},
        }
    }
};

pub const QueuedMessages = struct {
    queued: activity_facts.Queued = .{},
    newest: error{CorruptStore}!content_domain.Field = .unavailable,

    pub fn visit(messages: *QueuedMessages, row: *const queued.Row) bool {
        if (messages.queued.count == 0) {
            messages.queued.newest_admission = row.admission_id.get();
            messages.queued.newest_position = row.admission_position.get();
            messages.newest = content_domain.Field.of(row, "c");
        }
        messages.queued.count += 1;
        messages.queued.oldest_position = row.admission_position.get();
        return true;
    }
};

const peer_label = rsql.Read(.{
    .sql = "SELECT label FROM session WHERE session_ref=?1",
    .Args = struct { session: SessionText },
    .Row = struct { label: ?Bounded(tool_presentation.max_label_bytes) },
    .cardinality = .each,
});

const activity_message = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT m.command_key,m.turn_id,m.content_id," ++
        "EXISTS(SELECT 1 FROM conversation_entry e WHERE e.session_ref=m.session_ref AND e.source_admission_id=m.admission_id AND e.session_position<=?2) AS applied," ++
        "EXISTS(SELECT 1 FROM command s WHERE s.session_ref=m.session_ref AND s.admission_cutoff>=m.admission_id AND s.stop_position<=?2 AND s.kind>0) AS excluded," ++
        rules.render(sourced_input.consistent("m", "c")) ++ " " ++
        "AND (m.turn_id IS NULL OR (t.session_ref=m.session_ref AND EXISTS(SELECT 1 FROM conversation_entry e " ++
        "WHERE e.source_admission_id=m.admission_id AND e.session_ref=m.session_ref AND e.turn_id=m.turn_id AND e.content_id=m.content_id))) AS consistent," ++
        "m.admitted_at,m.source_kind,m.sender_session_ref," ++ rules.render(sourced_input.actionId("m")) ++ " AS source_action_id FROM admission m " ++
        "LEFT JOIN command c ON c.command_key=m.command_key LEFT JOIN turn t ON t.turn_id=m.turn_id " ++
        "WHERE m.session_ref=?1 AND m.admission_id=?3 AND m.source_kind IS NOT NULL",
    .Args = struct { session: []const u8, end: u64, admission: u64 },
    .Row = struct {
        command_key: Bounded(idempotency_key.max_bytes),
        turn_id: ?rsql.Positive,
        content_id: rsql.Positive,
        applied: bool,
        excluded: bool,
        consistent: bool,
        admitted_at: rsql.Positive,
        source_kind: u8,
        sender_session_ref: ?SessionText,
        source_action_id: ?rsql.Positive,
    },
    .cardinality = .each,
});

const approval_request = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT action.session_ref,action.parent_operation_id AS operation,action.call_ordinal,op.resolved_at,c.session_position FROM action_operation action " ++
        "JOIN model_output_item c ON c.operation_id=action.parent_operation_id AND c.call_ordinal=action.call_ordinal " ++
        "JOIN model_call op ON op.operation_id=action.parent_operation_id AND op.session_ref=action.session_ref WHERE action.action_id=?1 AND action.approval_position IS NOT NULL AND (action.session_ref=?2 OR EXISTS(SELECT 1 FROM session_inbox f WHERE f.target_ref=?2 AND f.kind='approval' AND f.source_id=action.action_id AND f.source_ref=action.session_ref))",
    .Args = struct { action: u64, session: []const u8 },
    .Row = struct { session_ref: SessionText, operation: rsql.Positive, call_ordinal: u64, resolved_at: rsql.Positive, session_position: rsql.Positive },
    .cardinality = .optional,
});

const session_change = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT r.revision,CASE WHEN r.change_position=?2 THEN r.changed_fields END AS changed_fields,CASE WHEN r.change_position=?2 THEN r.changed_at ELSE r.refused_at END AS changed_at," ++
        "CASE WHEN r.refused_position=?2 THEN g.refusal_report END AS report,r.provider " ++
        "FROM session_revision r LEFT JOIN model_call g ON g.operation_id=r.refused_operation_id AND g.session_ref=r.session_ref " ++
        "WHERE r.session_ref=?1 AND (r.change_position=?2 OR r.refused_position=?2 AND ?3=0)",
    .Args = struct { session: []const u8, position: u64, ordinal: u64 },
    .Row = struct { revision: rsql.Positive, changed_fields: ?u64, changed_at: rsql.Positive, report: ?Bounded(failure_report.json.max_bytes), provider: *?connection.Name },
    .cardinality = .optional,
});

fn changedField(changed_fields: ?u64, ordinal: u64) error{CorruptStore}!session_settings.SessionField {
    var fields = changed_fields orelse return .reasoning_effort_refused;
    var rank: u64 = 0;
    while (fields != 0) : (fields &= fields - 1) {
        if (rank == ordinal) return std.enums.fromInt(session_settings.SessionField, @ctz(fields)) orelse error.CorruptStore;
        rank += 1;
    }
    return error.CorruptStore;
}

test "a changed-fields mask names its settings lowest tag first, and no mask names the effort refusal" {
    const mask = @as(u64, 1) << @backingInt(session_settings.SessionField.model) | @as(u64, 1) << @backingInt(session_settings.SessionField.label);
    try std.testing.expectEqual(session_settings.SessionField.model, try changedField(mask, 0));
    try std.testing.expectEqual(session_settings.SessionField.label, try changedField(mask, 1));
    try std.testing.expectError(error.CorruptStore, changedField(mask, 2));
    try std.testing.expectEqual(session_settings.SessionField.reasoning_effort_refused, try changedField(null, 0));
}

const compaction_row = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT coalesce(o.history_dropped,0) AS dropped,o.resolved_at," ++
        "CASE WHEN " ++ compaction_writer.hostWroteSql("o", null) ++ " THEN (SELECT summary.message_content_id FROM model_output_item summary WHERE summary.operation_id=o.operation_id AND summary.item_kind=2) END AS summary_id " ++
        "FROM model_call o WHERE o.operation_id=?1 AND o.session_ref=?2 AND o.purpose=1 AND " ++
        store_schema.resolutionIs("o.resolution_code", .compacted),
    .Args = struct { operation: u64, session: []const u8 },
    .Row = struct { dropped: u64, resolved_at: rsql.Positive, summary_id: ?rsql.Positive },
    .cardinality = .one,
});

const PartBytes = Bounded(packed_parts.max_bytes);
const ReasoningEntry = struct {
    session_position: rsql.Positive,
    operation_id: rsql.Positive,
    item_ordinal: u64,
    resolved_at: rsql.Positive,
    item_parts: ?PartBytes,
    last_page: ?u64,
};

const reasoning_batch = 4;
fn reasoningOrder(comptime forward: bool) []const u8 {
    return (if (forward) "" else " DESC") ++ std.fmt.comptimePrint(" LIMIT {d}", .{reasoning_batch});
}

const EntryRange = struct { session: []const u8, lower: u64, upper: u64 };

fn ReasoningEntries(comptime forward: bool) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = "SELECT item.session_position,item.operation_id,CASE WHEN item.attempt_ordinal>0 THEN item.item_ordinal END AS item_ordinal,op.resolved_at,entry.item_parts," ++
            "(SELECT p.first_ordinal FROM model_output_page p WHERE p.operation_id=item.operation_id AND p.item_ordinal=item.item_ordinal ORDER BY p.first_ordinal DESC LIMIT 1) AS last_page " ++
            "FROM model_output_item item @index(model_output_kind_history) JOIN model_call op ON op.operation_id=item.operation_id " ++
            "LEFT JOIN conversation_entry entry ON entry.source_operation_id=item.operation_id AND entry.source_item_ordinal=item.item_ordinal " ++
            "WHERE item.session_ref=?1 AND item.item_kind=1 AND item.session_position>=?2 AND item.session_position<=?3 AND op.resolution_code IS NOT NULL " ++
            "ORDER BY item.session_position" ++ reasoningOrder(forward),
        .Args = EntryRange,
        .Row = ReasoningEntry,
        .cardinality = .each,
    });
}

const reasoning_forward = ReasoningEntries(true);
const reasoning_backward = ReasoningEntries(false);
const PartPage = struct { first_ordinal: u64, item_parts: PartBytes };

const PartRange = struct { operation: u64, item: u64, lower: u64, upper: u64 };

fn PartPages(comptime forward: bool) type {
    return rsql.Read(.{
        .sql = "SELECT first_ordinal,item_parts FROM model_output_page WHERE operation_id=?1 AND item_ordinal=?2 AND first_ordinal>=?3 AND first_ordinal<=?4 ORDER BY first_ordinal" ++ reasoningOrder(forward),
        .Args = PartRange,
        .Row = PartPage,
        .cardinality = .each,
    });
}

const parts_forward = PartPages(true);
const parts_backward = PartPages(false);

const reasoning_metadata = rsql.Read(.{
    .sql = "SELECT content_id,byte_length,digest,private,form" ++ content_domain.IdBatch(packed_parts.capacity).from,
    .Args = content_domain.IdBatch(packed_parts.capacity).Args,
    .Row = struct { content_id: rsql.Positive, byte_length: u64, digest: [32]u8, private: bool, form: u8 },
    .cardinality = .each,
});

const ReasoningScan = struct {
    const Storage = struct {
        value: ?*ReasoningScan = null,
        forwarded: ?*ForwardedItems = null,

        fn obtain(storage: *Storage) !*ReasoningScan {
            if (storage.value == null) storage.value = try std.heap.page_allocator.create(ReasoningScan);
            return storage.value.?;
        }

        fn deinit(storage: *Storage) void {
            if (storage.value) |scan| std.heap.page_allocator.destroy(scan);
            if (storage.forwarded) |found| std.heap.page_allocator.destroy(found);
        }
    };

    items: []ItemAt,
    count: usize,
    forward: bool,
    next: usize = 0,

    lower: Cursor = undefined,
    upper: Cursor = undefined,
    entries: Collected(ReasoningEntry, reasoning_batch) = .{},
    pages: Collected(PartPage, reasoning_batch) = .{},
    metadata: Collected(reasoning_metadata.Row, packed_parts.capacity) = .{},
    at: usize = 0,
    page: usize = 0,
    min: u64 = undefined,
    max: u64 = undefined,
    range: EntryRange = undefined,
    parts_range: PartRange = undefined,
    buffer: [packed_parts.capacity]packed_parts.Part = undefined,
    parts_len: usize = 0,
    phase: enum { entries, entry, inline_first, pages, page, inline_last, next } = .entries,

    const Cursor = activity_facts.Search.Cursor;
    fn start(self: *ReasoningScan, session: []const u8, lower: Cursor, upper: Cursor) void {
        self.lower = lower;
        self.upper = upper;
        self.range = .{ .session = session, .lower = lower.position, .upper = upper.position };
        if (self.count == self.items.len) {
            const boundary = self.items[self.count - 1].position;
            if (self.forward) self.range.upper = @min(self.range.upper, boundary) else self.range.lower = @max(self.range.lower, boundary);
        }
    }

    fn advance(self: *ReasoningScan, a: anytype) !bool {
        if (self.parts_len != 0) {
            try self.merge(&self.entries.items[self.at]);
            self.parts_len = 0;
        }
        while (self.next < self.items.len) switch (self.phase) {
            .entries => {
                if (self.range.lower > self.range.upper) return false;
                self.entries.len = 0;
                self.at = 0;
                if (self.forward) a.readEach(reasoning_forward, self.range, reasoning_batch, &self.entries) else a.readEach(reasoning_backward, self.range, reasoning_batch, &self.entries);
                self.phase = .entry;
                return true;
            },
            .entry => {
                if (self.at == self.entries.len) {
                    if (self.entries.len < reasoning_batch) return false;
                    self.phase = .entries;
                    continue;
                }
                const entry = &self.entries.items[self.at];
                const position = entry.session_position.get();
                while (self.next < self.count) : (self.next += 1) {
                    const other = self.items[self.next].position;
                    if (if (self.forward) other > position else other < position) break;
                }
                self.min = if (position == self.lower.position) self.lower.ordinal else 0;
                self.max = if (position == self.upper.position) self.upper.ordinal else std.math.maxInt(i64);
                self.parts_range = .{
                    .operation = entry.operation_id.get(),
                    .item = entry.item_ordinal,
                    .lower = @max(if (entry.item_parts == null) @as(u64, 0) else packed_parts.capacity, packed_parts.pageIndex(self.min) * packed_parts.capacity),
                    .upper = @min(self.max, entry.last_page orelse 0),
                };
                self.phase = if (self.min > self.max) .next else if (self.forward) .inline_first else .pages;
            },
            .inline_first, .inline_last => {
                self.phase = if (self.forward) .pages else .next;
                if (self.min < packed_parts.capacity) if (self.entries.items[self.at].item_parts) |*bytes| {
                    if (try self.queueMetadata(a, 0, bytes.slice())) return true;
                };
            },
            .pages => {
                if (self.entries.items[self.at].last_page == null or self.parts_range.lower > self.parts_range.upper) {
                    self.phase = if (self.forward) .next else .inline_last;
                    continue;
                }
                self.pages.len = 0;
                self.page = 0;
                if (self.forward) a.readEach(parts_forward, self.parts_range, reasoning_batch, &self.pages) else a.readEach(parts_backward, self.parts_range, reasoning_batch, &self.pages);
                self.phase = .page;
                return true;
            },
            .page => {
                if (self.page == self.pages.len) {
                    self.phase = if (self.pages.len == reasoning_batch) .pages else if (self.forward) .next else .inline_last;
                    continue;
                }
                const page = &self.pages.items[self.page];
                const first = page.first_ordinal;
                if (first % packed_parts.capacity != 0) return error.CorruptStore;
                self.page += 1;
                if (self.forward) self.parts_range.lower = first + 1 else if (first == 0) {
                    self.phase = .next;
                } else self.parts_range.upper = first - 1;
                if (try self.queueMetadata(a, first, page.item_parts.slice())) return true;
            },
            .next => {
                const position = self.entries.items[self.at].session_position.get();
                if (self.forward) self.range.lower = position + 1 else self.range.upper = position - 1;
                self.at += 1;
                self.phase = .entry;
            },
        };
        return false;
    }

    fn queueMetadata(self: *ReasoningScan, a: anytype, first: u64, bytes: []const u8) !bool {
        const parts = try packed_parts.decode(packed_parts.pageIndex(first), bytes, &self.buffer);
        var args: reasoning_metadata.Args = undefined;
        var any = false;
        inline for (@typeInfo(reasoning_metadata.Args).@"struct".field_names, 0..) |name, i| {
            const id = if (i < parts.len and parts[i].ordinal >= self.min and parts[i].ordinal <= self.max) parts[i].text_content_id else null;
            @field(args, name) = id orelse 0;
            any = any or id != null;
        }
        if (!any) return false;
        self.parts_len = parts.len;
        self.metadata.len = 0;
        a.readEach(reasoning_metadata, args, packed_parts.capacity, &self.metadata);
        return true;
    }

    fn merge(self: *ReasoningScan, entry: *const ReasoningEntry) !void {
        const parts = self.buffer[0..self.parts_len];
        const metadata = &self.metadata;
        const min = self.min;
        const max = self.max;
        for (0..parts.len) |i| {
            const part = parts[if (self.forward) i else parts.len - i - 1];
            if (part.ordinal < min or part.ordinal > max) continue;
            const id = part.text_content_id orelse continue;
            const field: content_domain.content_field.Result = for (metadata.slice()) |row| {
                if (row.content_id.get() == id) break .{ .byte_length = row.byte_length, .digest = row.digest, .private = row.private, .form = row.form };
            } else null;
            if (field) |row| if (row.private) continue;
            const content = try content_parts.publicAvailable(.ofMetadata(id, field), null);
            const end = @min(self.count + 1, self.items.len);
            std.mem.copyBackwards(ItemAt, self.items[self.next + 1 .. end], self.items[self.next .. end - 1]);
            self.items[self.next] = .{ .position = entry.session_position.get(), .ordinal = part.ordinal, .reasoning = .{
                .id = id,
                .resolved_at = entry.resolved_at.get(),
                .value = .{ .operation = entry.operation_id.get(), .part = if (part.kind == 3) .summary else .text, .content = content },
            } };
            self.count = end;
            self.next += 1;
            if (self.next == self.items.len) return;
        }
    }
};

const model_call_row = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT revision.model,o.model_evidence,o.usage_uncached_tokens AS uncached,o.usage_cache_read_tokens AS cached," ++
        "o.usage_cache_write_tokens AS cache_write,o.usage_output_tokens AS output,o.latency_ms,o.first_event_ms," ++
        "o.resolution_code AS status,o.attempt_ordinal AS attempts,o.resolved_at,tools.digest AS tools_digest,tools.member_count AS tools_count " ++
        "FROM model_call o JOIN session_revision revision ON revision.session_ref=o.session_ref AND revision.revision=o.settings_revision " ++
        "LEFT JOIN tool_set tools ON tools.tool_set_id=o.tool_set_id " ++
        "WHERE o.operation_id=?1 AND o.session_ref=?2 AND o.resolution_code IS NOT NULL",
    .Args = struct { operation: u64, session: []const u8 },
    .Row = struct {
        model: Bounded(model_capability.max_model_bytes),
        model_evidence: ?rsql.Blob(model_evidence.max_bytes),
        uncached: ?u64,
        cached: ?u64,
        cache_write: ?u64,
        output: ?u64,
        latency_ms: ?u64,
        first_event_ms: ?u64,
        status: Bounded(outcome_code.max_bytes),
        attempts: rsql.Positive,
        resolved_at: rsql.Positive,
        tools_digest: ?[32]u8,
        tools_count: ?u64,
    },
    .cardinality = .each,
});

const ModelCallRead = struct {
    operation: u64,
    item: *activity_facts.Item,
    decoded: *model_call_row.Row = undefined,
    count: RowCount = .{},

    pub fn visit(read: *ModelCallRead, row: *const model_call_row.Row) bool {
        return visitRow(read, row);
    }

    fn keep(read: *ModelCallRead, row: *const model_call_row.Row) error{CorruptStore}!void {
        const item = read.item;
        item.at = row.resolved_at.get();
        item.value = .{ .model_call = .{
            .operation = read.operation,
            .model = row.model,
            .served_model = model_evidence.servedModel(if (row.model_evidence) |*evidence| evidence.slice() else null) catch return error.CorruptStore,
            .input_tokens = if (row.uncached) |uncached| uncached +| (row.cached orelse return error.CorruptStore) +| (row.cache_write orelse return error.CorruptStore) else null,
            .output_tokens = row.output,
            .cached_tokens = row.cached,
            .latency_ms = row.latency_ms,
            .first_event_ms = row.first_event_ms,
            .status = row.status,
            .attempts = row.attempts.get(),
            .tools = if (row.tools_digest) |digest| .{ .digest = digest, .count = row.tools_count orelse return error.CorruptStore } else null,
        } };
    }
};

const call_details = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT op.resolved_at," ++ call_line_columns("c", "name", "call_subject", "") ++ "," ++
        action_domain.mcpServerForNameSql("op", "c.name_content_id") ++ " AS server FROM model_call op " ++
        "JOIN model_output_item c ON c.operation_id=op.operation_id " ++ call_line_joins("c", "name", "call_subject") ++ " " ++
        "WHERE op.operation_id=?1 AND op.session_ref=?2 AND c.call_ordinal=?3",
    .Args = struct { operation: u64, session: []const u8, ordinal: u64 },
    .Row = struct {
        resolved_at: rsql.Positive,
        tool: *?activity_read.CallText.Tool,
        gone_name: ?[32]u8,
        rejection: ?tool_proposal.Rejection,
        label: *?activity_read.CallText.Description,
        subject: ?CallSubject,
        subject_label: ?Bounded(tool_presentation.max_label_bytes),
        server: *?activity_read.CallText.Server,
    },
    .cardinality = .optional,
});

fn callDetailsDescription(details: *const call_details.Row, metadata: *const activity_read.ProposalMetadata) error{CorruptStore}!CallDescription {
    try checkCallDetails(details, metadata);
    const stored: StoredCall = .{ .tool = details.tool.*, .gone_name = details.gone_name, .rejection = details.rejection, .label = details.label.*, .subject = details.subject, .subject_label = details.subject_label };
    return stored.describe();
}

fn checkCallDetails(details: *const call_details.Row, metadata: *const activity_read.ProposalMetadata) error{CorruptStore}!void {
    const field = metadata.fields[@backingInt(tool_proposal.Field.name)] orelse
        return if (details.gone_name != null) {} else error.CorruptStore;
    if (details.tool.*) |*tool| {
        if (tool.slice().len != field.length or !std.mem.eql(u8, &content_string.digest(tool.slice()), &field.digest)) return error.CorruptStore;
    } else if (field.length <= activity_read.CallText.max_tool_bytes) return error.CorruptStore;
}

const turn_outcome = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT t.session_ref,t.turn_id,t.operation_id,t.outcome_code,t.outcome_content_id,t.outcome_report,o.session_ref=t.session_ref AND o.turn_id=t.turn_id " ++
        "AND o.resolution_code IS NOT NULL AS consistent,o.resolution_content_id,t.outcome_at," ++
        "EXISTS(SELECT 1 FROM command stop @index(command_stop_turn) WHERE stop.selected_turn_id=t.turn_id) AS stopped " ++
        "FROM turn t LEFT JOIN model_call o ON o.operation_id=t.operation_id " ++
        "WHERE t.turn_id=?3 AND ((t.session_ref=?1 AND t.outcome_position=?2) OR EXISTS(SELECT 1 FROM session_inbox f @mysql_primary(target_ref) WHERE f.target_ref=?1 AND f.position=?2 AND f.kind='ending' AND f.source_id=t.turn_id AND f.source_ref=t.session_ref))",
    .Args = struct { session: []const u8, position: u64, turn: u64 },
    .Row = struct {
        session_ref: SessionText,
        turn_id: rsql.Positive,
        operation_id: rsql.Positive,
        outcome_code: Bounded(outcome_code.max_bytes),
        outcome_content_id: ?rsql.Positive,
        outcome_report: ?Bounded(failure_report.json.max_bytes),
        consistent: bool,
        resolution_content_id: ?rsql.Positive,
        outcome_at: rsql.Positive,
        stopped: bool,
    },
    .cardinality = .each,
});

const session_stop = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT s.command_key,s.selected_turn_id,s.admission_cutoff," ++ rules.render(action_domain.stopCompleted("s", "t", rules.of("?3", .{}))) ++ " AS completed," ++
        "(s.kind=3 OR (s.kind=6 AND s.archived=1)) " ++
        "AND s.accepted=1 AND s.target=s.session_ref AND (s.selected_turn_id IS NULL OR t.session_ref=s.session_ref) AS consistent,s.stopped_at " ++
        "FROM command s LEFT JOIN turn t ON t.turn_id=s.selected_turn_id WHERE s.session_ref=?1 AND s.stop_position=?2",
    .Args = struct { session: []const u8, position: u64, end: u64 },
    .Row = struct {
        command_key: Bounded(idempotency_key.max_bytes),
        selected_turn_id: ?rsql.Positive,
        admission_cutoff: u64,
        completed: bool,
        consistent: bool,
        stopped_at: rsql.Positive,
    },
    .cardinality = .each,
});

const LabelRead = struct {
    peer: *activity_facts.NamedPeer,
    count: RowCount = .{},

    fn queue(read: *LabelRead, a: anytype) void {
        readRow(a, peer_label, .{ .session = read.peer.session }, read);
    }

    pub fn visit(read: *LabelRead, row: *const peer_label.Row) bool {
        return visitRow(read, row);
    }

    fn keep(read: *LabelRead, row: *const peer_label.Row) error{CorruptStore}!void {
        if (saved_label.labelWords(row.label)) |shown| read.peer.label = shown;
    }

    fn found(read: *const LabelRead) !void {
        _ = try read.count.found();
    }
};

const MessageRead = struct {
    message: *activity_facts.Item.Message,
    content_id: u64 = 0,
    count: RowCount = .{},

    fn queue(read: *MessageRead, a: anytype, session: []const u8, end: u64) void {
        readRow(a, activity_message, .{ .session = session, .end = end, .admission = read.message.admission }, read);
    }

    pub fn visit(read: *MessageRead, row: *const activity_message.Row) bool {
        return visitRow(read, row);
    }

    fn keep(read: *MessageRead, row: *const activity_message.Row) error{CorruptStore}!void {
        if (!row.consistent) return error.CorruptStore;
        const message = read.message;
        message.key = row.command_key;
        message.turn = null;
        message.state = if (row.applied) .applied else if (row.excluded) .excluded else .queued;
        message.admitted_at = row.admitted_at.get();
        const kind = std.enums.fromInt(SourceKind, row.source_kind) orelse return error.CorruptStore;
        message.origin = activity_facts.Item.Origin.fromSource(
            kind,
            if (row.sender_session_ref) |sender| .{ .session = sender } else null,
            if (row.source_action_id) |action| action.get() else null,
        ) orelse return error.CorruptStore;
        if (row.applied) message.turn = (row.turn_id orelse return error.CorruptStore).get();
        read.content_id = row.content_id.get();
    }
};

const OutcomeRead = struct {
    position: u64,
    turn: u64,
    outcome: *activity_facts.Item.TurnEnded,
    content_id: ?u64 = null,
    at: u64 = 0,
    count: RowCount = .{},
    decoded: turn_outcome.Row = undefined,

    fn queue(read: *OutcomeRead, a: anytype, session: []const u8) void {
        readFirst(a, turn_outcome, .{ .session = session, .position = read.position, .turn = read.turn }, read);
    }

    pub fn visit(read: *OutcomeRead, row: *const turn_outcome.Row) bool {
        return visitRow(read, row);
    }

    fn keep(read: *OutcomeRead, row: *const turn_outcome.Row) error{CorruptStore}!void {
        if (!row.consistent) return error.CorruptStore;
        read.content_id = if (row.outcome_content_id) |id| id.get() else null;
        const outcome = try TurnOutcome.decode(row.outcome_code.slice(), if (read.content_id) |id| @intCast(id) else null);
        switch (outcome) {
            .completed => |answer| if (row.resolution_content_id == null or row.resolution_content_id.?.get() != answer) return error.CorruptStore,
            .cancelled, .retry_exhausted, .resource_exceeded, .failed => {},
        }
        const report = try outcome.decodeReport(if (row.outcome_report) |*saved| saved.slice() else null);
        read.outcome.* = .{ .session = .{}, .turn = row.turn_id.get(), .operation = row.operation_id.get(), .ending = outcome.ending(row.stopped), .code = .{}, .content = null, .report = report };
        read.outcome.code.set(row.outcome_code.slice()) catch return error.CorruptStore;
        read.outcome.session.set(row.session_ref.slice()) catch return error.CorruptStore;
        read.at = row.outcome_at.get();
    }
};

const StopRead = struct {
    position: u64,
    end: u64,
    stop: *activity_facts.Item.Stop,
    at: u64 = 0,
    count: RowCount = .{},

    fn queue(read: *StopRead, a: anytype, session: []const u8) void {
        readFirst(a, session_stop, .{ .session = session, .position = read.position, .end = read.end }, read);
    }

    pub fn visit(read: *StopRead, row: *const session_stop.Row) bool {
        return visitRow(read, row);
    }

    fn keep(read: *StopRead, row: *const session_stop.Row) error{CorruptStore}!void {
        if (!row.consistent) return error.CorruptStore;
        const turn: ?u64 = if (row.selected_turn_id) |id| id.get() else null;
        read.stop.* = .{ .key = row.command_key, .turn = turn, .cutoff = row.admission_cutoff, .completion = if (row.completed) .completed else .pending };
        read.at = row.stopped_at.get();
    }
};

pub noinline fn visitCorpus(a: *ReadAccess, session: []const u8, position: u64, kind: @import("../../session_search.zig").Kind, visitor: anytype) !void {
    const mapped = pages.Mapped(CorpusScratch).map() catch return error.OutOfMemory;
    defer mapped.unmap();
    const scratch = mapped.value;
    var projection: ItemProjection = undefined;
    try readItem(a, session, std.math.maxInt(i64), .{ .position = position, .ordinal = 0 }, &scratch.item, &projection);
    switch (scratch.item.value) {
        .admission, .assistant => {
            if (kind != if (scratch.item.value == .admission) @as(@TypeOf(kind), .user) else .assistant) return error.CorruptStore;
            const found = projection.content orelse return error.CorruptStore;
            switch (found.value) {
                .text => |reference| try content_domain.ContentReader.visitCorpus(a, visitor, .text, null, .{ .lane = a.lane, .content_id = found.id, .reference = reference }),
                .parts => |value| {
                    scratch.cursor.init(.{ .content_id = @intCast(found.id), .reference = .{ .parts = value.identity } });
                    while (try scratch.cursor.next(a)) |part| {
                        if (part.kind == .text) try content_domain.ContentReader.visitCorpus(a, visitor, .text, part.ordinal, .{ .lane = a.lane, .content_id = @intCast(part.content_id), .reference = part.reference });
                    }
                },
            }
        },
        .call => |*call| {
            if (kind != .call) return error.CorruptStore;
            if (projection.linked_description) {
                const name = call.tool orelse return error.CorruptStore;
                const description = call.description orelse return error.CorruptStore;
                return visitor.linkedCall(name.slice(), description.slice());
            }
            if (call.fields[@backingInt(tool_proposal.Field.name)]) |name| {
                const reference = fieldReference(name);
                const id = try content_domain.contentIdOf(a, reference, false);
                try content_domain.ContentReader.visitCorpus(a, visitor, .name, null, .{ .lane = a.lane, .content_id = id, .reference = reference });
            }
            if (call.description) |*description| try visitor.inlineText(.description, description.slice());
        },
        .hosted_call => |*call| {
            if (kind != .call) return error.CorruptStore;
            if (call.presentation.line) |*line| {
                if (line.description()) |description| {
                    try visitor.inlineText(.name, "web_search");
                    try visitor.inlineText(.description, description.slice());
                }
            }
        },
        else => return error.CorruptStore,
    }
}

const ItemRead = struct {
    position: u64,
    ordinal: u64,
    item: *activity_facts.Item,
    content: ?struct { id: u64, value: content_value.Value } = null,
    linked_description: bool = false,
    round: u8 = 0,
    done: bool = false,
    kind: u8 = 0,
    field: u8 = 0,
    state: union {
        first: struct { missing: missing_assistant_entry.Result, row: activity_item.Result },
        message: struct { read: MessageRead, metadata: content_domain.content_field.Result = null, label: LabelRead = undefined, entry: PublicContentRead },
        content: struct { read: PublicContentRead, presentation: PresentationRead = undefined, answer: answer_entry.Result = null },
        call: struct { proposal: ProposalRead, resolved: call_details.Row = undefined, found: store_access.Found = undefined },
        hosted: HostedRead,
        outcome: struct { read: OutcomeRead, metadata: content_domain.content_field.Result = null },
        stop: StopRead,
        approval: struct { row: approval_request.Result = null, metadata: activity_read.ProposalMetadata = undefined, proposal: ProposalRead = undefined, details: call_details.Row = undefined, found: store_access.Found = undefined },
        change: struct { row: session_change.Row = undefined, found: store_access.Found = undefined },
        compaction: struct { row: compaction_row.Row = undefined, metadata: content_domain.content_field.Result = null },
        model_call: ModelCallRead,
    } = undefined,

    fn queue(read: *ItemRead, a: anytype, session: []const u8, end: u64) void {
        const item = read.item;
        if (read.round == 0) {
            read.state = .{ .first = .{ .missing = null, .row = undefined } };
            const first = &read.state.first;
            if (read.ordinal == 0 and read.position <= end) a.read(missing_assistant_entry, .{ .session = session, .lower = read.position, .upper = read.position }, &first.missing);
            a.read(activity_item, .{ .session = session, .end = end, .position = read.position, .ordinal = read.ordinal }, &first.row);
            return;
        }
        switch (read.kind) {
            1, 2, 11 => |kind| {
                const message = &read.state.message;
                if (read.round == 1) {
                    message.read.queue(a, session, end);
                    if (kind == 2) message.entry.queue(a, session);
                } else {
                    a.read(content_domain.content_field, .{ .content_id = message.read.content_id }, &message.metadata);
                    if (message.read.message.origin == .peer) {
                        message.label = .{ .peer = &message.read.message.origin.peer };
                        message.label.queue(a);
                    }
                }
            },
            3, 5, 16, 17, 18 => {
                const content = &read.state.content;
                switch (read.round) {
                    1 => if (!content.read.published) content.read.queue(a, session),
                    2 => {
                        content.read.queueMetadata(a);
                        if (read.kind == 3) a.read(answer_entry, .{ .session = session, .position = read.position, .end = end }, &content.answer);
                        if (read.kind == 5) {
                            item.value = .{ .tool_result = undefined };
                            item.value.tool_result.diagnostic = null;
                            content.presentation = .init(content.read.content.tool_operation.?, read.ordinal - 1, read.position, &item.value.tool_result.presentation);
                            content.presentation.queue(a);
                        }
                    },
                    else => content.presentation.queueProposal(a),
                }
            },
            4 => {
                const call = &read.state.call;
                if (read.round == 1) readProposal(a, session, &call.proposal) else {
                    call.resolved.label = &item.value.call.description;
                    call.resolved.tool = &item.value.call.tool;
                    call.resolved.server = &item.value.call.server;
                    a.readInto(call_details, .{ .operation = item.value.call.operation, .session = session, .ordinal = item.value.call.call_ordinal }, &call.resolved, &call.found);
                }
            },
            10 => read.state.hosted.queue(a, session, read.round),
            6 => {
                const outcome = &read.state.outcome;
                if (read.round == 1) outcome.read.queue(a, session) else a.read(content_domain.content_field, .{ .content_id = outcome.read.content_id.? }, &outcome.metadata);
            },
            7 => read.state.stop.queue(a, session),
            12 => {
                const approval = &read.state.approval;
                if (read.round == 1) a.read(approval_request, .{ .action = item.value.approval_requested.action, .session = session }, &approval.row) else if (read.round == 2) readProposal(a, item.value.approval_requested.session.slice(), &approval.proposal) else {
                    const request = &item.value.approval_requested;
                    approval.details.label = &request.description;
                    approval.details.tool = &request.tool;
                    approval.details.server = &request.server;
                    a.readInto(call_details, .{ .operation = request.operation, .session = request.session.slice(), .ordinal = request.call_ordinal }, &approval.details, &approval.found);
                }
            },
            13 => {
                const change = &read.state.change;
                change.row.provider = &item.value.session_changed.provider;
                a.readInto(session_change, .{ .session = session, .position = read.position, .ordinal = read.ordinal }, &change.row, &change.found);
            },
            14 => {
                const compaction = &read.state.compaction;
                if (read.round == 1) {
                    a.read(compaction_row, .{ .operation = item.value.compacted.operation, .session = session }, &compaction.row);
                } else a.read(content_domain.content_field, .{ .content_id = compaction.row.summary_id.?.get() }, &compaction.metadata);
            },
            15 => {
                const call = &read.state.model_call;
                readRow(a, model_call_row, .{ .operation = call.operation, .session = session }, call);
            },
            else => unreachable,
        }
    }

    fn take(read: *ItemRead, saved: ?union(enum) { reasoning: ItemAt.Reasoning, forwarded: Historical, published }) !void {
        defer read.round += 1;
        const item = read.item;
        if (saved) |source| {
            switch (source) {
                .published => {
                    try read.select(.{ .kind = 5, .id = null });
                    read.state.content.read.published = true;
                    return;
                },
                .reasoning => |fact| {
                    item.* = .{ .position = read.position, .ordinal = read.ordinal, .at = fact.resolved_at, .value = .{ .reasoning = fact.value } };
                    if (fact.value.content == .value) read.exposes(fact.id, fact.value.content.value);
                },
                .forwarded => |entry| {
                    if (entry.arguments) |args| read.exposes(args.id, .{ .text = fieldReference(args.field) });
                    if (entry.outcome) |id| {
                        read.state.outcome.read.content_id = id;
                        return;
                    }
                },
            }
            read.done = true;
            return;
        }
        if (read.round == 0) return read.takeRow();
        switch (read.kind) {
            1, 2, 11 => |kind| {
                const message = &read.state.message;
                if (read.round == 1) {
                    if (!try message.read.count.found()) return error.CorruptStore;
                    if (kind != 2 and (kind == 11) != (message.read.message.origin.admitsAs() == .received)) return error.CorruptStore;
                    if (kind == 2) try message.entry.found();
                    return;
                }
                const content = try content_parts.publicAvailable(.ofMetadata(message.read.content_id, message.metadata), .{ .message = message.read.message.admission });
                message.read.message.content = content;
                if (message.read.message.origin == .peer) try message.label.found();
                item.at = message.read.message.admitted_at;
                if (kind == 2) {
                    if (message.read.message.state != .applied) return error.CorruptStore;
                    if (message.entry.content.id != message.read.content_id) return error.CorruptStore;
                    item.at = message.entry.content.at;
                }
                switch (content) {
                    .value => |value| read.exposes(message.read.content_id, value),
                    .unavailable => {},
                }
            },
            3, 5, 16, 17, 18 => {
                const content = &read.state.content;
                switch (read.round) {
                    1 => return content.read.found(),
                    2 => {
                        try content.read.takeMetadata();
                        const found = content.read.content;
                        item.at = found.at;
                        switch (found.value) {
                            .value => |value| read.exposes(@intCast(found.id), value),
                            .unavailable => {},
                        }
                        if (read.kind == 5) {
                            if (found.tool_operation == null) return error.CorruptStore;
                            item.value.tool_result.content = found.value;
                            return content.presentation.checkCall();
                        }
                        if (found.value == .value and found.value.value != .text) return error.CorruptStore;
                        switch (read.kind) {
                            3 => item.value = .{ .assistant = .{ .content = found.value, .final = content.answer != null } },
                            17 => item.value.skill.content = found.value,
                            18 => item.value = .{ .agents_md = .{ .turn = found.turn orelse return error.CorruptStore, .content = found.value } },
                            else => item.value = .{ .instruction = .{ .turn = found.turn, .revision = found.revision, .content = found.value } },
                        }
                        read.done = true;
                        return;
                    },
                    else => {
                        try content.presentation.finish();
                        const call = &content.presentation.proposal;
                        item.value.tool_result.call = call.position;
                        item.value.tool_result.input = if (call.arguments) |arguments| .{ .value = .{ .text = arguments } } else .unavailable;
                    },
                }
            },
            4 => {
                const call = &read.state.call;
                if (read.round == 1) {
                    try call.proposal.found();
                    if (call.proposal.arguments) |arguments| read.exposes(call.proposal.arguments_content_id, .{ .text = arguments });
                    return;
                }
                if (!call.found.get()) return error.CorruptStore;
                const description = try callDetailsDescription(&call.resolved, &item.value.call);
                item.value.call.description = description.text;
                read.linked_description = description.linked;
                item.at = call.resolved.resolved_at.get();
            },
            10 => {
                const hosted = &read.state.hosted;
                if (read.round == 1) {
                    if (!try hosted.count.found()) return error.ContentNotFound;
                    if (hosted.action.targets_total != 0 or hosted.action.pattern != null) return;
                }
                try hosted.finish();
                item.at = hosted.at;
                if (hosted.content(read.field)) |found| read.exposes(found.id, .{ .text = found.reference });
            },
            6 => {
                const outcome = &read.state.outcome;
                if (read.round == 1) {
                    if (!try outcome.read.count.found()) return error.CorruptStore;
                    item.at = outcome.read.at;
                    if (outcome.read.content_id != null) return;
                } else {
                    const content = try content_parts.publicAvailable(.ofMetadata(outcome.read.content_id.?, outcome.metadata), null);
                    item.value.turn_ended.content = content;
                    switch (content) {
                        .value => |value| read.exposes(outcome.read.content_id.?, value),
                        .unavailable => {},
                    }
                }
            },
            7 => {
                if (!try read.state.stop.count.found()) return error.CorruptStore;
                item.at = read.state.stop.at;
            },
            12 => {
                const approval = &read.state.approval;
                const row = approval.row orelse return error.CorruptStore;
                const request = &item.value.approval_requested;
                if (read.round == 1) {
                    request.session.set(row.session_ref.slice()) catch return error.CorruptStore;
                    request.operation = row.operation.get();
                    request.call_ordinal = row.call_ordinal;
                    item.at = row.resolved_at.get();
                    approval.proposal = .{ .position = row.session_position.get(), .metadata = &approval.metadata };
                    return;
                }
                if (read.round == 2) {
                    try approval.proposal.found();
                    if (approval.metadata.action != request.action or approval.metadata.operation != request.operation or approval.metadata.call_ordinal != request.call_ordinal) return error.CorruptStore;
                    if (approval.proposal.arguments) |arguments| read.exposes(approval.proposal.arguments_content_id, .{ .text = arguments });
                    return;
                }
                if (!approval.found.get()) return error.CorruptStore;
                request.description = (try callDetailsDescription(&approval.details, &approval.metadata)).text;
            },
            13 => {
                const change = &read.state.change;
                if (!change.found.get()) return error.CorruptStore;
                const row = &change.row;
                if (row.revision.get() != item.value.session_changed.revision) return error.CorruptStore;
                const field = try changedField(row.changed_fields, read.ordinal);
                item.value.session_changed.field = field;
                if (field != .provider) item.value.session_changed.provider = null;
                item.value.session_changed.report = if (row.report) |*text| failure_report.json.decode(text.slice()) orelse return error.CorruptStore else .empty;
                if (field != .reasoning_effort_refused and !item.value.session_changed.report.isEmpty()) return error.CorruptStore;
                item.at = row.changed_at.get();
            },
            14 => {
                const compaction = &read.state.compaction;
                if (read.round == 1) {
                    item.value.compacted.dropped = compaction.row.dropped;
                    item.at = compaction.row.resolved_at.get();
                    if (compaction.row.summary_id != null) return;
                } else {
                    const id = compaction.row.summary_id.?.get();
                    const summary = try content_parts.publicAvailable(.ofMetadata(id, compaction.metadata), null);
                    if (summary == .value and summary.value != .text) return error.CorruptStore;
                    item.value.compacted.summary = summary;
                    switch (summary) {
                        .value => |value| read.exposes(id, value),
                        .unavailable => {},
                    }
                }
            },
            15 => if (!try read.state.model_call.count.found()) return error.CorruptStore,
            else => unreachable,
        }
        read.done = true;
    }

    fn takeRow(read: *ItemRead) !void {
        const first = read.state.first;
        if (first.missing != null) return error.CorruptStore;
        try read.select(first.row orelse return error.ContentNotFound);
    }

    fn select(read: *ItemRead, row: activity_item.Row) !void {
        const item = read.item;
        item.* = .{ .position = read.position, .ordinal = read.ordinal, .at = undefined, .value = undefined };
        read.kind = row.kind;
        switch (row.kind) {
            1, 2, 11 => {
                const admission = (row.id orelse return error.CorruptStore).get();
                item.value = switch (row.kind) {
                    1 => .{ .admission = undefined },
                    11 => .{ .received = undefined },
                    else => .{ .user = undefined },
                };
                const message = switch (item.value) {
                    .admission, .received, .user => |*message| message,
                    else => unreachable,
                };
                message.admission = admission;
                read.state = .{ .message = .{ .read = .{ .message = message }, .entry = .{ .position = read.position, .ordinal = read.ordinal, .values = true } } };
            },
            3, 5 => read.state = .{ .content = .{ .read = .{ .position = read.position, .ordinal = read.ordinal } } },
            4 => {
                item.value = .{ .call = undefined };
                read.state = .{ .call = .{ .proposal = .{ .position = read.position, .metadata = &item.value.call } } };
            },
            10 => {
                item.value = .{ .hosted_call = .{ .presentation = undefined, .action = .{ .kind = .none } } };
                read.state = .{ .hosted = .{ .position = read.position, .presentation = &item.value.hosted_call.presentation, .action = &item.value.hosted_call.action } };
            },
            6 => {
                item.value = .{ .turn_ended = undefined };
                read.state = .{ .outcome = .{ .read = .{ .position = read.position, .turn = (row.id orelse return error.CorruptStore).get(), .outcome = &item.value.turn_ended } } };
            },
            7 => {
                item.value = .{ .stop = undefined };
                read.state = .{ .stop = .{ .position = read.position, .end = undefined, .stop = &item.value.stop } };
            },
            12 => {
                item.value = .{ .approval_requested = .{ .session = undefined, .action = (row.id orelse return error.CorruptStore).get(), .operation = undefined, .call_ordinal = undefined } };
                read.state = .{ .approval = .{} };
            },
            13 => {
                item.value = .{ .session_changed = .{ .revision = (row.id orelse return error.CorruptStore).get(), .field = undefined } };
                read.state = .{ .change = undefined };
            },
            14 => {
                item.value = .{ .compacted = .{ .operation = (row.id orelse return error.CorruptStore).get(), .dropped = undefined } };
                read.state = .{ .compaction = .{} };
            },
            15 => read.state = .{ .model_call = .{ .operation = (row.id orelse return error.CorruptStore).get(), .item = item } },
            16, 18 => read.state = .{ .content = .{ .read = .{ .position = read.position, .ordinal = read.ordinal, .values = true } } },
            17 => {
                item.value = .{ .skill = undefined };
                read.state = .{ .content = .{ .read = .{ .position = read.position, .ordinal = read.ordinal, .values = true, .skill = &item.value.skill } } };
            },
            else => return error.CorruptStore,
        }
    }

    fn exposes(read: *ItemRead, id: u64, value: content_value.Value) void {
        read.content = .{ .id = id, .value = value };
    }

    fn projected(read: *const ItemRead) ItemProjection {
        return .{
            .content = if (read.content) |content| .{ .id = @intCast(content.id), .value = content.value } else null,
            .linked_description = read.linked_description,
        };
    }
};

const Located = struct { id: i64, value: content_value.Value };
const ItemProjection = struct { content: ?Located, linked_description: bool };

const diagnostic = @import("diagnostic.zig");
const diagnostic_read = @import("../../diagnostic_read.zig");
const Payload = rsql.Blob(@import("../../diagnostic.zig").Evidence.encoded_len);
const page_size = activity_read.ActivityPage.items;
const SessionId = @import("../../change_ring.zig").Id;

const timer_source = "LEFT JOIN action_value v ON v.admission_id=t.first_admission_id AND r.revision IS NOT NULL " ++
    "AND EXISTS(SELECT 1 FROM admission m " ++
    "JOIN action_operation action ON action.action_id=v.action_id AND action.session_ref=m.session_ref " ++
    "JOIN model_call operation ON operation.operation_id=action.parent_operation_id AND operation.session_ref=m.session_ref " ++
    "WHERE m.admission_id=v.admission_id AND m.content_id=v.content_id AND m.admission_id=o.input_cutoff AND m.turn_id=t.turn_id AND m.session_ref=t.session_ref " ++
    "AND m.source_kind=4 AND m.retry_turn_id IS NULL AND m.source_action_id IS NULL AND action.background_position IS NOT NULL " ++
    "AND o.purpose=0 AND o.import_ordinal IS NULL AND operation.import_ordinal IS NULL " ++
    "AND NOT EXISTS(SELECT 1 FROM admission other @index(admission_session_order) WHERE other.session_ref=m.session_ref " ++
    "AND other.turn_id=m.turn_id AND other.admission_id<=o.input_cutoff AND other.admission_id<>m.admission_id AND other.admitted_at>0) " ++
    "AND EXISTS(" ++ action_domain.offeredCallSelectSql("action", "operation", "1") ++ " AND tool_call.session_ref=m.session_ref AND " ++
    tool_record.sql.runnerTest("tool.owner", "tool.name", .timer) ++ ")) ";

const ending_details = rsql.Read(.{
    .sql = "SELECT " ++ diagnostic.rejection_sql ++ ",k.slot,o.attempt_ordinal,CASE WHEN r.provider IN ('codex','chatgpt') THEN r.provider END AS provider,v.action_id,v.ordinal,o.settings_revision,f.observed_at," ++
        "CASE WHEN @octets(f.facts_v1)=64 THEN f.facts_v1 END AS payload,c.edge IS NOT NULL AS paired," ++
        "CASE WHEN @octets(c.facts_v1)=64 THEN c.facts_v1 END AS claim " ++
        "FROM @rows(?1) k JOIN model_call o ON o.operation_id=k.operation_id AND o.session_ref=k.session " ++
        "JOIN turn t ON t.turn_id=o.turn_id AND t.session_ref=o.session_ref AND t.operation_id=o.operation_id " ++
        "JOIN session s ON s.session_ref=o.session_ref LEFT JOIN session_revision r ON r.session_ref=s.session_ref AND r.revision=o.settings_revision " ++ timer_source ++
        "LEFT JOIN failure_fact f ON f.session_ref=s.session_ref AND f.session_created_seq=s.created_seq AND f.owner_kind=1 " ++
        "AND f.owner_id=o.operation_id AND f.occurrence=o.attempt_ordinal AND f.edge=2 AND f.retry_due_at_ms IS NULL " ++
        "LEFT JOIN failure_fact c ON c.session_ref=f.session_ref AND c.session_created_seq=f.session_created_seq " ++
        "AND c.owner_kind=f.owner_kind AND c.owner_id=f.owner_id AND c.occurrence=f.occurrence AND c.edge=1",
    .Args = rsql.RowListOf(struct { slot: u64, session: SessionId, operation_id: u64 }, page_size),
    .Row = struct { rejection: ?diagnostic.Rejection, slot: u64, attempt_ordinal: u64, provider: ?connection.Name, action_id: ?u64, ordinal: ?u64, settings_revision: u64, observed_at: ?u64, payload: ?Payload, paired: bool, claim: ?Payload },
    .cardinality = .each,
});

const action_details = rsql.Read(.{
    .sql = "SELECT k.slot,f.owner_id,f.occurrence,f.edge,f.observed_at,CASE WHEN @octets(f.facts_v1)=64 THEN f.facts_v1 END AS payload " ++
        "FROM @rows(?1) k JOIN action_operation action ON action.action_id=k.action_id AND action.session_ref=k.session " ++
        "JOIN session s ON s.session_ref=action.session_ref JOIN model_call operation ON operation.operation_id=action.parent_operation_id " ++
        "AND operation.session_ref=action.session_ref " ++ action_domain.frozen_join ++
        "JOIN failure_fact f ON f.session_ref=s.session_ref AND f.session_created_seq=s.created_seq AND f.owner_kind=2 AND f.owner_id=action.action_id " ++
        "AND f.occurrence=" ++ action_domain.occurrenceSql() ++
        " AND f.edge=" ++ action_domain.edgeSql() ++ " " ++
        "WHERE action.acceptance_position IS NOT NULL AND action.background_position IS NULL AND action.resolution_code<>'succeeded'",
    .Args = rsql.RowListOf(struct { slot: u64, session: SessionId, action_id: u64 }, page_size),
    .Row = struct { slot: u64, owner_id: u64, occurrence: u64, edge: u8, observed_at: u64, payload: ?Payload },
    .cardinality = .each,
});

const Details = struct {
    models: ending_details.Args.Buffer,
    actions: action_details.Args.Buffer,
    endings: Endings,
    results: Collected(action_details.Row, page_size) = .{},
};

const Endings = struct {
    items: []activity_facts.Item,
    decoded: ending_details.Row = undefined,

    pub fn visit(self: *Endings, row: *const ending_details.Row) bool {
        const ending = &self.items[row.slot].value.turn_ended;
        if (row.action_id) |action_id| if (row.ordinal) |ordinal| {
            ending.timer_source = .{ .action_id = action_id, .ordinal = ordinal, .settings_revision = row.settings_revision };
        };
        ending.timer_update = ending.timer_source != null;
        ending.chatgpt = if (row.provider) |provider| connection.reservedName(provider.slice()) else false;
        const subject: diagnostic_read.Subject = .{ .model = .{ .operation = ending.operation, .attempt = row.attempt_ordinal } };
        if (!subject.valid()) return true;
        const observed_at = row.observed_at orelse return true;
        const evidence = diagnostic.settledEvidence(row.payload, row.paired, row.claim) orelse return true;
        ending.diagnostic = diagnostic.withRejection(.{ .subject = subject, .observed_at = observed_at, .claimed = row.paired, .evidence = evidence }, row.rejection);
        return true;
    }
};

fn attachActionDetails(items: []activity_facts.Item, results: []const action_details.Row) void {
    for (results) |*row| {
        const subject: diagnostic_read.Subject = .{ .action = .{ .id = row.owner_id, .occurrence = row.occurrence, .edge = std.enums.fromInt(diagnostic_read.ActionEdge, row.edge) orelse continue } };
        if (!subject.valid()) continue;
        const evidence = diagnostic.settledEvidence(row.payload, false, null) orelse continue;
        items[row.slot].value.tool_result.diagnostic = .{ .subject = subject, .observed_at = row.observed_at, .evidence = evidence };
    }
}

pub const ActivityItemReads = struct {
    items: [activity_read.ActivityPage.items]ItemRead = undefined,
    model_call: model_call_row.Row = undefined,
};

const forwarded_frame = "c.digest,CASE WHEN c.private=1 AND c.form=0 AND c.byte_length<=2048 THEN " ++ content_domain.Field.bytes("c") ++ " END AS frame ";

fn forwardedBytes(row: anytype) ![]const u8 {
    const bytes = if (row.frame) |*frame| frame.slice() else return error.CorruptStore;
    if (!std.mem.eql(u8, &(row.digest orelse return error.CorruptStore), &content_string.digest(bytes))) return error.CorruptStore;
    return bytes;
}

fn forwardedEnding(bytes: []const u8, source: []const u8, turn: u64) !@import("command.zig").FrozenResult {
    var arena = std.heap.FixedBufferAllocator.init(&.{});
    const result = try @import("frozen_creation.zig").decode(arena.allocator(), bytes, @import("command.zig").FrozenResult);
    if (result.turn != turn or !std.mem.eql(u8, source, &result.origin.ref)) return error.CorruptStore;
    return result;
}

const forwarded_items = rsql.Read(.{
    .sql = "SELECT k.slot,f.source_ref,f.kind," ++ forwarded_frame ++
        "FROM @rows(?1) k JOIN session_inbox f @index(session_inbox_source) ON f.target_ref=k.session AND f.kind=k.kind AND f.source_id=k.subject AND f.position=k.position " ++
        content_domain.Field.join("c", "f.frame_content_id") ++ "WHERE f.frame_content_id IS NOT NULL",
    .Args = rsql.RowList(struct { slot: u64, session: [session_id.bytes]u8, position: u64, kind: @import("session_inbox.zig").Kind, subject: u64 }),
    .Row = struct { slot: u64, source_ref: SessionText, kind: @import("session_inbox.zig").Kind, digest: ?[32]u8, frame: ?rsql.Blob(2048) },
    .cardinality = .each,
});

const Historical = struct {
    arguments: ?struct { id: u64, field: activity_read.ProposalFieldReference } = null,
    outcome: ?u64 = null,
};

const ForwardedItems = struct {
    decoded: forwarded_items.Row = undefined,
    reads: []ItemRead,
    keys: forwarded_items.Args.Buffer = .{},
    historical: [page_size]?Historical = @splat(null),
    failed: bool = false,

    pub fn visit(self: *ForwardedItems, row: *const forwarded_items.Row) bool {
        self.restore(row) catch {
            self.failed = true;
            return false;
        };
        return true;
    }

    fn restore(self: *ForwardedItems, row: *const forwarded_items.Row) !void {
        if (row.slot >= self.reads.len or self.historical[row.slot] != null) return error.CorruptStore;
        const bytes = try forwardedBytes(row);
        const item = self.reads[row.slot].item;
        const codec = @import("frozen_creation.zig");
        var arena = std.heap.FixedBufferAllocator.init(&.{});
        switch (row.kind) {
            .approval => {
                const request = try codec.decode(arena.allocator(), bytes, @import("mail_activity.zig").Approval);
                if (item.value != .approval_requested or request.action != item.value.approval_requested.action or !std.mem.eql(u8, row.source_ref.slice(), &request.origin.ref)) return error.CorruptStore;
                const stored: StoredCall = .{ .tool = request.tool, .label = request.label, .subject = if (request.subject) |*subject| try CallSubject.from(subject.slice()) else null };
                item.at = request.at;
                item.value = .{ .approval_requested = .{ .session = try .from(&request.origin.ref), .action = request.action, .operation = request.operation, .call_ordinal = request.ordinal, .description = try stored.text(), .tool = request.tool, .server = request.server } };
                const field = activity_read.FieldCertificate.read(&request.certificate, 2);
                self.historical[row.slot] = .{ .arguments = .{ .id = request.fields[2].?, .field = field } };
            },
            .ending => {
                if (item.value != .turn_ended) return error.CorruptStore;
                const result = try forwardedEnding(bytes, row.source_ref.slice(), item.value.turn_ended.turn);
                const f = &result.facts;
                const outcome = try TurnOutcome.decode(f.outcome_code.slice(), if (f.outcome_content_id) |id| @intCast(id) else null);
                const report = try f.report(outcome);
                item.at = result.at;
                item.value = .{ .turn_ended = .{ .session = try .from(&result.origin.ref), .turn = result.turn, .operation = result.operation, .ending = outcome.ending(f.stopped), .code = try .from(f.outcome_code.slice()), .content = null, .report = report } };
                self.historical[row.slot] = .{ .outcome = f.outcome_content_id };
            },
        }
    }
};

const Items = struct {
    session: []const u8,
    end: u64,
    calls: ?*CallRows,
    reads: []ItemRead,
    model: *model_call_row.Row,
    hosted: hosted_call.Row = undefined,
    round: u8 = 0,
    exact: [1]ItemAt = undefined,
    scan: ?*ReasoningScan = null,

    fn start(self: *Items, storage: *ActivityItemReads, session: []const u8, end: u64, at: []const ItemAt, items: []activity_facts.Item, calls: ?*CallRows) !void {
        self.* = .{ .session = session, .end = end, .calls = calls, .reads = storage.items[0..at.len], .model = &storage.model_call };
        for (at, items, self.reads) |place, *item, *read| {
            read.* = .{ .position = place.position, .ordinal = place.ordinal, .field = place.field, .item = item };
            if (place.reasoning) |fact| try read.take(.{ .reasoning = fact });
        }
    }

    fn queueDetails(self: *const Items, r: anytype, items: []activity_facts.Item) !?*Details {
        const session = self.session;
        if (!session_id.valid(session)) return null;
        var models: ending_details.Args.Buffer = .{};
        var actions: action_details.Args.Buffer = .{};
        const id = session[0..session_id.bytes].*;
        for (self.reads, 0..) |*read, slot| switch (read.kind) {
            6 => {
                const ending = &read.item.value.turn_ended;
                if (ending.ending.sign() == .failed and std.mem.eql(u8, ending.session.slice(), session))
                    models.add(.{ .slot = slot, .session = id, .operation_id = ending.operation });
            },
            5 => if (read.state.content.read.content.owner) |owner| {
                if (owner == .action) actions.add(.{ .slot = slot, .session = id, .action_id = owner.action });
            },
            else => {},
        };
        if (models.count == 0 and actions.count == 0) return null;
        const details = try std.heap.page_allocator.create(Details);
        details.* = .{ .models = models, .actions = actions, .endings = .{ .items = items } };
        if (models.count != 0) r.readEach(ending_details, details.models.args(), models.count, &details.endings);
        if (actions.count != 0) r.readEach(action_details, details.actions.args(), actions.count, &details.results);
        return details;
    }

    fn queuePublished(self: *Items, a: anytype, at: []const ItemAt, keys: *published_results.Args.Buffer) !void {
        if (!session_id.valid(self.session)) return;
        for (self.reads, at, 0..) |*read, *place, slot| {
            const instant = place.publication_at orelse continue;
            try read.take(.published);
            keys.add(.{ .slot = slot, .session = self.session[0..session_id.bytes].*, .position = read.position, .ordinal = read.ordinal - 1, .publication_at = instant });
        }
        if (keys.count != 0) a.readEach(published_results, keys.args(), keys.count, self);
    }

    pub fn visit(self: *Items, row: *const published_results.Row) bool {
        return self.reads[row.slot].state.content.read.visit(row);
    }

    fn advance(self: *Items, a: anytype, storage: *ReasoningScan.Storage) !bool {
        if (storage.forwarded) |found| {
            storage.forwarded = null;
            defer std.heap.page_allocator.destroy(found);
            if (found.failed) return error.CorruptStore;
            for (self.reads, found.historical[0..self.reads.len]) |*read, entry| if (entry) |value| try read.take(.{ .forwarded = value });
        } else if (self.scan) |scan| {
            if (try scan.advance(a)) return true;
            if (scan.count == 0) return error.ContentNotFound;
            try self.reads[0].take(.{ .reasoning = self.exact[0].reasoning.? });
            self.scan = null;
        } else if (self.round != 0) {
            for (self.reads) |*read| if (!read.done) {
                if (self.calls == null and self.round == 1 and read.state.first.row == null and read.state.first.missing == null and read.position <= self.end) {
                    std.debug.assert(self.reads.len == 1);
                    self.scan = try storage.obtain();
                    self.scan.?.* = .{ .items = &self.exact, .count = 0, .forward = true };
                    const cursor: ReasoningScan.Cursor = .{ .position = read.position, .ordinal = read.ordinal };
                    self.scan.?.start(self.session, cursor, cursor);
                    return self.scan.?.advance(a);
                }
                try read.take(null);
            };
            if (self.calls) |activity| try activity.take(self.round - 1);
            if (self.round == 1 and session_id.valid(self.session)) {
                for (self.reads, 0..) |*read, slot| {
                    if (read.done or (read.kind != 6 and read.kind != 12)) continue;
                    if (read.kind == 6) read.item.value.turn_ended.turn = read.state.outcome.read.turn;
                    if (storage.forwarded == null) {
                        storage.forwarded = try std.heap.page_allocator.create(ForwardedItems);
                        storage.forwarded.?.* = .{ .reads = self.reads };
                    }
                    storage.forwarded.?.keys.add(.{
                        .slot = slot,
                        .session = self.session[0..session_id.bytes].*,
                        .position = read.position,
                        .kind = if (read.kind == 6) .ending else .approval,
                        .subject = if (read.kind == 6) read.state.outcome.read.turn else read.item.value.approval_requested.action,
                    });
                }
                if (storage.forwarded) |found| {
                    a.readEach(forwarded_items, found.keys.args(), found.keys.count, found);
                    return true;
                }
            }
        }
        var busy = self.round == 0;
        for (self.reads) |*read| if (!read.done) {
            if (read.kind == 7) read.state.stop.end = self.end;
            if (read.kind == 10) read.state.hosted.decoded = &self.hosted;
            if (read.kind == 15) read.state.model_call.decoded = self.model;
            read.queue(a, self.session, self.end);
            busy = true;
        };
        if (self.calls) |activity| if (activity.queue(a, self.round)) {
            busy = true;
        };
        self.round += 1;
        return busy;
    }
};

noinline fn readItem(a: anytype, session: []const u8, end: u64, at: ItemAt, item: *activity_facts.Item, projection: ?*ItemProjection) !void {
    var read: Items = undefined;
    try read.start(a.lane.reportScratch(ActivityItemReads), session, end, &.{at}, item[0..1], null);
    var scan: ReasoningScan.Storage = .{};
    defer scan.deinit();
    while (try read.advance(a, &scan)) try runRows(a);
    if (projection) |first| first.* = read.reads[0].projected();
}

pub const ActivityBody = union(enum) {
    content: struct { content_id: i64, reference: ContentReference },
    tool_set: activity_facts.Item.ToolSet,
};

fn projectedBody(request: *const activity_read.ReadActivityContent, item: *const activity_facts.Item, projection: ItemProjection) !ActivityBody {
    if (request.field != 0 and item.value != .hosted_call) return error.ContentNotFound;
    if (item.value == .model_call) return .{ .tool_set = item.value.model_call.tools orelse return error.ContentNotFound };
    const content = projection.content orelse return error.ContentNotFound;
    return .{ .content = .{ .content_id = content.id, .reference = switch (content.value) {
        .text => |reference| reference,
        .parts => return error.ContentIsParts,
    } } };
}

pub const ActivityTool = struct {
    name: ?activity_read.ProposalFieldReference,
    presentation: tool_presentation.ToolPresentation,
};

pub noinline fn activityTool(a: *ReadAccess, request: *const activity_read.ReadActivityContent) !ActivityTool {
    var metadata: activity_read.ProposalMetadata = undefined;
    var presentation: tool_presentation.ToolPresentation = undefined;
    const operation, const ordinal = if (request.ordinal == 0) call: {
        metadata = try proposal(a, request.session.slice(), request.position);
        break :call .{ metadata.operation, metadata.call_ordinal };
    } else result: {
        const content = try publicConversationContent(a, request.session.slice(), request.position, request.ordinal);
        break :result .{ content.tool_operation orelse return error.ContentNotFound, request.ordinal - 1 };
    };
    var read: PresentationRead = .init(operation, ordinal, null, &presentation);
    read.queue(a);
    try runRows(a);
    try read.checkCall();
    read.proposal.metadata = &metadata;
    read.queueProposal(a);
    try runRows(a);
    try read.finish();
    return .{ .name = metadata.fields[@backingInt(tool_proposal.Field.name)], .presentation = presentation };
}

const proposal_fields = [3][]const u8{ "name_content_id", "call_id_content_id", "arguments_content_id" };

pub const proposal_columns = "item.operation_id,op.turn_id,item.call_ordinal,action.action_id,item.rejection_code," ++
    "item.name_content_id,item.call_id_content_id,item.arguments_content_id," ++ certificationColumns("item", "op", "t", "action", .{ "field0", "field1", "field2" });

pub fn certificationColumns(comptime item: []const u8, comptime op: []const u8, comptime t: []const u8, comptime action: []const u8, comptime fields: [3][]const u8) []const u8 {
    const i = item ++ ".";
    return "CASE WHEN " ++ op ++ ".session_ref=" ++ i ++ "session_ref AND " ++ t ++ ".session_ref=" ++ i ++ "session_ref AND " ++
        store_schema.resolutionIs(op ++ ".resolution_code", .tool_proposals) ++ " AND " ++ op ++ ".attempt_ordinal=" ++ i ++ "attempt_ordinal AND " ++
        "(" ++ fields[0] ++ ".content_id IS NULL OR " ++ fields[0] ++ ".form=0) AND " ++
        "(" ++ fields[1] ++ ".content_id IS NULL OR " ++ fields[1] ++ ".form=0) AND " ++
        "(" ++ fields[2] ++ ".content_id IS NULL OR " ++ fields[2] ++ ".form=0) AND " ++
        "((" ++ i ++ "rejection_code IS NOT NULL AND " ++ action ++ ".action_id IS NULL AND " ++ i ++ "acceptance_position IS NOT NULL AND " ++
        i ++ "rejection_content_id IS NOT NULL AND (rejection.content_id IS NULL OR rejection.private=0)) OR " ++
        "(" ++ i ++ "rejection_code IS NULL AND " ++ action ++ ".action_id IS NOT NULL AND " ++ action ++ ".session_ref=" ++ i ++ "session_ref)) " ++
        "THEN 1 ELSE 0 END AS consistent," ++ i ++ "field_metadata," ++
        fields[0] ++ ".byte_length AS length0," ++ fields[0] ++ ".digest AS digest0," ++ fields[0] ++ ".private AS private0," ++
        fields[1] ++ ".byte_length AS length1," ++ fields[1] ++ ".digest AS digest1," ++ fields[1] ++ ".private AS private1," ++
        fields[2] ++ ".byte_length AS length2," ++ fields[2] ++ ".digest AS digest2," ++ fields[2] ++ ".private AS private2";
}

pub const proposal_joins = "LEFT JOIN model_call op ON op.operation_id=item.operation_id LEFT JOIN turn t ON t.turn_id=op.turn_id " ++
    content_domain.Field.join("rejection", "item.rejection_content_id") ++
    "LEFT JOIN action_operation action ON action.parent_operation_id=item.operation_id AND action.call_ordinal=item.call_ordinal " ++
    content_domain.Field.join("field0", "item." ++ proposal_fields[0]) ++ content_domain.Field.join("field1", "item." ++ proposal_fields[1]) ++ content_domain.Field.join("field2", "item." ++ proposal_fields[2]);

pub const proposal_row = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ proposal_columns ++ " FROM model_output_item item " ++ proposal_joins ++
        "WHERE item.session_ref=?1 AND item.session_position=?2 AND item.item_kind=3",
    .Args = struct { session: []const u8, position: u64 },
    .Row = struct {
        operation_id: rsql.Positive,
        turn_id: rsql.Positive,
        call_ordinal: u64,
        action_id: ?rsql.Positive,
        rejection_code: ?tool_proposal.Rejection,
        name_content_id: rsql.Positive,
        call_id_content_id: rsql.Positive,
        arguments_content_id: rsql.Positive,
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
    },
    .cardinality = .each,
});

pub const ProposalRead = struct {
    position: u64,
    metadata: ?*activity_read.ProposalMetadata = null,
    count: RowCount = .{},
    name_content_id: u64 = 0,
    name: ?ContentReference = null,
    arguments_content_id: u64 = 0,
    arguments: ?content_value.Reference = undefined,

    pub fn visit(read: *ProposalRead, row: *const proposal_row.Row) bool {
        return visitRow(read, row);
    }

    fn keep(read: *ProposalRead, row: *const proposal_row.Row) error{CorruptStore}!void {
        const fields = try certifiedFields(row);
        read.name_content_id = row.name_content_id.get();
        read.name = if (fields[0]) |field| fieldReference(field) else null;
        read.arguments_content_id = row.arguments_content_id.get();
        read.arguments = if (fields[2]) |field| .{ .length = field.length, .digest = field.digest } else null;
        if (read.metadata) |metadata| metadata.* = .{
            .position = read.position,
            .operation = row.operation_id.get(),
            .turn = row.turn_id.get(),
            .call_ordinal = row.call_ordinal,
            .action = if (row.action_id) |action| action.get() else null,
            .rejection = row.rejection_code,
            .fields = fields,
        };
    }

    pub fn found(read: *const ProposalRead) error{ ContentNotFound, CorruptStore }!void {
        if (!try read.count.found()) return error.ContentNotFound;
    }
};

pub fn certifiedFields(row: anytype) error{CorruptStore}![3]?activity_read.ProposalFieldReference {
    if (!row.consistent) return error.CorruptStore;
    var fields: [3]?activity_read.ProposalFieldReference = undefined;
    inline for (0..3) |index| {
        const suffix = std.fmt.comptimePrint("{d}", .{index});
        fields[index] = if (@field(row, "length" ++ suffix)) |length| field: {
            const digest = @field(row, "digest" ++ suffix) orelse return error.CorruptStore;
            const certified = activity_read.FieldCertificate.read(&row.field_metadata, index);
            if (@field(row, "private" ++ suffix) orelse return error.CorruptStore) return error.CorruptStore;
            if (length != certified.length or !std.mem.eql(u8, &digest, &certified.digest)) return error.CorruptStore;
            break :field .{ .length = length, .digest = digest };
        } else null;
    }
    return fields;
}

pub fn ToolOutcome(comptime with: []const u8, comptime scope: []const u8, comptime Args: type, comptime compound: bool) type {
    return rsql.Read(.{
        .loop_debt = true,
        .sql = "WITH " ++ with ++ "scope AS (" ++ scope ++ ") " ++
            "SELECT scope.operation_id AS scope_operation,scope.expected,item.call_ordinal AS ordinal,item.item_kind," ++
            "item.acceptance_position AS call_acceptance," ++
            "action.resolution_code IS NOT NULL AS action_resolved,action.resolution_content_id IS NOT NULL AS action_content," ++
            "action.acceptance_position AS action_acceptance," ++ proposal_columns ++ " " ++
            "FROM scope LEFT JOIN model_output_item item ON item.operation_id=scope.operation_id AND item.item_kind=3 " ++
            proposal_joins ++ "ORDER BY scope.operation_id,item.call_ordinal",
        .Args = Args,
        .Row = ToolOutcomeRow,
        .cardinality = .each,
        .compound = compound,
    });
}

pub fn expectedCallsSql(comptime operation: []const u8) []const u8 {
    return "(SELECT count(*) FROM model_output_item expected WHERE expected.operation_id=" ++ operation ++ " AND expected.item_kind=3) AS expected";
}

pub fn callsWrittenSql(comptime operation: []const u8, comptime session: []const u8) []const u8 {
    return "(SELECT 1 FROM model_output_item pending @index(model_output_compaction_anchor) WHERE pending.operation_id=" ++ operation ++
        " AND pending.session_ref=" ++ session ++ " AND pending.item_kind=3 AND pending.call_ordinal IS NULL LIMIT 1) IS NULL";
}

pub const ToolOutcomeRow = struct {
    scope_operation: rsql.Positive,
    expected: u64,
    ordinal: ?u64,
    item_kind: ?u64,
    call_acceptance: ?rsql.Positive,
    action_resolved: bool,
    action_content: bool,
    action_acceptance: ?rsql.Positive,
    operation_id: ?rsql.Positive,
    turn_id: ?rsql.Positive,
    call_ordinal: ?u64,
    action_id: ?rsql.Positive,
    rejection_code: ?tool_proposal.Rejection,
    name_content_id: ?rsql.Positive,
    call_id_content_id: ?rsql.Positive,
    arguments_content_id: ?rsql.Positive,
    consistent: bool,
    field_metadata: ?activity_read.FieldCertificate.Bytes,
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

fn proposalOf(row: anytype) error{CorruptStore}!proposal_row.Row {
    var out: proposal_row.Row = undefined;
    inline for (@typeInfo(proposal_row.Row).@"struct".field_names) |name| {
        const Field = @FieldType(proposal_row.Row, name);
        const value = @field(row, name);
        @field(out, name) = if (@typeInfo(Field) == .optional or Field == @TypeOf(value)) value else value orelse return error.CorruptStore;
    }
    return out;
}

pub fn certifyCall(row: anytype) error{CorruptStore}!void {
    _ = try certifiedFields(&try proposalOf(row));
}

pub const ToolOutcomeCheck = struct {
    operation: u64 = 0,
    expected: u32 = 0,
    calls: u32 = 0,
    valid: u32 = 0,
    failed: bool = false,

    pub fn visit(check: *ToolOutcomeCheck, row: *const ToolOutcomeRow) bool {
        if (check.failed) return false;
        check.take(row) catch {
            check.failed = true;
            return false;
        };
        return true;
    }

    pub fn take(check: *ToolOutcomeCheck, row: *const ToolOutcomeRow) error{CorruptStore}!void {
        const operation = row.scope_operation.get();
        if (operation != check.operation) {
            try check.close();
            check.* = .{ .operation = operation, .expected = std.math.cast(u32, row.expected) orelse return error.CorruptStore };
        }
        if (row.ordinal == null) return;
        if (check.calls == check.expected) return error.CorruptStore;
        check.calls += 1;
        try certifyCall(row);
        const rejected = row.rejection_code != null and row.call_acceptance != null and row.action_id == null;
        const resolved = row.rejection_code == null and row.action_id != null and row.action_resolved and row.action_content and row.action_acceptance != null;
        const unresolved = row.rejection_code == null and row.action_id != null and !row.action_resolved and !row.action_content and row.action_acceptance == null;
        if (row.item_kind == 3 and (rejected or resolved or unresolved)) check.valid += 1;
    }

    fn close(check: *ToolOutcomeCheck) error{CorruptStore}!void {
        if (check.operation == 0) return;
        if (check.expected == 0 or check.calls != check.expected or check.valid != check.expected) return error.CorruptStore;
        check.operation = 0;
    }

    pub fn finish(check: *ToolOutcomeCheck) error{CorruptStore}!void {
        if (check.failed) return error.CorruptStore;
        try check.close();
    }
};

fn optionalPositive(value: ?rsql.Positive) ?u64 {
    return if (value) |positive| positive.get() else null;
}

const operation_outcome = ToolOutcome("", "SELECT DISTINCT ?1 AS operation_id," ++ expectedCallsSql("?1"), struct { operation: u64 }, false);

pub fn readProposal(a: anytype, session: []const u8, read: *ProposalRead) void {
    readRow(a, proposal_row, .{ .session = session, .position = read.position }, read);
}

pub fn proposal(a: anytype, session: []const u8, position: u64) !activity_read.ProposalMetadata {
    var metadata: activity_read.ProposalMetadata = undefined;
    var read: ProposalRead = .{ .position = position, .metadata = &metadata };
    readProposal(a, session, &read);
    try a.run();
    try read.found();
    return metadata;
}

const CorpusScratch = struct { item: activity_facts.Item, cursor: content_parts.Cursor };
