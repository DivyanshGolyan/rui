const std = @import("std");
const turn_ending = @import("../../turn_ending.zig");
const session_id = @import("../../session_id.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const store_access = @import("../access.zig");
const rsql = @import("../rsql.zig");
const session_inbox = @import("session_inbox.zig");
const failure_class = @import("../../failure_class.zig");
const failure_report = @import("../../failure_report.zig");
const Bounded = @import("../../bounded.zig").Bounded;

pub const TurnOutcome = union(enum) {
    completed: i64,
    cancelled,
    retry_exhausted,
    resource_exceeded,
    failed: []const u8,
    pub const Tag = std.meta.Tag(TurnOutcome);

    pub const completed_code = "completed";

    fn fixedCode(tag: Tag) ?[]const u8 {
        return switch (tag) {
            .completed => completed_code,
            .cancelled => "cancelled",
            .retry_exhausted => "retry_exhausted",
            .resource_exceeded => "ResourceExceeded",
            .failed => null,
        };
    }

    pub fn code(outcome: TurnOutcome) []const u8 {
        return fixedCode(outcome) orelse outcome.failed;
    }

    pub fn content(outcome: TurnOutcome) ?i64 {
        return switch (outcome) {
            .completed => |id| id,
            .cancelled, .retry_exhausted, .resource_exceeded, .failed => null,
        };
    }

    pub fn answer(outcome: TurnOutcome, byte_length: ?u64, digest: ?[32]u8) error{CorruptStore}!Answer {
        if (outcome != .completed) return .none;
        const length = byte_length orelse return .unavailable;
        return .{ .present = .{ .id = @intCast(outcome.completed), .length = length, .digest = digest orelse return error.CorruptStore } };
    }

    pub const Answer = union(enum) {
        none,
        unavailable,
        present: struct { id: u64, length: u64, digest: [32]u8 },
    };

    pub fn reports(outcome: TurnOutcome) bool {
        return switch (outcome) {
            .retry_exhausted, .resource_exceeded, .failed => true,
            .completed, .cancelled => false,
        };
    }

    pub fn ending(outcome: TurnOutcome, stopped: bool) turn_ending.TurnEnding {
        return switch (outcome) {
            .completed => .done,
            .cancelled => if (stopped) .stopped else .interrupted,
            .retry_exhausted => .provider_unavailable,
            .resource_exceeded => .context_full,
            .failed => |failed| switch (failure_class.of(failed)) {
                .quota => .out_of_quota,
                .policy, .plan, .model, .sign_in, .api_key, .refused => .provider_refused,
                .unreachable_provider, .retries_exhausted => .provider_unavailable,
                .overflow => .context_full,
                .interrupted, .other => .failed,
            },
        };
    }

    pub fn decode(saved: []const u8, content_id: ?i64) error{CorruptStore}!TurnOutcome {
        if (saved.len == 0) return error.CorruptStore;
        const tag: Tag = for (std.enums.values(Tag)) |candidate| {
            if (fixedCode(candidate)) |fixed| if (std.mem.eql(u8, fixed, saved)) break candidate;
        } else .failed;
        if (tag != .completed and content_id != null) return error.CorruptStore;
        return switch (tag) {
            .completed => .{ .completed = content_id orelse return error.CorruptStore },
            .retry_exhausted => .retry_exhausted,
            .resource_exceeded => .resource_exceeded,
            .failed => .{ .failed = saved },
            .cancelled => .cancelled,
        };
    }

    pub fn decodeReport(outcome: TurnOutcome, saved: *const SavedReport) error{CorruptStore}!failure_report.Report {
        const report = failure_report.Report.restore(
            if (saved.code) |*part| part.slice() else null,
            saved.code_cut,
            if (saved.message) |*part| part.slice() else null,
            saved.message_cut,
        ) catch return error.CorruptStore;
        if (!outcome.reports() and !report.isEmpty()) return error.CorruptStore;
        return report;
    }
};

pub const report_columns = "t.outcome_report_code,t.outcome_report_message,t.outcome_report_code_cut,t.outcome_report_message_cut";

pub const SavedReport = struct {
    code: ?Bounded(failure_report.max_part_bytes),
    message: ?Bounded(failure_report.max_stored_bytes),
    code_cut: bool,
    message_cut: bool,
};

pub const stopped_turn = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ rsql.session_head_columns ++ " FROM turn t JOIN session s ON s.session_ref=t.session_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "WHERE t.turn_id=?1 AND t.outcome_code IS NULL " ++
        "AND EXISTS(SELECT 1 FROM command stop WHERE stop.selected_turn_id=t.turn_id) " ++
        "AND NOT EXISTS(SELECT 1 FROM action_operation action " ++
        "WHERE action.parent_operation_id=t.operation_id AND action.resolution_code IS NULL AND action.action_id<>?2)",
    .Args = struct { turn_id: u64, resolving_action_id: u64 },
    .Row = struct { session: rsql.SessionHead },
    .cardinality = .optional,
});

