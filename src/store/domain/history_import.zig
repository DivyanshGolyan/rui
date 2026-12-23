const std = @import("std");
const rsql = @import("../rsql.zig");
const transition = @import("../transition.zig");

const import_hold = @import("../../import_hold.zig");
const limits = @import("../../history_import_limits.zig");

pub fn importingSql(comptime session_ref: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM session i WHERE i.session_ref=" ++ session_ref ++ " AND " ++ importOpenSql("i") ++ ")";
}

pub fn importOpenSql(comptime session: []const u8) []const u8 {
    return session ++ ".import_id IS NOT NULL AND " ++ session ++ ".import_sealed_at IS NULL";
}

pub const Step = struct {
    import_id: u64,
    ordinal: u64,

    pub const max_key_bytes = "rui.core/import/".len + 2 * 20 + 1;

    pub fn key(step: Step, buffer: *[max_key_bytes]u8) []const u8 {
        return std.fmt.bufPrint(buffer, "rui.core/import/{d}/{d}", .{ step.import_id, step.ordinal }) catch unreachable;
    }

    pub const Next = next_item.Row;

    pub fn queueNext(step: *const Step, a: anytype, session: []const u8, destination: *Next) void {
        a.read(next_item, .{ .session = session, .import_id = step.import_id, .ordinal = step.ordinal }, destination);
    }

    pub fn hold(step: ?*const Step, command_key: []const u8, importing: bool, next: bool) import_hold.Hold {
        var buffer: [max_key_bytes]u8 = undefined;
        return import_hold.of(if (step) |own| own.key(&buffer) else null, command_key, importing, next);
    }

    pub const Counts = struct {
        operation: ?u64,
        dropped_reasoning: u64 = 0,
        lost_calls: u64 = 0,
    };

    pub fn queueAdvance(step: Step, a: anytype, session: rsql.SessionHead, counts: Counts) void {
        a.write(advance, .{ .import_id = step.import_id, .session = session, .landed = step.ordinal, .dropped_reasoning = counts.dropped_reasoning, .lost_calls = counts.lost_calls, .operation = counts.operation });
    }

    pub fn queueTurn(_: Step, a: anytype, session: rsql.SessionHead, turn_id: u64) void {
        a.write(mark_turn, .{ .turn_id = turn_id, .session = session });
    }
};

const next_item = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT EXISTS(SELECT 1 FROM session WHERE session_ref=?1 AND import_id=?2 AND import_next_ordinal=?3 AND import_sealed_at IS NULL) AS fits",
    .Args = struct { session: []const u8, import_id: u64, ordinal: u64 },
    .Row = struct { fits: bool },
    .cardinality = .one,
});

