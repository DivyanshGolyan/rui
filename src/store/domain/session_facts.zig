const std = @import("std");
const action = @import("action.zig");
const content_domain = @import("content.zig");
const agents_md = @import("agents_md.zig");
const rsql = @import("../rsql.zig");
const action_read = @import("action_read.zig");
const change_ring = @import("../../change_ring.zig");
const connection = @import("../../connection.zig");
const connection_pause = @import("../../connection_pause.zig");
const Bounded = @import("../../bounded.zig").Bounded;
const session_id = @import("../../session_id.zig");
const tool_fulfillment = @import("tool_fulfillment.zig");
const readiness_rule = @import("../../readiness_rule.zig");
const admission_rule = @import("../../admission_rule.zig");
const turn_policy = @import("../../turn_policy.zig");
const rules = @import("../rules/rule.zig");
const session_state = @import("../../session_state.zig");
const operation_effort = @import("operation_effort.zig");
const model_capability = @import("../../model_capability.zig");

pub const batch = 8;

pub const Ref = Bounded(session_id.bytes);
comptime {
    std.debug.assert(session_id.bytes == change_ring.id_bytes);
}

pub const Named = blk: {
    var names: [batch][]const u8 = undefined;
    for (&names, 1..) |*name, n| name.* = std.fmt.comptimePrint("session{d}", .{n});
    break :blk @Struct(.auto, null, &names, &@as([batch]type, @splat(Ref)), &@splat(.{}));
};

pub fn named(ids: []const change_ring.Id) Named {
    std.debug.assert(ids.len != 0 and ids.len <= batch);
    var out: Named = undefined;
    inline for (@typeInfo(Named).@"struct".field_names, 0..) |name, index| {
        @field(out, name) = .{ .bytes = ids[@min(index, ids.len - 1)], .len = session_id.bytes };
    }
    return out;
}

pub const in_batch = blk: {
    var list: []const u8 = "";
    for (1..batch + 1) |n| list = list ++ (if (n == 1) "" else ",") ++ std.fmt.comptimePrint("?{d}", .{n});
    break :blk " IN (" ++ list ++ ")";
};

const proposal_items = "WHERE item.operation_id=active.operation_id AND item.item_ordinal>=0 AND item.session_ref=active.session_ref AND item.item_kind=3";
const proposal_actions = "LEFT JOIN action_operation action ON action.parent_operation_id=item.operation_id AND action.session_ref=item.session_ref AND action.call_ordinal=item.call_ordinal " ++ proposal_items;

fn appliedFrontierSql(comptime session: []const u8) []const u8 {
    return "coalesce((SELECT max(e.source_revision) FROM conversation_entry e WHERE e.session_ref=" ++ session ++ "),1)";
}

pub fn unappliedInstructionsSql(comptime session: []const u8) []const u8 {
    return "r.session_ref=" ++ session ++ " AND r.revision>" ++ appliedFrontierSql(session) ++ " AND r.instructions_updated=1";
}

pub fn pendingInstructionsSql(comptime session: []const u8, comptime revision: []const u8) []const u8 {
    return unappliedInstructionsSql(session) ++ " AND r.revision<=" ++ revision;
}

pub fn instructionsBytesSql(comptime where: []const u8) []const u8 {
    return "(SELECT coalesce(sum(c.byte_length),0) FROM session_revision r " ++ content_domain.Field.joinStored("c", "r.instructions_content_id") ++ "WHERE " ++ where ++ ")";
}

pub fn changedSinceStoredBaseSql(comptime session: []const u8, comptime base: []const u8) []const u8 {
    return "(" ++ base ++ "=0 OR EXISTS(SELECT 1 FROM conversation_entry e WHERE e.session_ref=" ++ session ++ " " ++
        "AND e.entry_kind IN (1,2,4,5) AND e.session_position>" ++ base ++ ") " ++
        "OR EXISTS(SELECT 1 FROM model_output_item item @index(model_output_history) " ++
        "CROSS JOIN model_call suffix ON suffix.operation_id=item.operation_id " ++
        "WHERE item.session_ref=" ++ session ++ " AND suffix.session_ref=" ++ session ++ " AND suffix.purpose=0 " ++
        "AND item.session_position>" ++ base ++ "))";
}

pub fn stoppedSql(comptime sessions: []const u8) []const u8 {
    return "stopped AS (SELECT session_ref,max(admission_cutoff) AS cutoff FROM command WHERE session_ref" ++ sessions ++ " GROUP BY session_ref)";
}

