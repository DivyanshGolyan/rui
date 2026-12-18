const Bounded = @import("../../bounded.zig").Bounded;
const session_id = @import("../../session_id.zig");
const rsql = @import("../rsql.zig");
const command = @import("command.zig");
const peer = @import("peer.zig");
const session_inbox = @import("session_inbox.zig");
const store_core = @import("../Store.zig");
const transition = @import("../transition.zig");
const Ref = Bounded(session_id.bytes);

pub const origin = rsql.Read(.{
    .sql = "SELECT s.created_seq FROM session s JOIN action_operation a ON a.session_ref=s.session_ref " ++
        "WHERE s.session_ref=?1 AND a.action_id=?2 AND a.approval_position IS NOT NULL",
    .Args = struct { session: []const u8, action: u64 },
    .Row = struct { created_seq: u64 },
    .cardinality = .optional,
});

const target = rsql.Read(.{
    .sql = "SELECT " ++ rsql.session_head_columns ++ ",f.source_ref AS source,f.position FROM session s " ++
        "JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "LEFT JOIN session_inbox f @index(session_inbox_source) ON f.target_ref=s.session_ref AND f.kind='approval' AND f.source_id=?3 " ++
        "WHERE s.session_ref=?1 AND s.created_seq=?2",
    .Args = struct { session: Ref, birth: u64, action: u64 },
    .Row = struct { session: rsql.SessionHead, source: ?Ref, position: ?rsql.Positive },
    .cardinality = .optional,
});

const insert = rsql.Write(.{
    .sql = "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,applied_at,outcome) VALUES(?1,?2,?3,'approval',?4,?5,@now,'applied')",
    .Args = struct { id: u64, target: Ref, source: Ref, action: u64, position: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const Facts = struct {
    receipt: command.saved_command.Result = null,
    receiver: target.Result = null,

    fn read(facts: *Facts, a: anytype, mail: *const peer.Envelope) void {
        command.lookupCommand(a, mail.key.slice(), &facts.receipt);
        a.read(target, .{ .session = mail.row.target_ref, .birth = mail.row.target_seq, .action = mail.row.cause_position.get() }, &facts.receiver);
    }

    fn verdict(facts: *const Facts, mail: *const peer.Envelope) !?peer.Receipt {
        switch (try command.classify(enum { gone }, &facts.receipt, .message, mail.target(), &command.mailDigest(mail))) {
            .accepted => return .replayed,
            .rejected => return .gone,
            .conflict => return .conflict,
            .fresh => {},
        }
        const receiver = facts.receiver orelse return .gone;
        const source = receiver.source orelse return null;
        if (!source.eql(mail.row.origin_ref.slice())) return .conflict;
        return if (receiver.position == null) .gone else .replayed;
    }
};

pub fn readReceipt(a: anytype, mail: *const peer.Envelope) !?command.Reply {
    var facts: Facts = .{};
    facts.read(a, mail);
    try a.run();
    const accepted = switch (try facts.verdict(mail) orelse return null) {
        .replayed => true,
        .gone => false,
        else => return error.CorruptStore,
    };
    return .{ .accepted = accepted, .present = facts.receiver != null };
}

pub const Receive = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .facts = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const Receive) transition.Owner {
        return transition.ownerOf(t.input.mail.target());
    }
    pub const begin: ?rounds.At = .facts;
    pub const Input = struct { mail: *const peer.Envelope, origin_birth: ?u64 };
    pub const Result = peer.Receipt;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{};
    pub const Declined = error{};

    const gone: command.StoredAnswer = .{ .accepted = false, .code = @FieldType(command.StoredAnswer, "code").from("gone") catch unreachable };

    input: Input,
    facts: Facts = .{},

    pub fn step(t: *Receive, r: *transition.Round(Receive), ran: ?rounds.At) !transition.Next(Receive) {
        const mail = t.input.mail;
        if (ran == null) {
            t.facts.read(r, mail);
            return .{ .round = .facts };
        }
        if (try t.facts.verdict(mail)) |reply| return .{ .done = reply };
        const live = t.input.origin_birth == mail.row.origin_seq;
        try command.queueCommand(r, mail.key.slice(), .message, mail.target(), &command.mailDigest(mail), null, null, if (live) &.{ .accepted = true } else &gone, .{});
        r.peerChanged();
        if (live) {
            const action = mail.row.cause_position.get();
            r.write(insert, .{
                .id = try r.identity(.inbox_id),
                .target = mail.row.target_ref,
                .source = mail.row.origin_ref,
                .action = action,
                .position = try r.activityPosition(t.facts.receiver.?.session),
            });
            try peer.publishApproval(r, mail.target(), action, mail.row.origin_ref.slice(), mail.row.origin_seq);
        }
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    pub fn committed(t: *const Receive) Result {
        return if (t.input.origin_birth == t.input.mail.row.origin_seq) .applied else .gone;
    }
};

pub const next_legacy = rsql.Read(.{
    .sql = "SELECT inbox_id,target_ref AS target,source_ref AS source,source_id AS action FROM session_inbox @index(session_inbox_open) WHERE applied_at=0 AND kind='approval' AND position IS NULL ORDER BY kind,target_ref,inbox_id LIMIT 1",
    .Args = struct {},
    .Row = struct { inbox_id: rsql.Positive, target: Ref, source: Ref, action: rsql.Positive },
    .cardinality = .optional,
});

const legacy_target = rsql.Read(.{
    .sql = "SELECT " ++ rsql.session_head_columns ++ " FROM session s JOIN session_state s_state ON s_state.session_ref=s.session_ref WHERE s.session_ref=?1",
    .Args = struct { session: Ref },
    .Row = struct { session: rsql.SessionHead },
    .cardinality = .optional,
});

const position = rsql.Write(.{
    .sql = "UPDATE session_inbox SET position=?2,applied_at=@now,outcome='applied' WHERE inbox_id=?1 AND position IS NULL AND applied_at=0",
    .Args = struct { inbox_id: u64, position: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const FinishLegacy = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .pending = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(t: *const FinishLegacy) transition.Owner {
        return transition.ownerOf(t.input.row.target.slice());
    }
    pub const begin: ?rounds.At = .pending;
    pub const Input = struct { row: next_legacy.Row, origin_birth: ?u64 };
    pub const Result = void;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,
    receiver: legacy_target.Result = null,

    pub fn step(t: *FinishLegacy, r: *transition.Round(FinishLegacy), ran: ?rounds.At) !transition.Next(FinishLegacy) {
        const row = &t.input.row;
        if (ran == null) {
            r.read(legacy_target, .{ .session = row.target }, &t.receiver);
            return .{ .round = .pending };
        }
        if (t.receiver) |found| r.obligationsChanged(found.session);
        if (t.receiver == null or t.input.origin_birth == null) {
            session_inbox.queueGone(r, row.inbox_id.get());
        } else {
            const positions = try r.positions(t.receiver.?.session);
            r.write(position, .{ .inbox_id = row.inbox_id.get(), .position = try positions.take(1) });
            try peer.publishApproval(r, row.target.slice(), row.action.get(), row.source.slice(), t.input.origin_birth.?);
        }
        return .commit;
    }

    pub fn committed(_: *const FinishLegacy) Result {}
};
