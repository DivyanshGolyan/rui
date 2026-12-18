const std = @import("std");
const Bounded = @import("../../bounded.zig").Bounded;
const change_ring = @import("../../change_ring.zig");
const obligation_rule = @import("../../obligation_rule.zig");
const session_id = @import("../../session_id.zig");
const rsql = @import("../rsql.zig");
const peer = @import("peer.zig");
const session_inbox = @import("session_inbox.zig");

pub const read = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT (SELECT obligation_since FROM session WHERE session_ref=?1) AS owed_since," ++ backgroundSql("?1") ++ " AS background",
    .Args = struct { session: []const u8 },
    .Row = struct { owed_since: ?rsql.Positive, background: bool },
    .cardinality = .each,
});

pub fn backgroundSql(comptime session: []const u8) []const u8 {
    return "EXISTS(SELECT 1 FROM action_operation action @index(action_operation_acceptance) WHERE action.session_ref=" ++ session ++
        " AND action.acceptance_position IS NULL AND action.background_position IS NOT NULL AND action.resolution_code IS NULL)";
}

pub fn firstChildSql(comptime parent: []const u8, comptime exclusion: []const u8) []const u8 {
    return "(SELECT obligation_since FROM session @index(session_obligation_parent) WHERE parent_ref=" ++ parent ++
        " AND obligation_since IS NOT NULL" ++ exclusion ++ " ORDER BY obligation_since,session_ref LIMIT 1)";
}

pub fn hasChildrenSql(comptime local: bool) []const u8 {
    return if (local) "EXISTS(SELECT 1 FROM session_child c WHERE c.sender_ref=s.session_ref AND c.sender_seq=s.birth_id AND c.retired=0)" else "EXISTS(SELECT 1 FROM session child WHERE child.parent_ref=s.session_ref)";
}

pub fn treeSql(comptime local: bool) []const u8 {
    const held = if (local) " OR " ++ heldSql("s.session_ref", "s.birth_id") ++ " IS NOT NULL" else "";
    return "(s.parent_ref IS NOT NULL OR " ++ hasChildrenSql(local) ++ held ++ ")";
}

fn registeredSql(comptime session: []const u8, comptime birth: []const u8) []const u8 {
    return "(SELECT c.since FROM session_child c @index(session_child_since) WHERE c.sender_ref=" ++ session ++ " AND c.sender_seq=" ++ birth ++
        " AND c.retired=0 AND c.since IS NOT NULL ORDER BY c.since LIMIT 1)";
}

fn heldSql(comptime session: []const u8, comptime birth: []const u8) []const u8 {
    return "(SELECT min(p.since) FROM pending_child_result p WHERE p.delivered IS NULL AND p.target_ref=" ++ session ++ " AND p.target_birth=" ++ birth ++ ")";
}

pub fn remainingSql(comptime session: []const u8, comptime birth: []const u8) []const u8 {
    return "coalesce(" ++ registeredSql(session, birth) ++ "," ++ heldSql(session, birth) ++ ")";
}

fn openTurnSql(comptime session: []const u8, comptime owner: []const u8) []const u8 {
    return "(SELECT admitted_at FROM admission WHERE " ++ owner ++ "admission_id=(SELECT t.first_admission_id FROM turn t @index(turn_open) WHERE t.outcome_at=0 AND t.session_ref=" ++ session ++ "))";
}

fn queuedInputSql(comptime session: []const u8) []const u8 {
    return "(SELECT min(m.admitted_at) FROM admission m @index(admission_session_order) WHERE m.session_ref=" ++ session ++
        " AND m.turn_id IS NULL AND m.admission_id>coalesce((SELECT admission_cutoff FROM command WHERE session_ref=" ++ session ++
        " ORDER BY admission_cutoff DESC LIMIT 1),0))";
}

fn publicationSql(comptime session: []const u8) []const u8 {
    return "(SELECT min(m.admitted_at) FROM session_inbox f @index(session_inbox_feed) " ++
        "JOIN action_operation a ON a.action_id=f.source_id " ++
        "JOIN model_call op ON op.operation_id=a.parent_operation_id " ++
        "JOIN turn t ON t.turn_id=op.turn_id " ++
        "JOIN admission m ON m.admission_id=t.first_admission_id " ++
        "WHERE f.target_ref=" ++ session ++ " AND f.position IS NULL AND f.applied_at=0 AND f.kind='approval' AND " ++ session_inbox.present("f.source_ref") ++ ")";
}