pub fn uncoveredInputSql(comptime sessions: []const u8) []const u8 {
    return "m.session_ref" ++ sessions ++ " AND m.turn_id IS NULL AND (stopped.cutoff IS NULL OR m.admission_id>stopped.cutoff)";
}

pub const waiting_totals_sql = "coalesce(sum((SELECT count(*) FROM context_capture k WHERE k.admission_id=m.admission_id AND k.session_ref=m.session_ref)),0) AS skills," ++
    "coalesce(sum(CASE WHEN m.source_kind IS NOT NULL THEN message.byte_length END),0) AS message_bytes," ++
    "count(CASE WHEN m.source_kind IS NOT NULL AND message.form<>0 THEN 1 END) AS message_parts," ++
    "coalesce(sum((SELECT sum(skill.byte_length) FROM context_capture k " ++ content_domain.Field.join("skill", "k.content_id") ++ "WHERE k.admission_id=m.admission_id AND k.session_ref=m.session_ref)),0) AS skill_bytes";

pub const session_facts = SessionFacts(false);
fn SessionFacts(comptime local: bool) type {
    return rsql.Read(.{
        .sql = "WITH " ++ stoppedSql(in_batch) ++ "," ++
            "queued AS (SELECT m.session_ref,min(m.admission_id) AS admission_id,max(m.admission_id) AS last,min(m.admitted_at) AS earliest_at," ++ waiting_totals_sql ++
            " FROM admission m LEFT JOIN stopped ON stopped.session_ref=m.session_ref " ++ content_domain.Field.join("message", "m.content_id") ++
            "WHERE " ++ uncoveredInputSql(in_batch) ++ " GROUP BY m.session_ref)," ++
            "opened AS (SELECT session_ref,count(*) AS actions,sum(CASE WHEN " ++ action_read.unstarted("") ++ " THEN 1 ELSE 0 END) AS unattempted FROM action_operation WHERE resolved_at=0 AND session_ref" ++ in_batch ++ " GROUP BY session_ref) " ++
            "SELECT s.session_ref,s.provider,s.import_id IS NOT NULL AND s.import_sealed_at IS NULL AS importing,queued.admission_id AS queued,queued.last AS queued_last,coalesce(queued.skills,0) AS queued_skills," ++
            "coalesce(queued.message_bytes,0) AS message_bytes,coalesce(queued.message_parts,0) AS message_parts,coalesce(queued.skill_bytes,0) AS skill_bytes," ++
            "NOT " ++ changedSinceStoredBaseSql("s.session_ref", "coalesce(state.context_base_position,0)") ++ " AS at_base," ++
            "CASE WHEN s.revision=1 THEN 0 ELSE (SELECT count(*) FROM session_revision r WHERE " ++ pendingInstructionsSql("s.session_ref", "s.revision") ++ ") END AS instructions," ++
            "CASE WHEN s.revision=1 THEN 0 ELSE " ++ instructionsBytesSql(unappliedInstructionsSql("s.session_ref")) ++ " END AS instructions_bytes," ++
            agents_md.pendingCountSql("s.session_ref") ++ " AS agents_md," ++
            agents_md.pendingBytesSql("s.session_ref") ++ " AS agents_md_bytes," ++
            "(SELECT queued_first.admitted_at FROM admission queued_first WHERE queued_first.admission_id=queued.admission_id) AS queued_first_at,queued.earliest_at AS queued_earliest_at," ++
            "initial.admitted_at AS turn_admitted_at," ++ @import("session_obligation.zig").treeSql(local) ++ " AS tree," ++
            "active.operation_id AS operation,active.turn_id,active.first_admission_id,active.input_cutoff,coalesce(state.turn_continues,0)=1 AS continues," ++
            "EXISTS(SELECT 1 FROM command source_stop WHERE source_stop.session_ref=active.session_ref AND source_stop.selected_turn_id=active.turn_id) AS selected," ++
            "initial.retry_turn_id IS NOT NULL AS retry_start," ++
            "EXISTS(SELECT 1 FROM model_call response WHERE response.turn_id=active.turn_id AND response.session_ref=active.session_ref AND response.purpose=0) AS responded," ++
            "current.operation_id IS NOT NULL AND current.session_ref=active.session_ref AS own,current.resolution_code,current.retry_due_at_ms,current.attempt_ordinal," ++
            "(SELECT count(*) FROM model_output_item item " ++ proposal_items ++ ") AS proposals," ++
            "(SELECT count(*) FROM model_output_item tool_call WHERE tool_call.operation_id=active.operation_id AND tool_call.session_ref=active.session_ref AND tool_call.call_ordinal IS NOT NULL) AS calls," ++
            "(SELECT coalesce(sum(CASE WHEN item.rejection_code IS NULL AND " ++ rules.render(tool_fulfillment.actionPosition("action")) ++ " IS NULL THEN 1 ELSE 0 END),0) FROM model_output_item item " ++ proposal_actions ++ ") AS unanswered," ++
            "(SELECT coalesce(sum(CASE WHEN item.call_ordinal IS NULL OR (item.rejection_code IS NULL AND action.action_id IS NULL) THEN 1 ELSE 0 END),0) FROM model_output_item item " ++ proposal_actions ++ ") AS unbound," ++
            "coalesce(opened.actions,0) AS open_actions,coalesce(opened.unattempted,0) AS unattempted " ++
            "FROM session s " ++
            "LEFT JOIN session_state state ON state.session_ref=s.session_ref " ++
            "LEFT JOIN turn active ON active.session_ref=s.session_ref AND active.outcome_at=0 " ++
            "LEFT JOIN admission initial ON initial.admission_id=active.first_admission_id AND initial.session_ref=active.session_ref " ++
            "LEFT JOIN model_call current ON current.operation_id=active.operation_id " ++
            "LEFT JOIN queued ON queued.session_ref=s.session_ref " ++
            "LEFT JOIN opened ON opened.session_ref=s.session_ref " ++
            "WHERE s.session_ref" ++ in_batch,
        .Args = Named,
        .Row = SessionRow,
        .cardinality = .each,
    });
}

