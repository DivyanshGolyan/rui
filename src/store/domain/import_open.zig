//! Opening the Operation of an imported assistant item or head (#2081). The importer lands an
//! assistant item in several commits, all at the item's step: this one opens its Operation, in
//! flight; the item's settlement resolves it; then each call's result resolves that call
//! (import_result.zig). The commit that finishes the item counts it: the first after which none of
//! its calls waits on a result, so the settlement when no call was kept, or else the result of its
//! last call. The Session's unsealed import keeps the scheduler off the Operation and its
//! calls between commits. The Operation keeps the item's ordinal in `model_call.import_ordinal`,
//! which says both which item wrote it and that an import did.
//!
//! A head is one imported compaction: the same opening with `head` set, which makes the Operation
//! a `purpose=1` floored at the position below the first row the item it keeps from wrote, so the
//! summary its settlement lands becomes the base of everything above that floor. The Messages the
//! summary replaced are below that floor, so the head places the ones that are still queued; it
//! answers none of its own, so it joins the open Turn or opens one pinned to the import's newest
//! admission; a head before the Session has any admission has nothing to pin a Turn to and is
//! refused `head_before_input`.
//!
//! After a crash the importer re-sends the item at `next_ordinal` from its start, and each commit
//! answers what already landed. Before the settlement commits, this opening answers the Operation
//! it opened, not a second one. After it, this opening refuses `nothing_to_answer`, since the Turn
//! waits on the item's calls, and the importer goes on to the results; a result that already
//! landed refuses `unknown_call`, which the importer skips.

const std = @import("std");
const rsql = @import("../rsql.zig");
const transition = @import("../transition.zig");
const store_core = @import("../Store.zig");
const history_import = @import("history_import.zig");
const model_admission = @import("model_admission.zig");
const AttemptBinding = store_core.AttemptBinding;

pub const Refusal = enum {
    /// The item is not the next one of the Session's unsealed import.
    not_next,
    /// The Session holds no input for the item to answer: no queued Message, and no open Turn
    /// that may take another Operation (its last one waits on tool results, or was interrupted).
    nothing_to_answer,
    /// `tool_set_id` names no saved set, or a set holding records that were not imported.
    tools_not_imported,
    /// A head before the Session has taken any admission: a Turn names one, so nothing can pin
    /// the Turn its compaction needs.
    head_before_input,
};

pub const Answer = union(enum) {
    opened: AttemptBinding,
    refused: Refusal,
};

/// A head item's own fact: the item ordinal the model's context starts at. The head's own ordinal
/// keeps nothing before the summary, which is what a source's reset records.
pub const Head = struct { first_kept: u64 };

/// The queued input of Session `?1` that landed before the item keyed `?3`, as `column` over the
/// admissions `join` reaches. `command_seq` is the order the Store took the import's items in, and
/// a Message and an instructions revision alike name the command their item sent, so one
/// comparison orders the queue against any item. An item that sent no command of its own is the
/// head itself, which every queued Message landed before.
fn coveredSql(comptime column: []const u8, comptime join: []const u8) []const u8 {
    return "(SELECT " ++ column ++ " FROM admission m @index(admission_session_id) JOIN command c ON c.command_key=m.command_key" ++ join ++
        " WHERE m.session_ref=?1 AND " ++ model_admission.queued_input_sql ++ " AND c.command_seq<coalesce(" ++
        "(SELECT kept.command_seq FROM command kept WHERE kept.command_key=?3)," ++ std.fmt.comptimePrint("{d}", .{std.math.maxInt(i64)}) ++ "))";
}