fn owedMessageSql(comptime session: []const u8) []const u8 {
    return "(SELECT min(m.admitted_at) FROM session_outbox f @index(session_outbox_target) " ++
        "JOIN turn t ON t.turn_id=f.cause_position AND t.session_ref=f.origin_ref JOIN admission m ON m.admission_id=t.first_admission_id " ++
        "JOIN session child ON child.session_ref=f.origin_ref AND child.birth_id=f.origin_seq " ++
        "JOIN session_state h ON h.session_ref=child.session_ref " ++
        "WHERE f.target_ref=" ++ session ++ " AND f.answer IS NULL AND f.kind IN ('ending','input') AND t.outcome_code IS NOT NULL " ++
        "AND NOT " ++ @import("turn.zig").TurnOutcome.confirmsParentSql("t") ++ " " ++
        "AND NOT EXISTS(SELECT 1 FROM session_inbox received @index(session_inbox_source) WHERE received.target_ref=f.target_ref AND received.kind='ending' AND received.source_id=f.cause_position AND received.message_delivered=1))";
}

const inputs = [_]rsql.Input{
    .{ .table = "admission" },
    .{ .table = "command" },
    .{ .table = "session_inbox" },
    .{ .table = "session_outbox" },
    .{ .table = "turn", .columns = &.{ "session_ref", "first_admission_id", "outcome_code" } },
    .{ .table = "session", .columns = &.{ "parent_ref", "obligation_since" } },
};

pub fn moves(comptime sql: []const u8) bool {
    return comptime rsql.writesInput(sql, &inputs);
}

test "only writes to what an obligation reads move it" {
    const cases = [_]struct { sql: []const u8, moves: bool }{
        .{ .sql = "INSERT INTO admission(admission_id,session_ref) VALUES(?1,@session(?2))", .moves = true },
        .{ .sql = "UPDATE admission SET turn_id=?1 WHERE session_ref=@session(?2)", .moves = true },
        .{ .sql = "UPDATE session_inbox SET applied_at=1 WHERE target_ref=?1 AND applied_at=0", .moves = true },
        .{ .sql = "INSERT INTO command(command_key,session_ref) VALUES(?1,@session(?2))", .moves = true },
        .{ .sql = "INSERT INTO turn(turn_id,session_ref,outcome_code) VALUES(?1,@session(?2),NULL)", .moves = true },
        .{ .sql = "UPDATE turn SET outcome_code=?2 WHERE turn_id=?1", .moves = true },
        .{ .sql = "UPDATE turn SET input_cutoff=?2,operation_id=?3 WHERE turn_id=?1 AND outcome_code IS NULL", .moves = false },
        .{ .sql = "UPDATE session SET obligation_since=?2 WHERE session_ref=@session(?1)", .moves = true },
        .{ .sql = "UPDATE session SET label=?2 WHERE session_ref=@session(?1)", .moves = false },
        .{ .sql = "INSERT INTO model_call(operation_id,session_ref) VALUES(?1,@session(?2))", .moves = false },
        .{ .sql = "DELETE FROM model_call WHERE operation_id=?1", .moves = true },
        .{ .sql = "WITH x AS (SELECT 1) INSERT INTO turn(turn_id) SELECT 1 FROM x", .moves = true },
    };
    inline for (cases) |case| try std.testing.expectEqual(case.moves, comptime moves(case.sql));
}

const Ref = Bounded(session_id.bytes);
const Args = struct { one: Ref, two: Ref, three: Ref, four: Ref };
const in_level = " IN (?1,?2,?3,?4)";

comptime {
    std.debug.assert(obligation_rule.max_chains == @typeInfo(Args).@"struct".field_names.len);
}

fn localColumns(comptime owner: []const u8) []const u8 {
    return ",s.parent_ref,s.obligation_since AS saved," ++
        openTurnSql("s.session_ref", owner) ++ " AS open_turn," ++
        queuedInputSql("s.session_ref") ++ " AS queued_input,";
}

const fact_columns = localColumns("") ++
    publicationSql("s.session_ref") ++ " AS publication," ++
    owedMessageSql("s.session_ref") ++ " AS owed_message," ++
    firstChildSql("s.session_ref", "") ++ " AS child ";