const readiness_inputs = [_]rsql.Input{
    .{ .table = "admission" },
    .{ .table = "command" },
    .{ .table = "action_operation" },
    .{ .table = "action_stop" },
    .{ .table = "session", .columns = &.{ "provider", "import_id", "import_sealed_at", "head" } },
    .{ .table = "turn", .columns = &.{ "turn_id", "session_ref", "operation_id", "outcome_code" } },
    .{ .table = "model_call", .columns = &.{ "operation_id", "turn_id", "session_ref", "tool_set_id" } },
    .{ .table = "model_output_item", .columns = &.{ "operation_id", "call_ordinal", "name_content_id", "arguments_content_id" } },
};

pub fn movesReadiness(comptime sql: []const u8) bool {
    return comptime rsql.writesInput(sql, &readiness_inputs);
}

const control_inputs = [_]rsql.Input{
    .{ .table = "command", .columns = &.{ "session_ref", "admission_cutoff", "action_cutoff", "selected_turn_id" } },
    .{ .table = "action_stop" },
    .{ .table = "action_operation", .columns = &.{ "resolution_code", "resolved_at" } },
    .{ .table = "model_call", .columns = &.{ "turn_id", "attempt_ordinal", "resolution_code", "interrupted_by_command_key" } },
};

pub fn movesControl(comptime sql: []const u8) bool {
    return comptime rsql.writesInput(sql, &control_inputs);
}

const mail_eligibility_inputs = [_]rsql.Input{
    .{ .table = "session", .columns = &.{ "archive_seq", "import_id", "import_sealed_at", "birth_id" } },
    .{ .table = "command", .columns = &.{ "selected_turn_id", "action_cutoff", "session_ref" } },
    .{ .table = "turn", .columns = &.{"outcome_position"} },
    .{ .table = "action_operation", .columns = &.{ "acceptance_position", "peer_outbox_id", "resolved_at" } },
};

pub fn movesMailEligibility(comptime sql: []const u8) bool {
    return comptime rsql.writesInput(sql, &mail_eligibility_inputs);
}

