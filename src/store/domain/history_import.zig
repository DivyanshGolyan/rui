//! History import (#2081): a Session filled from a conversation Rui did not run.
//! The Session is made the ordinary way (configure); `Begin` binds it, while it has had no
//! input, to one foreign conversation, and `Seal` ends the import. The Session's import columns
//! are keyed by the source, so a crashed or repeated import finds the same Session and goes on
//! from `import_next_ordinal`, the count of `transcript/1` items already landed.

const std = @import("std");
const rsql = @import("../rsql.zig");
const transition = @import("../transition.zig");

const limits = @import("../../history_import_limits.zig");

/// SQL that holds while the Session `session_ref` (an SQL expression) has an import that is not
/// sealed. Such a Session takes no new input, and no model call starts in it: the import is
/// still writing its history.
pub fn importingSql(comptime session_ref: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM session i WHERE i.session_ref=" ++ session_ref ++ " AND i.import_id IS NOT NULL AND i.import_sealed_at IS NULL)";
}

/// One `transcript/1` item landing as ordinary input of the import's Session. Its command key
/// names the import and the ordinal, so a repeated item replays instead of landing twice.
pub const Step = struct {
    import_id: u64,
    ordinal: u64,

    pub const max_key_bytes = "rui.core/import/".len + 2 * 20 + 1;

    pub fn key(step: Step, buffer: *[max_key_bytes]u8) []const u8 {
        return std.fmt.bufPrint(buffer, "rui.core/import/{d}/{d}", .{ step.import_id, step.ordinal }) catch unreachable;
    }

    pub const Next = next_item.Row;

    /// Read whether `step` is the next item of `session`'s unsealed import.
    pub fn queueNext(step: *const Step, a: anytype, session: []const u8, destination: *Next) void {
        a.read(next_item, .{ .session = session, .import_id = step.import_id, .ordinal = step.ordinal }, destination);
    }

    /// Whether input keyed `command_key` may enter a Session: while the Session imports
    /// (`importing`), only the import's own next item (`step`, with `next` read by `queueNext`),
    /// keyed by `key`; otherwise only input that is no import item.
    pub fn admits(step: ?*const Step, command_key: []const u8, importing: bool, next: bool) bool {
        const own = step orelse return !importing;
        if (!importing or !next) return false;
        var buffer: [max_key_bytes]u8 = undefined;
        return std.mem.eql(u8, command_key, own.key(&buffer));
    }

    /// What one commit of an item adds to its import. An assistant item lands over several
    /// commits at its step; only the one that finishes it moves `next_ordinal` on, so
    /// `next_ordinal` stays the ordinal of the item to send next.
    pub const Counts = struct {
        /// The Operation an assistant item opened: the item finishes on the commit after which
        /// none of its Actions is unresolved. Null for an item that lands in one commit.
        operation: ?u64,
        /// Reasoning parts the Host dropped from an assistant item (another model's reasoning).
        dropped_reasoning: u64 = 0,
        /// Calls whose source stopped before they returned.
        lost_calls: u64 = 0,
    };

    /// Add what this commit of the item counts, and count the item as landed if it finishes it.
    /// Queue it after the commit's other writes: the advance reads the Actions they leave.
    pub fn queueAdvance(step: Step, a: anytype, session: rsql.SessionHead, counts: Counts) void {
        a.write(advance, .{ .import_id = step.import_id, .session = session, .landed = step.ordinal, .dropped_reasoning = counts.dropped_reasoning, .lost_calls = counts.lost_calls, .operation = counts.operation });
    }

    /// Mark `turn_id`, a Turn this import's item opened in `session`, as imported.
    pub fn queueTurn(_: Step, a: anytype, session: rsql.SessionHead, turn_id: u64) void {
        a.write(mark_turn, .{ .turn_id = turn_id, .session = session });
    }
};

const next_item = rsql.Read(.{
    .sql = "SELECT EXISTS(SELECT 1 FROM session WHERE session_ref=?1 AND import_id=?2 AND import_next_ordinal=?3 AND import_sealed_at IS NULL) AS fits",
    .Args = struct { session: []const u8, import_id: u64, ordinal: u64 },
    .Row = struct { fits: bool },
    .cardinality = .one,
});