/// What the Store holds of the item a head keeps from, in whichever coordinate that item recorded
/// its landing.
///
/// `start` is where its first row sits: its Operation when that item opened one (an assistant item
/// or an earlier head), else the conversation entry its Message or its instructions revision was
/// projected into, both of which the item's own command key names. Null when nothing of that item
/// is positioned yet, which is the head itself and a Message or revision no Operation has
/// projected.
///
/// `covered`, `cutoff` and `skills` are the queued input that landed before it: how much of it,
/// its newest admission, and the context captures that travel with it.
const kept_item = rsql.Read(.{
    .sql = "SELECT coalesce(" ++
        "(SELECT o.admission_position FROM model_call o @index(model_call_import_ordinal) WHERE o.session_ref=?1 AND o.import_ordinal=?2)," ++
        "(SELECT e.session_position FROM admission a JOIN conversation_entry e ON e.source_admission_id=a.admission_id WHERE a.command_key=?3)," ++
        "(SELECT e.session_position FROM session_revision r JOIN conversation_entry e ON e.session_ref=r.session_ref AND e.source_revision=r.revision WHERE r.command_key=?3)" ++
        ") AS start," ++
        coveredSql("count(*)", "") ++ " AS covered," ++
        coveredSql("max(m.admission_id)", "") ++ " AS cutoff," ++
        coveredSql("count(*)", " JOIN context_capture k ON k.admission_id=m.admission_id AND k.session_ref=m.session_ref") ++ " AS skills",
    .Args = struct { session: []const u8, first_kept: u64, key: []const u8 },
    .Row = struct { start: ?rsql.Positive, covered: u64, cutoff: ?rsql.Positive, skills: u64 },
    .cardinality = .one,
});

/// The compaction one head opens: where the history its summary replaced ends, and the queued
/// input it places so that end covers that input too.
///
/// One rule holds both: the model's context starts at the first row of the item the head keeps
/// from. An item that wrote a row was answered by an Operation that placed every Message before
/// it, so the head places none and floors below that row. An item that wrote none is queued input,
/// a pending revision, or the head itself, and the Messages its summary replaced are still queued:
/// the head places them as the Operation that answered them would have, which leaves them below
/// its own position, and floors there. `own` is the Session's next position, which those rows take
/// before the head's Operation does.
fn headCompaction(kept: *const kept_item.Row, own: u64) model_admission.Head {
    if (kept.start) |start| return .{ .floor = below(start.get()) };
    return .{
        .covered = kept.covered,
        .cutoff = if (kept.cutoff) |last| last.get() else null,
        .skills = kept.skills,
        .floor = below(own + kept.covered + kept.skills),
    };
}

/// The position below `first`, null when nothing is below it, since the Store's own floor starts at 1.
fn below(first: u64) ?u64 {
    return if (first <= 1) null else first - 1;
}

/// Why no Operation opened, out of the facts the opening read: a head with neither an open Turn nor
/// an admission has nothing to pin its Turn to, and every other item has nothing to answer.
fn refusalOf(facts: *const model_admission.imported_opening.Row, head: bool) Refusal {
    if (head and facts.open_turn == null and facts.last_admission == null) return .head_before_input;
    return .nothing_to_answer;
}

pub const OpenImported = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct {
        session: []const u8,
        step: *const history_import.Step,
        /// The saved set of imported records named after the item's calls; a head's own set is empty.
        tool_set_id: u64,
        /// Set when the item is a head, which opens a compaction instead of an assistant Operation.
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
    /// The command key of the item a head keeps from, which the floor read binds; it must stay put
    /// until that read runs.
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
            .attempt_ordinal = (found.unresolved_attempt orelse return error.CorruptStore).get(),
        } } };
        const purpose: model_admission.ImportedPurpose = if (t.input.head == null) .assistant else .{ .head = headCompaction(&t.kept, found.session.next_position.get()) };
        const opened = try model_admission.queueImportedOpen(r, found, t.input.tool_set_id, t.input.step.ordinal, purpose) orelse
            return .{ .done = .{ .refused = refusalOf(found, t.input.head != null) } };
        if (found.open_turn == null) t.input.step.queueTurn(r, found.session, opened.binding.turn_id);
        t.binding = opened.binding;
        return .commit;
    }

    pub fn committed(t: *const OpenImported) Answer {
        return .{ .opened = t.binding };
    }
};