test "only writes to what a dispatch handoff reads, an attempted Action's or model call's stop or resolution, move its control" {
    const cases = [_]struct { sql: []const u8, moves: bool }{
        .{ .sql = "INSERT INTO command(command_key,session_ref,admission_cutoff) VALUES(?1,@session(?2),?3)", .moves = true },
        .{ .sql = "INSERT INTO command(command_key,kind,action_id) VALUES(?1,?2,?3)", .moves = false },
        .{ .sql = "INSERT INTO session_inbox(inbox_id,target_ref,kind) VALUES(?1,?2,?3)", .moves = false },
        .{ .sql = "INSERT INTO action_stop(stop_key,source_action_id,target_action_id) VALUES(?1,?2,?3)", .moves = true },
        .{ .sql = "UPDATE action_operation SET resolution_code=?2,resolved_at=@now WHERE action_id=?1", .moves = true },
        .{ .sql = "UPDATE action_operation SET attempt_ordinal=1 WHERE action_id=?1", .moves = false },
        .{ .sql = "UPDATE action_operation SET peer_outbox_id=?2 WHERE action_id=?1", .moves = false },
        .{ .sql = "INSERT INTO admission(admission_id,session_ref) VALUES(?1,@session(?2))", .moves = false },
        .{ .sql = "DELETE FROM command WHERE command_key=?1", .moves = true },
        .{ .sql = "UPDATE model_call SET resolution_code=?2 WHERE operation_id=?1", .moves = true },
        .{ .sql = "UPDATE model_call SET interrupted_by_command_key=?2 WHERE operation_id=?1", .moves = true },
        .{ .sql = "UPDATE model_call SET attempt_ordinal=?2 WHERE operation_id=?1", .moves = true },
        .{ .sql = "UPDATE model_call SET auth_refresh_claimed=1 WHERE operation_id=?1", .moves = false },
    };
    inline for (cases) |case| try std.testing.expectEqual(case.moves, comptime movesControl(case.sql));
}

test "only writes to what a parked mail target's eligibility reads move mail eligibility" {
    const cases = [_]struct { sql: []const u8, moves: bool }{
        .{ .sql = "UPDATE session SET archive_seq=?2 WHERE session_ref=@session(?1)", .moves = true },
        .{ .sql = "UPDATE session SET updated_at=?2,label=label WHERE session_ref=@session(?1)", .moves = false },
        .{ .sql = "INSERT INTO command(command_key,selected_turn_id,session_ref) VALUES(?1,?2,@session(?3))", .moves = true },
        .{ .sql = "INSERT INTO command(command_key,kind,action_id) VALUES(?1,?2,?3)", .moves = false },
        .{ .sql = "UPDATE turn SET outcome_position=?2 WHERE turn_id=?1", .moves = true },
        .{ .sql = "UPDATE turn SET outcome_code=?2 WHERE turn_id=?1 AND outcome_position IS NULL", .moves = false },
        .{ .sql = "UPDATE action_operation SET resolved_at=@now WHERE action_id=?1", .moves = true },
        .{ .sql = "UPDATE action_operation SET attempt_ordinal=?2 WHERE action_id=?1 AND resolved_at=0", .moves = false },
        .{ .sql = "UPDATE model_call SET resolution_code=?2 WHERE operation_id=?1", .moves = false },
    };
    inline for (cases) |case| try std.testing.expectEqual(case.moves, comptime movesMailEligibility(case.sql));
}

const head_inputs = [_]rsql.Input{
    .{ .table = "session", .columns = &.{ "provider", "import_id", "import_sealed_at" } },
    .{ .table = "session_state", .columns = &.{"detail"} },
};

pub fn movesHead(comptime sql: []const u8) bool {
    return comptime rsql.writesInput(sql, &head_inputs);
}

test "only writes to a Session's provider, import or state row move the head a commit read" {
    const cases = [_]struct { sql: []const u8, moves: bool }{
        .{ .sql = "UPDATE session SET provider=?2 WHERE session_ref=@session(?1)", .moves = true },
        .{ .sql = "UPDATE session SET import_sealed_at=@now WHERE session_ref=@session(?1)", .moves = true },
        .{ .sql = "UPDATE session SET updated_at=?2,label=label WHERE session_ref=@session(?1)", .moves = false },
        .{ .sql = "UPDATE session_state SET detail=?2 WHERE session_ref=?1", .moves = true },
        .{ .sql = "UPDATE session_state SET next_position=next_position+1 WHERE session_ref=?1", .moves = false },
        .{ .sql = "INSERT INTO model_call(operation_id,turn_id,session_ref) VALUES(?1,?2,@session(?3))", .moves = false },
    };
    inline for (cases) |case| try std.testing.expectEqual(case.moves, comptime movesHead(case.sql));
}