fn CloseTurn(comptime otherwise: anyerror) type {
    return rsql.Write(.{
        .sql = "UPDATE turn SET outcome_code=?2,outcome_content_id=?3,outcome_position=?4,outcome_at=@now," ++
            "outcome_report_code=?6,outcome_report_message=?7,outcome_report_code_cut=?8,outcome_report_message_cut=?9 " ++
            "WHERE turn_id=?1 AND session_ref=@session(?5) AND outcome_code IS NULL",
        .Args = struct {
            turn_id: u64,
            code: []const u8,
            content_id: ?u64,
            position: u64,
            session: rsql.SessionHead,
            report_code: ?[]const u8,
            report_message: ?[]const u8,
            report_code_cut: bool,
            report_message_cut: bool,
        },
        .expect = .{ .exact = .{ .rows = 1, .otherwise = otherwise } },
    });
}

pub fn queueClose(a: anytype, positions: *store_access.Positions, turn_id: u64, outcome: TurnOutcome) !void {
    return queueCloseOr(a, positions, turn_id, outcome, &failure_report.Report.empty, error.CorruptStore);
}

pub fn queueCloseOr(a: anytype, positions: *store_access.Positions, turn_id: u64, outcome: TurnOutcome, report: *const failure_report.Report, comptime otherwise: anyerror) !void {
    const content_id = outcome.content();
    std.debug.assert(std.meta.activeTag(TurnOutcome.decode(outcome.code(), content_id) catch unreachable) == std.meta.activeTag(outcome));
    std.debug.assert(outcome.reports() or report.isEmpty());
    a.write(CloseTurn(otherwise), .{
        .turn_id = turn_id,
        .code = outcome.code(),
        .content_id = if (content_id) |id| @intCast(id) else null,
        .position = try positions.take(1),
        .session = positions.head,
        .report_code = if (report.code.text.len == 0) null else report.code.text.slice(),
        .report_message = if (report.message.text.len == 0) null else report.message.text.slice(),
        .report_code_cut = report.code.cut,
        .report_message_cut = report.message.cut,
    });
    positions.event(.turn_closed);
    try positions.queueEnding(a, turn_id);
}

fn guardSql(comptime target: []const u8, comptime stopper: []const u8) []const u8 {
    return target ++ "<>" ++ stopper ++
        " AND NOT EXISTS(SELECT 1 FROM session_inbox mine WHERE " ++ session_inbox.openStop("mine.") ++ " AND mine.target_ref=" ++ stopper ++
        " AND (mine.source_ref=" ++ target ++ " OR EXISTS(SELECT 1 FROM session_inbox done WHERE done.kind='stop' AND done.target_ref=" ++ target ++
        " AND done.source_ref=mine.source_ref AND done.cause_position=mine.cause_position)))";
}

fn uncoveredSql(comptime target: []const u8, comptime stopper: []const u8) []const u8 {
    return guardSql(target, stopper) ++ " AND NOT " ++ session_inbox.stopOwed(target);
}

fn coveredSql(comptime target: []const u8, comptime stopper: []const u8, comptime position: []const u8) []const u8 {
    return guardSql(target, stopper) ++ " AND " ++ session_inbox.stopOwed(target) ++
        " AND NOT EXISTS(SELECT 1 FROM session_inbox seen WHERE seen.kind='stop' AND seen.target_ref=" ++ target ++ " AND seen.source_ref=" ++ stopper ++ " AND seen.cause_position=" ++ position ++ ")";
}

