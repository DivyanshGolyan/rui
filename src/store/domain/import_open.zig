//! Opening an imported assistant item's Operation (#2081). The importer lands an assistant item in
//! several commits, all at the item's step: this one opens its Operation, in flight; the item's
//! settlement resolves it; then each call's result resolves that call (import_result.zig). The
//! commit that finishes the item counts it: the first after which none of its calls waits on a
//! result, so the settlement when no call was kept, or else the result of its last call. The Session's unsealed import keeps the scheduler off the Operation and its
//! calls between commits. The Operation keeps the item's ordinal in `model_call.import_ordinal`,
//! which says both which item wrote it and that an import did.
//!
//! After a crash the importer re-sends the item at `next_ordinal` from its start, and each commit
//! answers what already landed. Before the settlement commits, this opening answers the Operation
//! it opened, not a second one. After it, this opening refuses `nothing_to_answer`, since the Turn
//! waits on the item's calls, and the importer goes on to the results; a result that already
//! landed refuses `unknown_call`, which the importer skips.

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
};

pub const Answer = union(enum) {
    opened: AttemptBinding,
    refused: Refusal,
};

pub const OpenImported = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct {
        session: []const u8,
        step: *const history_import.Step,
        /// The saved set of imported records named after the item's calls.
        tool_set_id: u64,
    };
    pub const Result = Answer;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{ SelectionChanged, ProjectionFailed, InstructionSelectionFailed };
    pub const Declined = error{};

    input: Input,
    facts: model_admission.imported_opening.Result = null,
    next: history_import.Step.Next = .{ .fits = false },
    binding: AttemptBinding = undefined,

    pub fn step(t: *OpenImported, r: *transition.Round(OpenImported), ran: ?rounds.At) !transition.Next(OpenImported) {
        if (ran == null) {
            r.read(model_admission.imported_opening, .{ .session = t.input.session, .tool_set_id = t.input.tool_set_id }, &t.facts);
            t.input.step.queueNext(r, t.input.session, &t.next);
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
        const opened = try model_admission.queueImportedOpen(r, found, t.input.tool_set_id, t.input.step.ordinal) orelse return .{ .done = .{ .refused = .nothing_to_answer } };
        if (found.open_turn == null) t.input.step.queueTurn(r, found.session, opened.binding.turn_id);
        t.binding = opened.binding;
        return .commit;
    }

    pub fn committed(t: *const OpenImported) Answer {
        return .{ .opened = t.binding };
    }
};