const advance = rsql.Write(.{
    .sql = "UPDATE session SET import_next_ordinal=?3+CASE WHEN ?6 IS NULL THEN 1 WHEN EXISTS(SELECT 1 FROM action_operation o WHERE o.session_ref=@session(?2) AND o.parent_operation_id=?6 AND o.resolution_code IS NULL) THEN 0 ELSE 1 END," ++
        "import_dropped_reasoning=import_dropped_reasoning+?4,import_lost_calls=import_lost_calls+?5 WHERE import_id=?1 AND session_ref=@session(?2) AND import_next_ordinal=?3 AND import_sealed_at IS NULL",
    .Args = struct { import_id: u64, session: rsql.SessionHead, landed: u64, dropped_reasoning: u64, lost_calls: u64, operation: ?u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const mark_turn = rsql.Write(.{
    .sql = "UPDATE turn SET imported=1 WHERE turn_id=?1 AND session_ref=@session(?2) AND imported IS NULL",
    .Args = struct { turn_id: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

test "an import step admits only its own next item, keyed by import and ordinal" {
    const step: Step = .{ .import_id = 3, .ordinal = 7 };
    try std.testing.expect(Step.admits(&step, "rui.core/import/3/7", true, true));
    try std.testing.expect(!Step.admits(&step, "rui.core/import/3/8", true, true));
    try std.testing.expect(!Step.admits(&step, "rui.core/import/3/7", true, false));
    try std.testing.expect(!Step.admits(&step, "rui.core/import/3/7", false, false));
    try std.testing.expect(Step.admits(null, "anything", false, false));
    try std.testing.expect(!Step.admits(null, "anything", true, false));
    var buffer: [Step.max_key_bytes]u8 = undefined;
    const widest: Step = .{ .import_id = std.math.maxInt(u64), .ordinal = std.math.maxInt(u64) };
    try std.testing.expectEqual(Step.max_key_bytes, widest.key(&buffer).len);
}

/// The foreign conversation, named so the lazy and eager paths of a reader converge on one
/// Session: `system` and `id` key it, `version` records the format the reader read.
pub const Source = struct {
    system: []const u8,
    version: []const u8,
    id: []const u8,

    pub fn valid(source: Source) bool {
        return between(source.system, limits.max_system_bytes) and between(source.version, limits.max_version_bytes) and between(source.id, limits.max_source_id_bytes);
    }

    fn between(text: []const u8, max: usize) bool {
        return text.len != 0 and text.len <= max;
    }
};

pub const Refusal = enum {
    session_not_found,
    /// The Session has taken input or started an agent, so imported history could not come first.
    session_not_fresh,
    /// This source is already imported into another Session.
    source_in_other_session,
    /// This Session already holds another source's import.
    session_holds_other_source,
    /// The import began under another source version or transcript version; its items so
    /// far would not match what this reader writes.
    source_format_changed,
};

pub const Begun = struct {
    import_id: u64,
    next_ordinal: u64,
    sealed: bool,
};

pub const BeginAnswer = union(enum) {
    begun: Begun,
    refused: Refusal,
};

const session_facts = rsql.Read(.{
    .sql = "SELECT s.session_ref,s.workspace_key,s.next_position,s.head," ++
        "(EXISTS(SELECT 1 FROM admission a WHERE a.session_ref=s.session_ref) OR EXISTS(SELECT 1 FROM session child WHERE child.parent_ref=s.session_ref)) AS has_input," ++
        "(SELECT COALESCE(MAX(import_id),0)+1 FROM session) AS next_import_id " ++
        "FROM session s WHERE s.session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { session: rsql.SessionHead, has_input: bool, next_import_id: rsql.Positive },
    .cardinality = .optional,
});

const by_source = rsql.Read(.{
    .sql = "SELECT import_id,session_ref=?3 AS same_session,import_source_version=?4 AND import_transcript_version=?5 AS same_format,import_next_ordinal AS next_ordinal,import_sealed_at IS NOT NULL AS sealed " ++
        "FROM session WHERE import_source_system=?1 AND import_source_id=?2",
    .Args = struct { system: []const u8, id: []const u8, session: []const u8, version: []const u8, transcript_version: u32 },
    .Row = Bound,
    .cardinality = .optional,
});

const by_session = rsql.Read(.{
    .sql = "SELECT import_id,1 AS same_session,1 AS same_format,import_next_ordinal AS next_ordinal,import_sealed_at IS NOT NULL AS sealed FROM session WHERE session_ref=?1 AND import_id IS NOT NULL",
    .Args = struct { session: []const u8 },
    .Row = Bound,
    .cardinality = .optional,
});

const Bound = struct {
    import_id: rsql.Positive,
    same_session: bool,
    same_format: bool,
    next_ordinal: u64,
    sealed: bool,

    fn begun(bound: Bound) Begun {
        return .{ .import_id = bound.import_id.get(), .next_ordinal = bound.next_ordinal, .sealed = bound.sealed };
    }
};

const insert = rsql.Write(.{
    .sql = "UPDATE session SET import_id=?1,import_source_system=?3,import_source_version=?4,import_source_id=?5,import_transcript_version=?6," ++
        "import_next_ordinal=0,import_lost_calls=0,import_dropped_reasoning=0,import_begun_at=@now WHERE session_ref=@session(?2) AND import_id IS NULL",
    .Args = struct { import_id: u64, session: rsql.SessionHead, system: []const u8, version: []const u8, id: []const u8, transcript_version: u32 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

/// Bind a fresh Session to `source`, or answer the import already bound to it.
pub const Begin = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { session: []const u8, source: Source, transcript_version: u32 };
    pub const Result = BeginAnswer;
    pub const Ordinary = error{};
    pub const Guards = Ordinary;
    pub const Declined = error{};

    input: Input,
    session: session_facts.Result = undefined,
    source_bound: by_source.Result = undefined,
    session_bound: by_session.Result = undefined,
    import_id: u64 = 0,

    pub fn step(t: *Begin, r: *transition.Round(Begin), ran: ?rounds.At) !transition.Next(Begin) {
        const input = t.input;
        if (ran == null) {
            r.read(session_facts, .{ .session = input.session }, &t.session);
            r.read(by_source, .{ .system = input.source.system, .id = input.source.id, .session = input.session, .version = input.source.version, .transcript_version = input.transcript_version }, &t.source_bound);
            r.read(by_session, .{ .session = input.session }, &t.session_bound);
            return .{ .round = .facts };
        }
        const found = t.session orelse return .{ .done = .{ .refused = .session_not_found } };
        if (t.source_bound) |bound| {
            if (!bound.same_session) return .{ .done = .{ .refused = .source_in_other_session } };
            if (!bound.same_format) return .{ .done = .{ .refused = .source_format_changed } };
            return .{ .done = .{ .begun = bound.begun() } };
        }
        if (t.session_bound != null) return .{ .done = .{ .refused = .session_holds_other_source } };
        if (found.has_input) return .{ .done = .{ .refused = .session_not_fresh } };
        t.import_id = found.next_import_id.get();
        r.write(insert, .{ .import_id = t.import_id, .session = found.session, .system = input.source.system, .version = input.source.version, .id = input.source.id, .transcript_version = input.transcript_version });
        return .commit;
    }

    pub fn committed(t: *const Begin) BeginAnswer {
        return .{ .begun = .{ .import_id = t.import_id, .next_ordinal = 0, .sealed = false } };
    }
};

pub const SealAnswer = union(enum) {
    sealed,
    import_not_found,
    /// The reader sent another count than landed: items are missing, so the import stays open.
    count_mismatch: struct { landed: u64 },
};

const seal_facts = rsql.Read(.{
    .sql = "SELECT session_ref,workspace_key,next_position,head,import_next_ordinal AS next_ordinal,import_sealed_at IS NOT NULL AS sealed " ++
        "FROM session WHERE import_id=?1",
    .Args = struct { import_id: u64 },
    .Row = struct { session: rsql.SessionHead, next_ordinal: u64, sealed: bool },
    .cardinality = .optional,
});

const seal = rsql.Write(.{
    .sql = "UPDATE session SET import_sealed_at=@now WHERE import_id=?1 AND session_ref=@session(?2) AND import_sealed_at IS NULL",
    .Args = struct { import_id: u64, session: rsql.SessionHead },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

/// End an import once every item the reader sent has landed. Sealing twice answers `sealed`.
pub const Seal = struct {
    pub const rounds = transition.rounds(.{ .facts = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { import_id: u64, items: u64 };
    pub const Result = SealAnswer;
    pub const Ordinary = error{};
    pub const Guards = Ordinary;
    pub const Declined = error{};

    input: Input,
    facts: seal_facts.Result = undefined,

    pub fn step(t: *Seal, r: *transition.Round(Seal), ran: ?rounds.At) !transition.Next(Seal) {
        if (ran == null) {
            r.read(seal_facts, .{ .import_id = t.input.import_id }, &t.facts);
            return .{ .round = .facts };
        }
        const found = t.facts orelse return .{ .done = .import_not_found };
        if (found.sealed) return .{ .done = .sealed };
        if (found.next_ordinal != t.input.items) return .{ .done = .{ .count_mismatch = .{ .landed = found.next_ordinal } } };
        r.write(seal, .{ .import_id = t.input.import_id, .session = found.session });
        return .commit;
    }

    pub fn committed(_: *const Seal) SealAnswer {
        return .sealed;
    }
};