const advance = rsql.Write(.{
    .loop_debt = true,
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

test "an import step is keyed by import and ordinal, and holds by that key" {
    const step: Step = .{ .import_id = 3, .ordinal = 7 };
    try std.testing.expectEqual(import_hold.Hold.admitted, Step.hold(&step, "rui.core/import/3/7", true, true));
    try std.testing.expectEqual(import_hold.Hold.unsaved, Step.hold(&step, "rui.core/import/3/8", true, true));
    try std.testing.expectEqual(import_hold.Hold.refused, Step.hold(null, "rui.core/import/3/7", true, true));
    var buffer: [Step.max_key_bytes]u8 = undefined;
    const widest: Step = .{ .import_id = std.math.maxInt(u64), .ordinal = std.math.maxInt(u64) };
    try std.testing.expectEqual(Step.max_key_bytes, widest.key(&buffer).len);
}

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
    session_not_fresh,
    source_in_other_session,
    session_holds_other_source,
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

const ImportSession = struct { session: rsql.SessionHead, has_input: bool, next_import_id: rsql.Positive };
const session_facts = SessionFacts();
fn SessionFacts() type {
    return rsql.Read(.{
        .sql = "SELECT " ++ rsql.session_head_columns ++ "," ++
            "(EXISTS(SELECT 1 FROM admission a WHERE a.session_ref=s.session_ref) OR " ++ @import("session_obligation.zig").hasChildrenSql() ++ ") AS has_input," ++
            "(SELECT COALESCE(MAX(import_id),0)+1 FROM session) AS next_import_id " ++
            "FROM session s LEFT JOIN session_state s_state ON s_state.session_ref=s.session_ref WHERE s.session_ref=?1",
        .Args = struct { session: []const u8 },
        .Row = ImportSession,
        .cardinality = .optional,
    });
}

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

pub const Begin = struct {
    pub const client_operation = .import_begin;
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .facts = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn fromClient(_: *const Begin) bool {
        return true;
    }
    pub fn owner(t: *const Begin) transition.Owner {
        return transition.ownerOf(t.input.session);
    }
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
    count_mismatch: struct { landed: u64 },
    item_unfinished,
};

const seal_facts = rsql.Read(.{
    .sql = "SELECT " ++ rsql.sessionHeadColumnsOf("session") ++ ",import_next_ordinal AS next_ordinal,import_sealed_at IS NOT NULL AS sealed," ++
        "EXISTS(SELECT 1 FROM model_call c @index(model_call_import_ordinal) WHERE c.session_ref=session.session_ref AND c.import_ordinal=session.import_next_ordinal " ++
        "AND (c.resolved_at=0 OR EXISTS(SELECT 1 FROM action_operation o WHERE o.session_ref=c.session_ref AND o.parent_operation_id=c.operation_id AND o.resolution_code IS NULL))) AS item_unfinished " ++
        "FROM session LEFT JOIN session_state session_state ON session_state.session_ref=session.session_ref WHERE import_id=?1",
    .Args = struct { import_id: u64 },
    .Row = struct { session: rsql.SessionHead, next_ordinal: u64, sealed: bool, item_unfinished: bool },
    .cardinality = .optional,
});

pub const SealFacts = struct {
    pub const path: transition.Path = .edge;
    pub const Input = u64;
    pub const Result = seal_facts.Result;

    input: Input,
    found: Result = null,

    pub fn queue(t: *SealFacts, r: anytype) void {
        r.read(seal_facts, .{ .import_id = t.input }, &t.found);
    }

    pub fn result(t: *const SealFacts) !Result {
        return t.found;
    }
};

const seal = rsql.Write(.{
    .sql = "UPDATE session SET import_sealed_at=@now WHERE import_id=?1 AND session_ref=@session(?2) AND import_next_ordinal=?3 AND import_sealed_at IS NULL",
    .Args = struct { import_id: u64, session: rsql.SessionHead, items: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.SelectionChanged } },
});

pub const Seal = struct {
    pub const client_operation = .import_seal;
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .refresh = .{.branch} });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const Seal) transition.Owner {
        return .{ .session = t.input.facts.session.ref };
    }
    pub const begin: ?rounds.At = null;
    pub const Input = struct { import_id: u64, items: u64, facts: seal_facts.Row, refresh: bool = false };
    pub const Result = SealAnswer;
    pub const Ordinary = error{};
    pub const Guards = Declined;
    pub const Declined = error{SelectionChanged};

    input: Input,

    current: seal_facts.Result = null,

    pub fn step(t: *Seal, r: *transition.Round(Seal), ran: ?rounds.At) !transition.Next(Seal) {
        if (ran == null and t.input.refresh) {
            r.read(seal_facts, .{ .import_id = t.input.import_id }, &t.current);
            return .{ .round = .refresh };
        }
        const found = if (ran == null) t.input.facts else t.current orelse return .{ .done = .import_not_found };
        if (!std.mem.eql(u8, &found.session.ref, &t.input.facts.session.ref)) return error.CorruptStore;
        if (found.sealed) return .{ .done = .sealed };
        if (found.next_ordinal != t.input.items) return .{ .done = .{ .count_mismatch = .{ .landed = found.next_ordinal } } };
        if (found.item_unfinished) return .{ .done = .item_unfinished };
        r.write(seal, .{ .import_id = t.input.import_id, .session = found.session, .items = t.input.items });
        return .commit;
    }

    pub fn declined(_: *const Seal, _: Declined) SealAnswer {
        return .import_not_found;
    }

    pub fn committed(_: *const Seal) SealAnswer {
        return .sealed;
    }
};