test "only writes to what a Session's readiness reads move it" {
    const cases = [_]struct { sql: []const u8, moves: bool }{
        .{ .sql = "INSERT INTO admission(admission_id,session_ref) VALUES(?1,@session(?2))", .moves = true },
        .{ .sql = "UPDATE action_operation SET attempt_ordinal=1 WHERE action_id=?1", .moves = true },
        .{ .sql = "UPDATE action_operation SET peer_outbox_id=?2 WHERE action_id=?1", .moves = true },
        .{ .sql = "INSERT INTO action_stop(source_action_id,target_action_id) VALUES(?1,?2)", .moves = true },
        .{ .sql = "UPDATE session_inbox SET applied_at=1 WHERE target_ref=?1 AND applied_at=0", .moves = false },
        .{ .sql = "UPDATE session SET provider=?2 WHERE session_ref=@session(?1)", .moves = true },
        .{ .sql = "UPDATE session SET updated_at=?2,label=label WHERE session_ref=@session(?1)", .moves = false },
        .{ .sql = "UPDATE turn SET outcome_code=?2 WHERE turn_id=?1", .moves = true },
        .{ .sql = "INSERT INTO model_call(operation_id,turn_id,session_ref) VALUES(?1,?2,@session(?3))", .moves = true },
        .{ .sql = "UPDATE model_call SET latency_ms=?2 WHERE operation_id=?1", .moves = false },
        .{ .sql = "INSERT INTO model_output_item(operation_id,item_ordinal,call_ordinal) VALUES(?1,?2,?3)", .moves = true },
        .{ .sql = "INSERT INTO content(content_id,digest) VALUES(?1,?2)", .moves = false },
        .{ .sql = "DELETE FROM content WHERE content_id=?1", .moves = true },
    };
    inline for (cases) |case| try std.testing.expectEqual(case.moves, comptime movesReadiness(case.sql));
}

pub const session_heads = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT s.session_ref,s.provider,s.import_id IS NOT NULL AND s.import_sealed_at IS NULL AS importing,state.detail " ++
        "FROM session s LEFT JOIN session_state state ON state.session_ref=s.session_ref WHERE s.session_ref" ++ in_batch,
    .Args = Named,
    .Row = HeadRow,
    .cardinality = .each,
});

pub fn readinessOf(importing: bool, head: session_state.State) readiness_rule.Session {
    return .{
        .provider = null,
        .importing = importing,
        .queued = if (head.queue) |queue| queue.first else null,
        .turn = if (head.turn) |turn| turn.facts else null,
    };
}

pub const HeadRow = struct {
    session_ref: Ref,
    provider: connection.Name,
    importing: bool,
    detail: ?Bounded(session_state.detail.max_bytes),

    pub fn stored(row: *const HeadRow) ?session_state.State {
        const text = if (row.detail) |*text| text else return null;
        return session_state.detail.decode(text.slice());
    }

    pub fn session(row: *const HeadRow, head: session_state.State) readiness_rule.Session {
        return readinessOf(row.importing, head);
    }
};

pub const SessionRow = struct {
    session_ref: Ref,
    provider: connection.Name,
    importing: bool,
    queued: ?rsql.Positive,
    queued_last: ?rsql.Positive,
    queued_skills: u64,
    message_bytes: u64,
    message_parts: u64,
    skill_bytes: u64,
    at_base: bool,
    instructions: u64,
    instructions_bytes: u64,
    agents_md: u64,
    agents_md_bytes: u64,
    queued_first_at: ?u64,
    queued_earliest_at: ?u64,
    turn_admitted_at: ?u64,
    tree: bool,
    operation: ?rsql.Positive,
    turn_id: ?rsql.Positive,
    first_admission_id: ?rsql.Positive,
    input_cutoff: ?rsql.Positive,
    continues: bool,
    selected: bool,
    retry_start: bool,
    responded: bool,
    own: bool,
    resolution_code: ?Bounded(96),
    retry_due_at_ms: ?u64,
    attempt_ordinal: ?u64,
    proposals: u64,
    calls: u64,
    unanswered: u64,
    unbound: u64,
    open_actions: u64,
    unattempted: u64,
};

pub fn sessionOf(row: *const SessionRow) readiness_rule.Session {
    return .{
        .provider = null,
        .importing = row.importing,
        .queued = key(row.queued),
        .turn = if (row.operation) |operation| .{
            .operation = operation.get(),
            .continues = row.continues,
            .selected = row.selected,
            .retry_start = row.retry_start,
            .responded = row.responded,
            .current = if (row.attempt_ordinal) |attempt_ordinal| .{
                .own = row.own,
                .resolution = if (row.resolution_code) |code| .{ .resolved = turn_policy.Resolution.parse(code.slice()) } else .unresolved,
                .retry_due_at_ms = row.retry_due_at_ms,
                .attempt_ordinal = attempt_ordinal,
                .proposals = row.proposals,
                .calls = row.calls,
                .unanswered = row.unanswered,
                .unbound = row.unbound,
            } else null,
        } else null,
    };
}

