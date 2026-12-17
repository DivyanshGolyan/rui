const std = @import("std");
const Bounded = @import("../../bounded.zig").Bounded;
const session_id = @import("../../session_id.zig");
const idempotency_key = @import("../../idempotency_key.zig");
const rsql = @import("../rsql.zig");
const Id = @import("../../change_ring.zig").Id;
const Ref = Bounded(session_id.bytes);

const attach = rsql.Write(.{
    .sql = "INSERT INTO session_child(sender_ref,sender_seq,child_ref,child_seq) SELECT session_ref,created_seq,?2,?3 FROM session WHERE session_ref=?1",
    .Args = struct { parent: []const u8, child: []const u8, created_seq: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub fn register(a: anytype, parent: *const [session_id.bytes]u8, child: *const [session_id.bytes]u8, created_seq: u64) void {
    a.write(attach, .{ .parent = parent, .child = child, .created_seq = created_seq });
}

const active_children = " FROM session_child c WHERE c.retired=0 AND c.sender_ref=";

pub fn countSql(comptime parent: []const u8, comptime birth: []const u8) []const u8 {
    return "(SELECT count(*)" ++ active_children ++ parent ++ " AND c.sender_seq=" ++ birth ++ ")";
}

const send = rsql.Write(.{
    .sql = "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind) " ++
        "SELECT sender_ref,sender_seq,child_ref,child_seq,?6-1+row_number() OVER (ORDER BY child_ref,child_seq),?3,?4,?5,'stop'" ++ active_children ++ "?1 AND c.sender_seq=?2",
    .Args = struct { sender: []const u8, sender_seq: u64, origin: []const u8, origin_seq: u64, cause: u64, first: u64 },
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

pub fn propagate(a: anytype, sender: *const [session_id.bytes]u8, seq: u64, position: u64, count: u64, incoming: ?*const Envelope) !void {
    if (count == 0) return;
    a.writeCount(send, .{
        .sender = sender,
        .sender_seq = seq,
        .first = try takeIds(a, count),
        .origin = if (incoming) |mail| mail.row.origin_ref.slice() else sender,
        .origin_seq = if (incoming) |mail| mail.row.origin_seq else seq,
        .cause = if (incoming) |mail| mail.row.cause_position.get() else position,
    }, count);
}

fn takeIds(a: anytype, count: u64) !u64 {
    const first = try a.identity(.outbox_id);
    for (1..count) |offset| if (try a.identity(.outbox_id) != first + offset) return error.CorruptStore;
    return first;
}

const Kind = enum { stop, ending, event, input, owed };

const publish_owed = rsql.Write(.{
    .sql = "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind,since) " ++
        "SELECT r.session,r.birth,r.parent,r.parent_seq,r.id,r.session,r.birth,r.id,'owed',r.since FROM @rows(?1) r",
    .Args = rsql.RowList(struct { session: Id, birth: u64, parent: Ref, parent_seq: u64, id: u64, since: ?u64 }),
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

pub const Snapshots = struct {
    rows: publish_owed.Args.Buffer = .{},

    pub fn add(batch: *Snapshots, writer: anytype, owner: anytype, since: ?u64) !void {
        const parent = owner.parent_ref orelse return;
        batch.rows.add(.{
            .session = owner.session_ref.bytes,
            .birth = owner.created_seq,
            .parent = parent,
            .parent_seq = owner.parent_seq orelse 0,
            .id = try writer.identity(.outbox_id),
            .since = since,
        });
    }

    pub fn publish(batch: *Snapshots, writer: anytype) void {
        if (batch.rows.count != 0) writer.writeCount(publish_owed, batch.rows.args(), batch.rows.count);
    }
};

const publish_ending = rsql.Write(.{
    .loop_debt = true,
    .sql = "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind) " ++
        "SELECT s.session_ref,s.created_seq,s.parent_ref,coalesce(s.parent_seq,0),?6,?2,coalesce(?3,s.created_seq),?4,?5 " ++
        "FROM session s WHERE s.session_ref=?1 AND s.parent_ref IS NOT NULL",
    .Args = struct { sender: []const u8, origin: []const u8, origin_seq: ?u64, turn_id: u64, kind: Kind, id: u64 },
    .expect = .{ .at_most = 1 },
});

pub fn publish(a: anytype, sender: []const u8, turn_id: u64, relay: ?*const Envelope) !void {
    a.write(publish_ending, .{
        .sender = sender,
        .origin = if (relay) |mail| mail.row.origin_ref.slice() else sender,
        .origin_seq = if (relay) |mail| mail.row.origin_seq else null,
        .turn_id = turn_id,
        .id = try a.identity(.outbox_id),
        .kind = if (relay == null) .ending else .event,
    });
}

const store_id_length = 2 * @import("../schema.zig").store_id_bytes;
const key_format = idempotency_key.reserved_prefix ++ "{s}{s}/{s}/{s}/{d}/{s}/{d}/{d}";
const local_prefix = "do/";

comptime {
    @setEvalBranchQuota(10000);
    const store: [store_id_length]u8 = @splat('f');
    const session: [session_id.bytes]u8 = @splat('x');
    const max = std.math.maxInt(u64);
    for (std.enums.values(Kind)) |kind| {
        const key = std.fmt.comptimePrint(key_format, .{ local_prefix, @tagName(kind), store, session, max, session, max, max });
        if (key.len > idempotency_key.max_bytes) @compileError("delivery key too long for " ++ @tagName(kind));
    }
}

const identity = rsql.Read(.{
    .sql = "SELECT store_id FROM store WHERE slot=1",
    .Args = struct {},
    .Row = struct { store_id: Bounded(store_id_length) },
    .cardinality = .one,
});

const mail_columns = "SELECT sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind,since FROM session_outbox ";
const pending = rsql.Read(.{
    .sql = mail_columns ++ "@index(session_outbox_pending) WHERE answer IS NULL ORDER BY outbox_id,sender_ref,sender_seq,target_ref,target_seq LIMIT 1",
    .Args = struct {},
    .Row = struct {
        sender_ref: Ref,
        sender_seq: u64,
        target_ref: Ref,
        target_seq: u64,
        outbox_id: rsql.Positive,
        origin_ref: Ref,
        origin_seq: u64,
        cause_position: rsql.Positive,
        kind: Kind,
        since: ?rsql.Positive,
    },
    .cardinality = .optional,
});

const pending_pairs = mail_columns ++ "@index(session_outbox_target) WHERE answer IS NULL ";
const first_on_pair = "ORDER BY target_ref,sender_ref,outbox_id LIMIT 1";
const first_pair = rsql.Read(.{
    .sql = pending_pairs ++ first_on_pair,
    .Args = struct {},
    .Row = pending.Row,
    .cardinality = .optional,
});
const after_deferred = rsql.Read(.{
    .sql = pending_pairs ++ "AND target_ref>=?1 AND (target_ref>?1 OR sender_ref>?2) " ++ first_on_pair,
    .Args = struct { target: Ref, sender: Ref },
    .Row = pending.Row,
    .cardinality = .optional,
});

pub const Receipt = enum { applied, replayed, deferred, gone, conflict, infrastructure_failure };

const Key = Bounded(idempotency_key.max_bytes);

fn deliveryKey(row: *const pending.Row, store_id: []const u8, prefix: []const u8) !Key {
    var buffer: [idempotency_key.max_bytes]u8 = undefined;
    return Key.from(try std.fmt.bufPrint(&buffer, key_format, .{
        prefix,                 @tagName(row.kind), store_id,                                                                 row.target_ref.slice(), row.target_seq,
        row.origin_ref.slice(), row.origin_seq,     if (row.kind == .owed) row.outbox_id.get() else row.cause_position.get(),
    }));
}

pub const Ending = struct {
    text: Bounded(256 + @import("../../outcome_code.zig").max_report_bytes) = .{},
    answer: ?@import("../../command_reply.zig").ContentReference = null,
    content_id: ?u64 = null,
    wakes: bool,
};

pub const Envelope = struct {
    ending: ?Ending = null,
    row: pending.Row,
    key: Key,
    local_key: Key,

    pub fn needsPayload(mail: *const Envelope) bool {
        return mail.row.kind == .ending or mail.row.kind == .input;
    }

    pub fn message(mail: *const Envelope) ?*const Ending {
        const payload = if (mail.ending) |*value| value else return null;
        return if (payload.wakes) payload else null;
    }

    pub fn target(mail: *const Envelope) []const u8 {
        return mail.row.target_ref.slice();
    }

    pub fn digest(mail: *const Envelope) [32]u8 {
        var bytes: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(if (mail.row.kind == .stop) "" else mail.key.slice(), &bytes, .{});
        return bytes;
    }
};

pub const Discovery = struct {
    store: ?identity.Row = null,
    deferred: ?after_deferred.Args = null,

    pub fn skipPairOnce(self: *Discovery, mail: *const Envelope) void {
        self.deferred = .{ .target = mail.row.target_ref, .sender = mail.row.sender_ref };
    }

    pub fn next(self: *Discovery, a: anytype) !?Envelope {
        var loaded: identity.Row = undefined;
        if (self.store == null) a.read(identity, .{}, &loaded);
        var found: pending.Result = null;
        var wrap: pending.Result = null;
        if (self.deferred) |pair| {
            a.read(after_deferred, pair, &found);
            a.read(first_pair, .{}, &wrap);
        } else a.read(pending, .{}, &found);
        try a.run();
        self.deferred = null;
        if (self.store == null) self.store = loaded;
        const row = found orelse wrap orelse return null;
        const id = self.store.?.store_id.slice();
        return .{ .row = row, .key = try deliveryKey(&row, id, ""), .local_key = try deliveryKey(&row, id, local_prefix) };
    }
};

pub const Evidence = struct {
    present: bool,
    applied: bool,

    pub fn canApply(self: @This(), mail: *const Envelope) bool {
        return self.present and !self.applied and (!mail.needsPayload() or mail.ending != null);
    }
};

const live_target = "EXISTS(SELECT 1 FROM session s JOIN session_state h ON h.session_ref=s.session_ref WHERE s.session_ref=?1 AND s.created_seq=?2)";
const local_effect = "EXISTS(SELECT 1 FROM command WHERE command_key=?3)";
const stop_evidence = rsql.Read(.{
    .sql = "SELECT " ++ live_target ++ " AS present," ++ local_effect ++ " AS applied",
    .Args = struct { target: Ref, target_seq: u64, local_key: []const u8 },
    .Row = Evidence,
    .cardinality = .one,
});

const ending_evidence = rsql.Read(.{
    .sql = "SELECT " ++ live_target ++ " AS present," ++
        "(" ++ local_effect ++ " OR EXISTS(SELECT 1 FROM session_inbox @index(session_inbox_source) WHERE target_ref=?1 AND kind='ending' AND source_id=?4 AND position IS NOT NULL AND message_delivered=1)) AS applied",
    .Args = struct { target: Ref, target_seq: u64, local_key: []const u8, cause: u64 },
    .Row = Evidence,
    .cardinality = .one,
});

const edge_key = "session_child.sender_ref=r.session AND session_child.sender_seq=r.parent_seq " ++
    "AND session_child.child_ref=r.child AND session_child.child_seq=r.child_seq AND session_child.retired=0";

const owed_evidence = rsql.Read(.{
    .sql = "SELECT h.session_ref IS NOT NULL AND session_child.child_ref IS NOT NULL AS present," ++
        "coalesce(session_child.last_mail_id,0)>=r.id AS applied FROM @rows(?1) r " ++
        "LEFT JOIN session s ON s.session_ref=r.session AND s.created_seq=r.parent_seq " ++
        "LEFT JOIN session_state h ON h.session_ref=s.session_ref LEFT JOIN session_child ON " ++ edge_key,
    .Args = rsql.RowListOf(struct { session: Id, parent_seq: u64, child: Ref, child_seq: u64, id: u64, since: ?u64 }, 1),
    .Row = Evidence,
    .cardinality = .one,
});

const replace_owed = rsql.Write(.{
    .sql = "UPDATE session_child SET since=r.since,last_mail_id=r.id FROM @rows(?1) r WHERE " ++ edge_key ++
        " AND (last_mail_id IS NULL OR last_mail_id<r.id)",
    .Args = owed_evidence.Args,
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

pub const Owed = struct {
    changes: owed_evidence.Args.Buffer = .{},

    pub fn check(owed: *Owed, r: anytype, row: *const pending.Row, found: *Evidence) void {
        owed.changes.add(.{
            .session = row.target_ref.bytes,
            .parent_seq = row.target_seq,
            .child = row.sender_ref,
            .child_seq = row.sender_seq,
            .id = row.outbox_id.get(),
            .since = rsql.Positive.optional(row.since),
        });
        r.read(owed_evidence, owed.changes.args(), found);
    }

    pub fn apply(owed: *Owed, r: anytype, row: *const pending.Row) !void {
        r.writeCount(replace_owed, owed.changes.args(), owed.changes.count);
        try r.reconcileEdges(&.{row.target_ref.bytes});
    }
};

pub const Retirement = struct {
    pub const Edge = struct { session: Id, parent_seq: u64, child: Ref, child_seq: u64 };
    const live = rsql.Read(.{
        .sql = "SELECT DISTINCT s.session_ref,r.parent_seq,r.child,r.child_seq FROM @rows(?1) r " ++
            "JOIN session s ON s.session_ref=r.session AND s.created_seq=r.parent_seq " ++
            "JOIN session_state h ON h.session_ref=s.session_ref JOIN session_child ON " ++ edge_key,
        .Args = rsql.RowList(Edge),
        .Row = struct { session_ref: Ref, parent_seq: u64, child: Ref, child_seq: u64 },
        .cardinality = .each,
    });
    const clear = rsql.Write(.{
        .sql = "UPDATE session_child SET retired=1,since=NULL FROM @rows(?1) r WHERE " ++ edge_key,
        .Args = live.Args,
        .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
    });

    keys: live.Args.Buffer = .{},
    matches: live.Args.Buffer = .{},
    owners: [live.Args.max]Id = undefined,

    pub fn check(self: *Retirement, r: anytype, edges: []const Edge) void {
        for (edges) |edge| self.keys.add(edge);
        r.readEach(live, self.keys.args(), self.keys.count, self);
    }

    pub fn visit(self: *Retirement, row: *const live.Row) bool {
        self.owners[self.matches.count] = row.session_ref.bytes;
        self.matches.add(.{ .session = row.session_ref.bytes, .parent_seq = row.parent_seq, .child = row.child, .child_seq = row.child_seq });
        return true;
    }

    pub fn apply(self: *Retirement, r: anytype) !void {
        if (self.matches.count == 0) return;
        r.writeCount(clear, self.matches.args(), self.matches.count);
        try r.reconcileEdges(self.owners[0..self.matches.count]);
    }
};

pub fn checkTarget(r: anytype, mail: *const Envelope, found: *Evidence) void {
    const row = &mail.row;
    if (row.kind == .stop) {
        r.read(stop_evidence, .{ .target = row.target_ref, .target_seq = row.target_seq, .local_key = mail.local_key.slice() }, found);
    } else {
        r.read(ending_evidence, .{ .target = row.target_ref, .target_seq = row.target_seq, .local_key = mail.local_key.slice(), .cause = row.cause_position.get() }, found);
    }
}

const answer = rsql.Write(.{
    .sql = "UPDATE session_outbox SET answer=?6 WHERE sender_ref=?1 AND sender_seq=?2 AND target_ref=?3 AND target_seq=?4 AND outbox_id=?5 AND answer IS NULL",
    .Args = struct { sender: Ref, sender_seq: u64, target: Ref, target_seq: u64, id: u64, accepted: bool },
    .expect = .{ .at_most = 1 },
});

const retire = rsql.Write(.{
    .sql = "UPDATE session_child SET retired=1 WHERE sender_ref=?1 AND sender_seq=?2 AND child_ref=?3 AND child_seq=?4 AND retired=0",
    .Args = struct { sender: Ref, sender_seq: u64, child: Ref, child_seq: u64 },
    .expect = .{ .at_most = 1 },
});

pub fn record(r: anytype, mail: *const Envelope, accepted: bool, present: bool) void {
    const row = &mail.row;
    r.write(answer, .{ .sender = row.sender_ref, .sender_seq = row.sender_seq, .target = row.target_ref, .target_seq = row.target_seq, .id = row.outbox_id.get(), .accepted = accepted });
    if (!present and row.kind == .stop) retireChild(r, row);
}

fn retireChild(r: anytype, row: *const pending.Row) void {
    r.write(retire, .{ .sender = row.sender_ref, .sender_seq = row.sender_seq, .child = row.target_ref, .child_seq = row.target_seq });
}
