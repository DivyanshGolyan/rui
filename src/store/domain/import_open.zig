const std = @import("std");
const content_domain = @import("content.zig");
const rsql = @import("../rsql.zig");
const transition = @import("../transition.zig");
const store_core = @import("../Store.zig");
const history_import = @import("history_import.zig");
const model_admission = @import("model_admission.zig");
const AttemptBinding = store_core.AttemptBinding;

pub const Refusal = enum {
    not_next,
    nothing_to_answer,
    tools_not_imported,
    head_before_input,
};

pub const Answer = union(enum) {
    opened: AttemptBinding,
    refused: Refusal,
};

pub const Head = struct { first_kept: u64 };

fn coveredSql(comptime column: []const u8, comptime join: []const u8) []const u8 {
    return "(SELECT " ++ column ++ " FROM admission m @index(admission_session_order) CROSS JOIN command c ON c.command_key=m.command_key" ++ join ++
        " WHERE m.session_ref=?1 AND " ++ model_admission.queued_input_sql ++ " AND c.command_seq<coalesce(" ++
        "(SELECT kept.command_seq FROM command kept WHERE kept.command_key=?3)," ++ std.fmt.comptimePrint("{d}", .{std.math.maxInt(i64)}) ++ "))";
}

pub const kept_item = rsql.Read(.{
    .sql = model_admission.queue_boundary ++ "SELECT coalesce(" ++
        "(SELECT o.admission_position FROM model_call o @index(model_call_import_ordinal) WHERE o.session_ref=?1 AND o.import_ordinal=?2)," ++
        "(SELECT e.session_position FROM admission a JOIN conversation_entry e ON e.source_admission_id=a.admission_id WHERE a.command_key=?3)," ++
        "(SELECT e.session_position FROM session_revision r JOIN conversation_entry e ON e.session_ref=r.session_ref AND e.source_revision=r.revision WHERE r.command_key=?3)" ++
        ") AS start," ++
        coveredSql("count(*)", "") ++ " AS covered," ++
        coveredSql("max(m.admission_id)", "") ++ " AS cutoff," ++
        coveredSql("count(*)", " CROSS JOIN context_capture k ON k.admission_id=m.admission_id AND k.session_ref=m.session_ref") ++ " AS skills," ++
        coveredSql("coalesce(sum(CASE WHEN m.source_kind IS NOT NULL THEN message.byte_length END),0)", " " ++ content_domain.Field.join("message", "m.content_id")) ++ " AS message_bytes," ++
        coveredSql("count(CASE WHEN m.source_kind IS NOT NULL AND message.form<>0 THEN 1 END)", " " ++ content_domain.Field.join("message", "m.content_id")) ++ " AS message_parts," ++
        coveredSql("coalesce(sum(skill.byte_length),0)", " CROSS JOIN context_capture k ON k.admission_id=m.admission_id AND k.session_ref=m.session_ref " ++ content_domain.Field.join("skill", "k.content_id")) ++ " AS skill_bytes," ++
        model_admission.firstQueuedAfterSql("?1", coveredSql("max(m.admission_id)", "")) ++ " AS next",
    .Args = struct { session: []const u8, first_kept: u64, key: []const u8 },
    .Row = struct { start: ?rsql.Positive, covered: u64, cutoff: ?rsql.Positive, skills: u64, message_bytes: u64, message_parts: u64, skill_bytes: u64, next: ?rsql.Positive },
    .cardinality = .one,
});

fn headCompaction(kept: *const kept_item.Row, own: u64) model_admission.Head {
    if (kept.start) |start| return .{ .floor = below(start.get()) };
    return .{
        .covered = kept.covered,
        .cutoff = if (kept.cutoff) |last| last.get() else null,
        .next = if (kept.next) |next| next.get() else null,
        .skills = kept.skills,
        .weight = .{ .bytes = kept.message_bytes, .parts = kept.message_parts, .skill_bytes = kept.skill_bytes },
        .floor = below(own + kept.covered + kept.skills),
    };
}

fn below(first: u64) ?u64 {
    return if (first <= 1) null else first - 1;
}

fn refusalOf(facts: *const model_admission.imported_opening.Row, head: bool) Refusal {
    if (head and facts.open_turn == null and facts.last_admission == null) return .head_before_input;
    return .nothing_to_answer;
}

pub const OpenImported = struct {
    pub const client_operation = .import_open;
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .facts = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn fromClient(_: *const OpenImported) bool {
        return true;
    }
    pub fn owner(t: *const OpenImported) transition.Owner {
        return transition.ownerOf(t.input.session);
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct {
        session: []const u8,
        step: *const history_import.Step,
        lists: *model_admission.ImportLists,
        served: *const @import("../../provider_route.zig").Served,
        tool_set_id: u64,
        head: ?Head = null,
    };
    pub const Result = Answer;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{ SelectionChanged, ProjectionFailed, InstructionSelectionFailed };
    pub const Declined = error{};

    input: Input,
    facts: model_admission.imported_opening.Result = null,
    next: history_import.Step.Next = .{ .fits = false },
    kept: kept_item.Result = undefined,
    kept_key: [history_import.Step.max_key_bytes]u8 = undefined,
    binding: AttemptBinding = undefined,

    pub fn step(t: *OpenImported, r: *transition.Round(OpenImported), ran: ?rounds.At) !transition.Next(OpenImported) {
        if (ran == null) {
            r.read(model_admission.imported_opening, .{ .session = t.input.session, .tool_set_id = t.input.tool_set_id }, &t.facts);
            t.input.step.queueNext(r, t.input.session, &t.next);
            if (t.input.head) |head| {
                const kept: history_import.Step = .{ .import_id = t.input.step.import_id, .ordinal = head.first_kept };
                r.read(kept_item, .{ .session = t.input.session, .first_kept = head.first_kept, .key = kept.key(&t.kept_key) }, &t.kept);
            }
            return .{ .round = .facts };
        }
        const found = &(t.facts orelse return .{ .done = .{ .refused = .not_next } });
        if (!t.next.fits) return .{ .done = .{ .refused = .not_next } };
        if (!found.imported_tools) return .{ .done = .{ .refused = .tools_not_imported } };
        if (found.unresolved) |operation| return .{ .done = .{ .opened = .{
            .turn_id = (found.unresolved_turn orelse return error.CorruptStore).get(),
            .operation_id = operation.get(),
            .session = found.session.ref,
            .attempt_ordinal = (found.unresolved_attempt orelse return error.CorruptStore).get(),
        } } };
        const purpose: model_admission.ImportedPurpose = if (t.input.head == null) .assistant else .{ .head = headCompaction(&t.kept, found.session.next_position.get()) };
        const opened = try model_admission.queueImportedOpen(r, found, t.input.tool_set_id, t.input.step.ordinal, purpose, t.input.lists, t.input.served) orelse
            return .{ .done = .{ .refused = refusalOf(found, t.input.head != null) } };
        if (found.open_turn == null) t.input.step.queueTurn(r, found.session, opened.binding.turn_id);
        t.binding = opened.binding;
        return .commit;
    }

    pub fn committed(t: *const OpenImported) Answer {
        return .{ .opened = t.binding };
    }
};