pub fn headOf(row: *const SessionRow) session_state.State {
    const queue: ?session_state.Queue = if (row.queued) |first| .{
        .first = first.get(),
        .last = row.queued_last.?.get(),
        .at = if (row.queued_first_at) |at| .{ .first = at, .earliest = row.queued_earliest_at orelse at } else null,
        .skills = row.queued_skills,
        .weight = .{ .bytes = row.message_bytes, .parts = row.message_parts, .skill_bytes = row.skill_bytes },
    } else null;
    return .{
        .open_actions = row.open_actions,
        .unattempted = row.unattempted,
        .queue = queue,
        .tree = row.tree,
        .at_base = row.at_base,
        .pending = .{
            .instructions = row.instructions,
            .instructions_bytes = row.instructions_bytes,
            .agents_md = row.agents_md,
            .agents_md_bytes = row.agents_md_bytes,
        },
        .turn = if (sessionOf(row).turn) |turn| .{
            .id = row.turn_id.?.get(),
            .first_admission = row.first_admission_id.?.get(),
            .input_cutoff = row.input_cutoff.?.get(),
            .facts = turn,
            .admitted = row.turn_admitted_at,
        } else null,
    };
}

pub fn Derived(comptime capacity: usize) type {
    comptime std.debug.assert(capacity <= batch);
    return struct {
        ids: [capacity]change_ring.Id = undefined,
        count: u8 = 0,
        seen: std.StaticBitSet(capacity) = .empty,
        heads: [capacity]session_state.State = undefined,

        const Self = @This();

        pub fn head(derived: *const Self, at: usize) ?session_state.State {
            return if (derived.seen.isSet(at)) derived.heads[at] else null;
        }

        pub fn queue(derived: *Self, reader: anytype, sessions: []const change_ring.Id) void {
            derived.* = .{ .count = @intCast(sessions.len) };
            @memcpy(derived.ids[0..sessions.len], sessions);
            const args = named(derived.ids[0..derived.count]);
            if (reader.usesSessionMail()) reader.readEach(SessionFacts(true), args, capacity, derived) else reader.readEach(session_facts, args, capacity, derived);
        }

        pub fn visit(derived: *Self, row: *const SessionRow) bool {
            for (derived.ids[0..derived.count], 0..) |*id, at| if (std.mem.eql(u8, id, row.session_ref.slice())) {
                derived.heads[at] = headOf(row);
                derived.seen.set(at);
            };
            return true;
        }
    };
}

fn OracleFacts(comptime local: bool) type {
    return rsql.Read(.{
        .sql = "WITH touched_oracle AS (SELECT 1 AS marker)," ++ SessionFacts(local).text["WITH ".len..],
        .Args = Named,
        .Row = SessionRow,
        .cardinality = .each,
    });
}

const stored_heads = rsql.Read(.{
    .sql = "SELECT touched_oracle.session_ref,touched_oracle.detail,touched_oracle.turn_continues,touched_oracle.queue_first FROM session_state touched_oracle WHERE touched_oracle.session_ref" ++ in_batch,
    .Args = Named,
    .Row = struct { session_ref: Ref, detail: ?Bounded(session_state.detail.max_bytes), turn_continues: bool, queue_first: ?u64 },
    .cardinality = .each,
});

const state_invariants_sql = "WITH summary AS (SELECT s.session_ref,state.session_ref IS NOT NULL AS has_state," ++
    "COALESCE(state.next_position,0) AS stored_next,COALESCE((SELECT max(e.session_position) FROM conversation_entry e WHERE e.session_ref=s.session_ref),0) AS entry_end," ++
    "COALESCE(state.open_turn_id,0) AS stored_turn,COALESCE((SELECT max(t.turn_id) FROM turn t WHERE t.session_ref=s.session_ref AND t.outcome_at=0),0) AS open_turn," ++
    "(SELECT count(*) FROM turn t WHERE t.session_ref=s.session_ref AND t.outcome_at=0) AS open_turns," ++
    "COALESCE(state.open_call_id,0) AS stored_call,COALESCE((SELECT max(m.operation_id) FROM turn t JOIN model_call m ON m.operation_id=t.operation_id AND m.session_ref=t.session_ref " ++
    "WHERE t.session_ref=s.session_ref AND t.outcome_at=0 AND m.resolution_code IS NULL),0) AS open_call," ++
    "COALESCE(state.open_action_count,0) AS stored_actions,(SELECT count(*) FROM action_operation a WHERE a.resolved_at=0 AND a.session_ref=s.session_ref) AS open_actions " ++
    "FROM session s LEFT JOIN session_state state ON state.session_ref=s.session_ref WHERE s.session_ref" ++ in_batch ++ ") " ++
    "SELECT touched_oracle.session_ref,touched_oracle.has_state,touched_oracle.stored_next,touched_oracle.entry_end,touched_oracle.stored_turn,touched_oracle.open_turn,touched_oracle.open_turns," ++
    "touched_oracle.stored_call,touched_oracle.open_call,touched_oracle.stored_actions,touched_oracle.open_actions FROM summary touched_oracle " ++
    "WHERE NOT touched_oracle.has_state OR touched_oracle.stored_next<=touched_oracle.entry_end OR touched_oracle.stored_turn<>touched_oracle.open_turn OR touched_oracle.open_turns>1 " ++
    "OR touched_oracle.stored_call<>touched_oracle.open_call OR touched_oracle.stored_actions<>touched_oracle.open_actions";