const facts = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ rsql.session_head_columns ++ fact_columns ++
        "FROM session s JOIN session_state s_state ON s_state.session_ref=s.session_ref WHERE s.session_ref" ++ in_level,
    .Args = Args,
    .Row = FactsRow,
    .cardinality = .each,
});

const FactsRow = struct {
    session: rsql.SessionHead,
    parent_ref: ?Ref,
    saved: ?rsql.Positive,
    open_turn: ?rsql.Positive,
    queued_input: ?rsql.Positive,
    publication: ?rsql.Positive,
    owed_message: ?rsql.Positive,
    child: ?rsql.Positive,
};

pub const set_since = rsql.Write(.{
    .sql = "UPDATE session SET obligation_since=?2 WHERE session_ref=@session(?1)",
    .Args = struct { session: rsql.SessionHead, since: ?u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

fn LevelFor(comptime Row: type, comptime width: usize) type {
    return struct {
        places: [width]obligation_rule.Ref = undefined,
        rows: [width]?Row = @splat(null),
        count: u8 = 0,

        fn add(level: *@This(), place: obligation_rule.Ref) void {
            for (level.places[0..level.count]) |*held| if (std.mem.eql(u8, held, &place)) return;
            level.places[level.count] = place;
            level.count += 1;
        }

        fn parentOf(level: *const @This(), place: obligation_rule.Ref) ?obligation_rule.Ref {
            for (level.places[0..level.count], level.rows[0..level.count]) |*held, *row| {
                if (!std.mem.eql(u8, held, &place)) continue;
                const found = row.* orelse return null;
                return refOf(found.parent_ref);
            }
            return null;
        }

        pub fn visit(level: *@This(), row: *const Row) bool {
            const key = if (Row == FactsRow) &row.session.ref else row.session_ref.slice();
            for (level.places[0..level.count], level.rows[0..level.count]) |*place, *into| {
                if (std.mem.eql(u8, place, key)) into.* = row.*;
            }
            return true;
        }

        fn gather(chains: []const obligation_rule.Chain) @This() {
            var level: @This() = .{};
            for (chains) |*chain| level.add(chain.at orelse continue);
            return level;
        }

        fn advance(level: *const @This(), chains: []obligation_rule.Chain) !void {
            for (chains) |*chain| {
                const at = chain.at orelse continue;
                chain.up(level.parentOf(at)) catch return error.CorruptStore;
            }
        }
    };
}

const Level = LevelFor(FactsRow, obligation_rule.max_chains);

fn scalarArgs(level: *const Level) Args {
    std.debug.assert(level.count > 0);
    var out: Args = undefined;
    inline for (.{ "one", "two", "three", "four" }, 0..) |field, index| {
        @field(out, field) = .{ .bytes = level.places[@min(index, level.count - 1)], .len = session_id.bytes };
    }
    return out;
}

pub const Walk = struct {
    chains: [rsql.HeadsRead.capacity]obligation_rule.Chain = undefined,
    first: usize = 0,
    len: usize = 0,
    level: Level = undefined,

    pub fn add(self: *Walk, ref: change_ring.Id) void {
        self.chains[self.len] = .start(ref);
        self.len += 1;
    }

    fn active(self: *Walk) []obligation_rule.Chain {
        return self.chains[self.first..@min(self.len, self.first + obligation_rule.max_chains)];
    }

    pub fn queue(self: *Walk, a: anytype) bool {
        while (self.first < self.len) : (self.first += obligation_rule.max_chains) {
            self.level = .gather(self.active());
            if (self.level.count == 0) continue;
            a.readEach(facts, scalarArgs(&self.level), self.level.count, &self.level);
            return true;
        }
        return false;
    }

    pub fn settle(self: *Walk, a: anytype) !void {
        for (self.level.rows[0..self.level.count]) |*row| {
            const found = if (row.*) |*each| each else continue;
            a.obligationTouch(found.session);
            const update = decide(found) orelse continue;
            a.write(set_since, .{ .session = found.session, .since = update.since });
        }
        try self.level.advance(self.active());
    }
};

const Update = struct { since: ?u64 };

fn decide(found: anytype) ?Update {
    const local = @hasField(@TypeOf(found.*), "birth_id");
    const decided = obligation_rule.since(.{
        .open_turn = rsql.Positive.optional(found.open_turn),
        .queued_input = rsql.Positive.optional(found.queued_input),
        .publication = if (local) null else rsql.Positive.optional(found.publication),
        .owed_message = if (local) rsql.Positive.optional(found.held) else rsql.Positive.optional(found.owed_message),
        .child = rsql.Positive.optional(found.child),
    });
    if (obligation_rule.differs(decided, rsql.Positive.optional(found.saved)))
        return .{ .since = decided };
    return null;
}

pub const ReconcileSet = struct {
    pub const Read = rsql.Read(.{
        .sql = "SELECT k.id,s.session_ref,s.workspace_key" ++ fact_columns ++
            "FROM @rows(?1) k JOIN session s ON s.session_ref=k.session",
        .Args = rsql.RowList(struct { id: u64, session: change_ring.Id }),
        .Row = struct {
            id: u64,
            session_ref: Ref,
            workspace_key: rsql.Positive,
            parent_ref: ?Ref,
            saved: ?rsql.Positive,
            open_turn: ?rsql.Positive,
            queued_input: ?rsql.Positive,
            publication: ?rsql.Positive,
            owed_message: ?rsql.Positive,
            child: ?rsql.Positive,
        },
        .cardinality = .each,
    });

    const edge_facts = edgeFacts(false);
    const mail_facts = edgeFacts(true);

    const EdgeRow = struct {
        id: u64,
        session_ref: Ref,
        workspace_key: rsql.Positive,
        birth_id: u64,
        parent_seq: ?u64,
        parent_ref: ?Ref,
        saved: ?rsql.Positive,
        open_turn: ?rsql.Positive,
        queued_input: ?rsql.Positive,
        child: ?rsql.Positive,
        held: ?rsql.Positive,
    };

    fn edgeFacts(comptime custody: bool) type {
        const held = if (custody) heldSql("s.session_ref", "s.birth_id") else "NULL";
        return rsql.Read(.{
            .loop_debt = true,
            .sql = "SELECT k.id,s.session_ref,s.workspace_key,s.birth_id,s.parent_seq" ++ localColumns("session_ref=s.session_ref AND ") ++
                registeredSql("s.session_ref", "s.birth_id") ++ " AS child," ++ held ++ " AS held " ++
                "FROM @rows(?1) k JOIN session s ON s.session_ref=k.session",
            .Args = Read.Args,
            .Row = EdgeRow,
            .cardinality = .each,
        });
    }

    const Changes = @import("../access.zig").HeadChange.ObligationStatement.Args.Buffer;
    pub const Edges = struct {
        level: LevelFor(edge_facts.Row, Read.Args.max) = .{},
        batch: Read.Args.Buffer = .{},
        changes: Changes = .{},
        mail: union { snapshots: peer.Snapshots, posts: @import("mail.zig").Posts } = undefined,
    };
    pub const WalkSet = struct {
        chains: [Read.Args.max]obligation_rule.Chain = undefined,
        len: usize,
        level: LevelFor(Read.Row, Read.Args.max) = undefined,
        batch: Read.Args.Buffer = .{},
        changes: Changes = .{},

        pub fn start(self: *WalkSet, keys: []const change_ring.Id) void {
            self.len = keys.len;
            for (self.chains[0..self.len], keys) |*chain, key| chain.* = .start(key);
        }

        pub fn queue(self: *WalkSet, writer: anytype) bool {
            self.level = .gather(self.chains[0..self.len]);
            if (self.level.count == 0) return false;
            queueLevel(Read, writer, self);
            return true;
        }

        pub fn settle(self: *WalkSet, writer: anytype, comptime Write: type) !void {
            const crossing = writer.cross(.ancestor_reconcile);
            defer _ = writer.cross(crossing);
            try settleLevel(Read, writer, self, Write);
            try self.level.advance(self.chains[0..self.len]);
        }
    };

    pub fn queueEdges(writer: anytype, level: *Edges, keys: []const change_ring.Id) void {
        for (keys) |key| level.level.add(key);
        if (writer.usesSessionMail()) {
            level.mail = .{ .posts = .{} };
            queueLevel(mail_facts, writer, level);
        } else {
            level.mail = .{ .snapshots = .{} };
            queueLevel(edge_facts, writer, level);
        }
    }

    pub fn settleEdges(writer: anytype, level: *Edges, comptime Write: type) !void {
        if (writer.usesSessionMail()) return settleLevel(mail_facts, writer, level, Write);
        try settleLevel(edge_facts, writer, level, Write);
    }

    fn queueLevel(comptime Source: type, writer: anytype, state: anytype) void {
        const level = &state.level;
        const batch = &state.batch;
        batch.* = .{};
        for (level.places[0..level.count], 0..) |place, i| batch.add(.{ .id = i, .session = place });
        writer.readEach(Source, batch.args(), batch.count, level);
    }

    fn settleLevel(comptime Source: type, writer: anytype, state: anytype, comptime Write: type) !void {
        const level = &state.level;
        const changes = &state.changes;
        changes.* = .{};
        for (level.rows[0..level.count], level.places[0..level.count], 0..) |*row, *place, i| {
            const found = if (row.*) |*each| each else if (Source != Read) return error.CorruptStore else continue;
            if (found.id != i) return error.CorruptStore;
            writer.lane.host.touchedSessions().touch(place, found.workspace_key.get());
            const update = decide(found) orelse continue;
            changes.add(.{ .session = place.*, .since = update.since });
            if (Source == edge_facts) try state.mail.snapshots.add(writer, found, update.since);
            if (Source == mail_facts) {
                const parent = found.parent_ref orelse continue;
                const address = try @import("mail.zig").Posts.issue(writer, .{
                    .from = .{ .ref = place.*, .id = found.birth_id },
                    .to = .{ .ref = parent.bytes, .id = found.parent_seq orelse return error.CorruptStore },
                });
                state.mail.posts.append(address, .owed, .{ .small = if (update.since) |time| .{ .number = time } else .clear }) catch return error.CorruptStore;
            }
        }
        if (changes.count != 0) {
            writer.writeCount(Write, changes.args(), changes.count);
            if (Source == edge_facts) state.mail.snapshots.publish(writer);
            if (Source == mail_facts) state.mail.posts.post(writer);
        }
    }
};

fn refOf(value: ?Ref) ?obligation_rule.Ref {
    const held = value orelse return null;
    const bytes = held.slice();
    if (bytes.len != session_id.bytes) return null;
    return bytes[0..session_id.bytes].*;
}

pub const Oracle = if (@import("builtin").is_test) struct {
    const projection_sql = "WITH RECURSIVE obligation_walk(root_ref,session_ref,birth) AS (" ++
        "SELECT session_ref,session_ref,birth_id FROM session WHERE session_ref" ++ in_level ++ " UNION " ++
        "SELECT w.root_ref,c.session_ref,c.birth_id FROM obligation_walk w JOIN session c ON c.parent_ref=w.session_ref AND c.parent_seq=w.birth)," ++
        "seeds(session_ref,since) AS (" ++
        "SELECT t.session_ref,m.admitted_at FROM turn t JOIN admission m ON m.admission_id=t.first_admission_id WHERE t.outcome_at=0 UNION ALL " ++
        "SELECT m.session_ref,m.admitted_at FROM admission m WHERE m.turn_id IS NULL AND NOT EXISTS(" ++
        "SELECT 1 FROM command stop WHERE stop.session_ref=m.session_ref AND stop.admission_cutoff>=m.admission_id) UNION ALL " ++
        "SELECT f.target_ref,m.admitted_at FROM session_inbox f JOIN session origin ON origin.session_ref=f.source_ref " ++
        "JOIN action_operation a ON a.action_id=f.source_id JOIN model_call op ON op.operation_id=a.parent_operation_id " ++
        "JOIN turn t ON t.turn_id=op.turn_id JOIN admission m ON m.admission_id=t.first_admission_id " ++
        "WHERE f.position IS NULL AND f.applied_at=0 AND f.kind='approval' UNION ALL " ++
        "SELECT f.target_ref,m.admitted_at FROM session_outbox f JOIN session origin ON origin.session_ref=f.origin_ref AND origin.birth_id=f.origin_seq " ++
        "JOIN session_state h ON h.session_ref=origin.session_ref JOIN turn t ON t.turn_id=f.cause_position AND t.session_ref=f.origin_ref " ++
        "JOIN admission m ON m.admission_id=t.first_admission_id WHERE f.kind IN ('ending','input') AND f.answer IS NULL AND t.outcome_code IS NOT NULL " ++
        "AND NOT (t.outcome_code='cancelled' AND EXISTS(SELECT 1 FROM command st WHERE st.selected_turn_id=t.turn_id AND st.parent_caused=1)) " ++
        "AND NOT EXISTS(SELECT 1 FROM session_inbox i WHERE i.target_ref=f.target_ref AND i.kind='ending' AND i.source_id=f.cause_position AND i.message_delivered=1)) " ++
        "SELECT w.root_ref AS session_ref,min(d.since) AS owed_since FROM obligation_walk w LEFT JOIN seeds d ON d.session_ref=w.session_ref GROUP BY w.root_ref";

    const stored = rsql.Read(.{
        .sql = "SELECT session_ref,obligation_since AS saved FROM session WHERE session_ref" ++ in_level,
        .Args = Args,
        .Row = struct { session_ref: Ref, saved: ?rsql.Positive },
        .cardinality = .each,
    });

    pub const projection = rsql.Read(.{
        .sql = projection_sql,
        .Args = Args,
        .Row = struct { session_ref: Ref, owed_since: ?rsql.Positive },
        .cardinality = .each,
        .compound = true,
    });

    pub const Answers = struct { saved: ?u64, derived: ?u64 };

    held: [obligation_rule.max_chains]obligation_rule.Ref = undefined,
    saved: [obligation_rule.max_chains]?u64 = @splat(null),
    derived: [obligation_rule.max_chains]?u64 = @splat(null),
    count: u8 = 0,

    pub fn queue(oracle: *@This(), reader: anytype, sessions: []const obligation_rule.Ref) void {
        oracle.* = .{ .count = @intCast(sessions.len) };
        @memcpy(oracle.held[0..sessions.len], sessions);
        var level: Level = .{};
        for (sessions) |*session| level.add(session.*);
        const args = scalarArgs(&level);
        reader.readEach(Oracle.projection, args, level.count, oracle);
        reader.readEach(stored, args, level.count, oracle);
    }

    pub fn answers(oracle: *const @This(), at: usize) Answers {
        return .{ .saved = oracle.saved[at], .derived = oracle.derived[at] };
    }

    pub fn visit(oracle: *@This(), row: anytype) bool {
        switch (@TypeOf(row.*)) {
            Oracle.projection.Row => for (oracle.held[0..oracle.count], oracle.derived[0..oracle.count]) |*held, *into| {
                if (std.mem.eql(u8, held, row.session_ref.slice())) into.* = rsql.Positive.optional(row.owed_since);
            },
            stored.Row => for (oracle.held[0..oracle.count], oracle.saved[0..oracle.count]) |*held, *into| {
                if (std.mem.eql(u8, held, row.session_ref.slice())) into.* = rsql.Positive.optional(row.saved);
            },
            else => @compileError("the obligation oracle reads no " ++ @typeName(@TypeOf(row.*))),
        }
        return true;
    }
} else struct {};

test "one level's facts read names four Sessions by key and asks each table for one row" {
    const rendered = facts.sql;
    try std.testing.expect(std.mem.startsWith(u8, rendered, "SELECT " ++ rsql.session_head_columns ++ ",s.parent_ref,s.obligation_since AS saved,"));
    try std.testing.expect(std.mem.endsWith(u8, rendered, "FROM session s JOIN session_state s_state ON s_state.session_ref=s.session_ref WHERE s.session_ref IN (?1,?2,?3,?4)"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, rendered, "RECURSIVE"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, rendered, "GROUP BY"));
    try std.testing.expectEqual(@as(usize, 1), set_since.session_fields.len);
}

test "the oracle walks the tree in one recursive statement and answers one row per Session" {
    const rendered = Oracle.projection.sql;
    try std.testing.expect(std.mem.startsWith(u8, rendered, "WITH RECURSIVE obligation_walk("));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "WITH RECURSIVE obligation_walk("));
    for ([_][]const u8{ "session_child", "obligation_since", "last_mail_id" }) |name| {
        try std.testing.expect(std.mem.indexOf(u8, rendered, name) == null);
    }
    try std.testing.expectEqual(@as(usize, 2), @typeInfo(Oracle.projection.Row).@"struct".field_types.len);
}

test "one hop reads only the owner's work and live registered child times" {
    const rendered = ReconcileSet.edge_facts.sql;
    try std.testing.expectEqual(1, std.mem.count(u8, rendered, "JOIN session "));
    try std.testing.expect(std.mem.indexOf(u8, rendered, "session_child_since") != null);
    for ([_][]const u8{ "RECURSIVE", "FROM session ", "session_outbox", "session_inbox", "session_obligation_parent" }) |name| {
        try std.testing.expect(std.mem.indexOf(u8, rendered, name) == null);
    }
}
