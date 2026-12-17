const Bounded = @import("../../bounded.zig").Bounded;
const session_id = @import("../../session_id.zig");
const rsql = @import("../rsql.zig");
const session_inbox = @import("session_inbox.zig");
const store_core = @import("../Store.zig");
const transition = @import("../transition.zig");

const insert = rsql.Write(.{
    .loop_debt = true,
    .sql = "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id) " ++
        "SELECT ?1,s.parent_ref,?2,'approval',?3 FROM session s WHERE s.session_ref=?4 AND s.parent_ref IS NOT NULL " ++
        "AND " ++ session_inbox.present("s.parent_ref") ++ " AND NOT EXISTS(SELECT 1 FROM session_inbox f WHERE f.target_ref=s.parent_ref AND f.kind='approval' AND f.source_id=?3)",
    .Args = struct { inbox_id: u64, child: []const u8, source_id: u64, from: []const u8 },
    .expect = .{ .at_most = 1 },
});

pub fn queue(a: anytype, from: []const u8, child: []const u8, source_id: u64) !void {
    a.write(insert, .{ .inbox_id = try a.identity(.inbox_id), .child = child, .source_id = source_id, .from = from });
}

pub const next = rsql.Read(.{
    .sql = "SELECT inbox_id FROM session_inbox @index(session_inbox_open) WHERE applied_at=0 AND kind='approval' AND position IS NULL ORDER BY kind,target_ref,inbox_id LIMIT 1",
    .Args = struct {},
    .Row = struct { inbox_id: rsql.Positive },
    .cardinality = .optional,
});

const pending = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ rsql.session_head_columns ++ ",f.source_ref,f.source_id " ++
        "FROM session_inbox f JOIN session s ON s.session_ref=f.target_ref JOIN session_state s_state ON s_state.session_ref=s.session_ref WHERE f.inbox_id=?1 AND f.kind='approval' AND f.applied_at=0 AND f.position IS NULL",
    .Args = struct { inbox_id: u64 },
    .Row = struct { session: rsql.SessionHead, source_ref: Bounded(session_id.bytes), source_id: rsql.Positive },
    .cardinality = .optional,
});

const still_open = rsql.Read(.{
    .loop_debt = true,
    .sql = "SELECT " ++ session_inbox.present("target_ref") ++ " AS target," ++
        session_inbox.present("source_ref") ++ " AS source FROM session_inbox WHERE inbox_id=?1 AND kind='approval' AND applied_at=0",
    .Args = struct { inbox_id: u64 },
    .Row = struct { target: bool, source: bool },
    .cardinality = .optional,
});

const position = rsql.Write(.{
    .sql = "UPDATE session_inbox SET position=?2,applied_at=@now,outcome='applied' WHERE inbox_id=?1 AND position IS NULL AND applied_at=0",
    .Args = struct { inbox_id: u64, position: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const Deliver = struct {
    pub const rounds = transition.rounds(.{ .pending = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(_: *const Deliver) transition.Owner {
        return .chosen;
    }
    pub const begin: ?rounds.At = .pending;
    pub const Input = struct { inbox_id: u64 };
    pub const Result = bool;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,
    facts: pending.Result = undefined,
    open: still_open.Result = undefined,

    pub fn step(t: *Deliver, r: *transition.Round(Deliver), ran: ?rounds.At) !transition.Next(Deliver) {
        const inbox_id = t.input.inbox_id;
        if (ran == null) {
            r.read(pending, .{ .inbox_id = inbox_id }, &t.facts);
            r.read(still_open, .{ .inbox_id = inbox_id }, &t.open);
            return .{ .round = .pending };
        }
        const open = t.open orelse return .{ .done = false };
        if (!open.target or !open.source) {
            session_inbox.queueGone(r, inbox_id);
            return t.finish(r);
        }
        const found = if (t.facts) |*row| row else return .{ .done = false };
        r.own(&found.session.ref);
        const positions = try r.positions(found.session);
        r.write(position, .{ .inbox_id = inbox_id, .position = try positions.take(1) });
        try queue(r, &found.session.ref, found.source_ref.slice(), found.source_id.get());
        return t.finish(r);
    }

    fn finish(_: *Deliver, r: *transition.Round(Deliver)) !transition.Next(Deliver) {
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    pub fn committed(_: *const Deliver) Result {
        return true;
    }
};