const effort_derived = operation_effort.Derived("selected_revision", "touched_oracle.admission_position", "touched_oracle.history_floor", "touched_oracle.reasoning_effort");
const effort_expected = struct {
    const revision = effort_derived.source_revision;
    const previous = effort_derived.previous;
    const override = effort_derived.override;
    const update = "(CASE WHEN " ++ effort_derived.update ++ " THEN 1 ELSE 0 END)";
};
const effort_oracle = rsql.Read(.{
    .sql = "SELECT touched_oracle.session_ref,touched_oracle.operation_id,touched_oracle.effort_source_revision," ++ effort_expected.revision ++ " AS expected_revision," ++
        "touched_oracle.previous_reasoning_effort," ++ effort_expected.previous ++ " AS expected_previous," ++
        "touched_oracle.previous_effort_override," ++ effort_expected.override ++ " AS expected_override," ++
        "touched_oracle.effort_update," ++ effort_expected.update ++ " AS expected_update " ++
        "FROM model_call touched_oracle JOIN session_revision selected_revision " ++
        "ON selected_revision.session_ref=touched_oracle.session_ref AND selected_revision.revision=touched_oracle.settings_revision " ++
        "WHERE touched_oracle.session_ref" ++ in_batch ++ " AND touched_oracle.operation_id=(SELECT max(newest.operation_id) FROM model_call newest WHERE newest.session_ref=touched_oracle.session_ref) AND NOT (" ++
        "touched_oracle.effort_source_revision=" ++ effort_expected.revision ++
        " AND @same(touched_oracle.previous_reasoning_effort," ++ effort_expected.previous ++ ")" ++
        " AND @same(touched_oracle.previous_effort_override," ++ effort_expected.override ++ ")" ++
        " AND touched_oracle.effort_update=" ++ effort_expected.update ++ ")",
    .Args = Named,
    .Row = struct {
        session_ref: Ref,
        operation_id: u64,
        effort_source_revision: u64,
        expected_revision: ?u64,
        previous_reasoning_effort: ?model_capability.ReasoningEffort,
        expected_previous: ?model_capability.ReasoningEffort,
        previous_effort_override: ?model_capability.ReasoningEffort,
        expected_override: ?model_capability.ReasoningEffort,
        effort_update: bool,
        expected_update: bool,
    },
    .cardinality = .each,
});

const state_invariants = rsql.Read(.{
    .sql = state_invariants_sql,
    .Args = Named,
    .Row = struct { session_ref: Ref, has_state: bool, stored_next: u64, entry_end: u64, stored_turn: u64, open_turn: u64, open_turns: u64, stored_call: u64, open_call: u64, stored_actions: u64, open_actions: u64 },
    .cardinality = .each,
});