pub fn unowedChildrenSql(comptime parent: []const u8) []const u8 {
    return "(SELECT count(*) FROM session child @index(session_obligation_parent) WHERE child.parent_ref=" ++ parent ++ " AND " ++ uncoveredSql("child.session_ref", parent) ++ ")";
}

pub fn coveredChildrenSql(comptime parent: []const u8) []const u8 {
    return "(SELECT count(*) FROM session child @index(session_obligation_parent) WHERE child.parent_ref=" ++ parent ++ " AND " ++ guardSql("child.session_ref", parent) ++ " AND " ++ session_inbox.stopOwed("child.session_ref") ++ ")";
}

fn frontierSql(comptime before: []const u8) []const u8 {
    return "FROM session child WHERE (child.parent_ref=?1 OR child.parent_ref IN (SELECT owed.target_ref FROM session_inbox owed WHERE owed.kind='stop' AND owed.source_ref=?1 AND owed.cause_position=?2" ++ before ++ ")) AND ";
}

pub const next_level = rsql.Read(.{
    .sql = "SELECT @count_where(NOT " ++ session_inbox.stopOwed("child.session_ref") ++ ") AS count,@count_where(" ++ session_inbox.stopOwed("child.session_ref") ++
        " AND NOT EXISTS(SELECT 1 FROM session_inbox seen WHERE seen.kind='stop' AND seen.target_ref=child.session_ref AND seen.source_ref=?1 AND seen.cause_position=?2)) AS covered " ++
        frontierSql("") ++ guardSql("child.session_ref", "?1"),
    .Args = struct { stopper: []const u8, position: u64 },
    .Row = Level,
    .cardinality = .one,
});

pub const Level = struct { count: u32, covered: u32 };

const owe_level_stops = rsql.Write(.{
    .loop_debt = true,
    .sql = "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,message_delivered,suppress_message,cause_position) " ++
        "SELECT ?3+ROW_NUMBER() OVER (ORDER BY child.session_ref)-1,child.session_ref,?1,'stop',NULL,NULL,NULL,0,?2 " ++ frontierSql(" AND owed.inbox_id<?4") ++ uncoveredSql("child.session_ref", "?1"),
    .Args = struct { stopper: []const u8, position: u64, first_id: u64, before: u64 },
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const pass_covered = rsql.Write(.{
    .sql = "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,message_delivered,suppress_message,cause_position,applied_at,outcome) " ++
        "SELECT ?3+ROW_NUMBER() OVER (ORDER BY child.session_ref)-1,child.session_ref,?1,'stop',NULL,NULL,NULL,0,?2,@now,'applied' " ++ frontierSql(" AND owed.inbox_id<?4") ++ coveredSql("child.session_ref", "?1", "?2"),
    .Args = struct { stopper: []const u8, position: u64, first_id: u64, before: u64 },
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

pub fn queueOwedLevel(a: anytype, stopper: *const [session_id.bytes]u8, position: u64, unowed: u64) !void {
    if (unowed == 0) return;
    const first_id = try a.identity(.inbox_id);
    for (1..unowed) |_| _ = try a.identity(.inbox_id);
    a.writeCount(owe_level_stops, .{ .stopper = stopper, .position = position, .first_id = first_id, .before = first_id }, unowed);
}

pub fn queueTreeLevel(a: anytype, stopper: *const [session_id.bytes]u8, position: u64, level: Level) !void {
    const before = try a.identity(.inbox_id);
    for (1..@as(u64, level.count) + level.covered) |_| _ = try a.identity(.inbox_id);
    if (level.count != 0) a.writeCount(owe_level_stops, .{ .stopper = stopper, .position = position, .first_id = before, .before = before }, level.count);
    if (level.covered != 0) a.writeCount(pass_covered, .{ .stopper = stopper, .position = position, .first_id = before + level.count, .before = before }, level.covered);
}

pub fn queueStopCompletion(a: anytype, ready: stopped_turn.Result, turn_id: u64) !void {
    const row = ready orelse return;
    try queueClose(a, try a.positions(row.session), turn_id, .cancelled);
}

pub fn queueContinuation(a: anytype, turn_id: u64, session: rsql.SessionHead) error{TooManyPositionClaims}!void {
    (try a.positions(session)).event(.{ .continuation_recorded = .{ .turn = turn_id } });
}