pub const HeadOracle = if (@import("builtin").is_test) struct {
    ids: []const change_ring.Id = &.{},
    derived: [batch]?session_state.State = @splat(null),
    stored: [batch]?session_state.State = @splat(null),
    encoded: [batch]bool = @splat(false),
    continues: [batch]bool = @splat(false),
    queue_first: [batch]?u64 = @splat(null),
    broken: ?state_invariants.Row = null,
    effort_broken: ?effort_oracle.Row = null,
    opened_calls: []const u64 = &.{},

    pub fn check(a: anytype, batches: bool) !void {
        if (comptime !@TypeOf(a.*).keeps_heads) return;
        const touched = a.store.touchedSessions();
        if (batches or !a.store.testing_head_oracle or touched.everything or touched.count == 0) return;
        const passes = a.store.testingAccessPasses().*;
        defer a.store.testingAccessPasses().* = passes;
        var remaining = touched.listed();
        while (remaining.len > 0) {
            const count = @min(batch, remaining.len);
            var ids: [batch]change_ring.Id = undefined;
            for (remaining[0..count], ids[0..count]) |*entry, *id| id.* = entry.session;
            var oracle: HeadOracle = undefined;
            oracle.queue(a, ids[0..count]);
            oracle.opened_calls = a.opened_calls[0..a.opened_count];
            try a.stepQueued();
            oracle.compare();
            remaining = remaining[count..];
        }
    }

    pub fn queue(oracle: *HeadOracle, reader: anytype, sessions: []const change_ring.Id) void {
        oracle.* = .{ .ids = sessions };
        if (reader.usesSessionMail()) reader.readEach(OracleFacts(true), named(sessions), batch, oracle) else reader.readEach(OracleFacts(false), named(sessions), batch, oracle);
        reader.readEach(stored_heads, named(sessions), batch, oracle);
        reader.readEach(state_invariants, named(sessions), batch, oracle);
        reader.readEach(effort_oracle, named(sessions), batch, oracle);
    }

    pub fn visit(oracle: *HeadOracle, row: anytype) bool {
        const at = for (oracle.ids, 0..) |*id, index| {
            if (std.mem.eql(u8, id, row.session_ref.slice())) break index;
        } else return true;
        switch (@TypeOf(row.*)) {
            SessionRow => oracle.derived[at] = headOf(row),
            stored_heads.Row => {
                oracle.continues[at] = row.turn_continues;
                oracle.queue_first[at] = row.queue_first;
                if (row.detail) |*text| {
                    oracle.encoded[at] = true;
                    oracle.stored[at] = session_state.detail.decode(text.slice());
                }
            },
            state_invariants.Row => oracle.broken = row.*,
            effort_oracle.Row => if (std.mem.indexOfScalar(u64, oracle.opened_calls, row.operation_id) != null) {
                oracle.effort_broken = row.*;
            },
            else => @compileError("the head oracle reads no " ++ @typeName(@TypeOf(row.*))),
        }
        return true;
    }

    fn compare(oracle: *const HeadOracle) void {
        if (oracle.broken) |broken| {
            std.debug.print("session {s}: {any}\n", .{ broken.session_ref.slice(), broken });
            @panic("a Session's session_state row breaks an invariant over its rows");
        }
        if (oracle.effort_broken) |broken| {
            std.debug.print("model call: {any}\n", .{broken});
            @panic("a model call's effort columns differ from what its history gives");
        }
        for (oracle.ids, 0..) |*id, at| {
            if (!oracle.encoded[at]) continue;
            if (oracle.stored[at]) |stored| if (session_state.openOf(stored).continues != oracle.continues[at]) {
                std.debug.print("session {x}: stored head {any}, turn_continues {}\n", .{ id, stored, oracle.continues[at] });
                @panic("a Session's turn_continues differs from its stored head");
            };
            if (oracle.stored[at]) |stored| if (session_state.openOf(stored).queue_first != oracle.queue_first[at]) {
                std.debug.print("session {x}: stored head {any}, queue_first {?d}\n", .{ id, stored, oracle.queue_first[at] });
                @panic("a Session's queue_first differs from its stored head");
            };
            const derived = oracle.derived[at] orelse continue;
            if (oracle.stored[at]) |stored| if (session_state.agrees(stored, derived)) continue;
            std.debug.print("session {x}: stored head {any}\nderived head {any}\n", .{ id, oracle.stored[at], derived });
            @panic("a Session's stored head differs from the head its rows derive");
        }
    }
} else struct {};

pub fn chosen(input: admission_rule.Input, gate: connection_pause.Gate, head: rsql.HeadsRead.Head) error{CorruptStore}!?admission_rule.Selection {
    const state = head.state orelse return error.CorruptStore;
    const provider = head.provider orelse return error.CorruptStore;
    return admission_rule.choose(input, gate.admits(provider.slice()), .{
        .importing = head.importing,
        .turn = if (state.turn) |turn| .{
            .id = turn.id,
            .first_admission = turn.first_admission,
            .input_cutoff = turn.input_cutoff,
            .state = turn.facts,
        } else null,
        .waiting_skills = if (state.queue) |waiting| waiting.skills else 0,
        .waiting_weight = if (state.queue) |waiting| waiting.weight else .{},
    });
}

fn key(value: ?rsql.Positive) ?u64 {
    return if (value) |positive| positive.get() else null;
}
