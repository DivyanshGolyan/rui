const std = @import("std");
const Bounded = @import("../../bounded.zig").Bounded;
const session_id = @import("../../session_id.zig");
const idempotency_key = @import("../../idempotency_key.zig");
const rsql = @import("../rsql.zig");
const Id = @import("../../change_ring.zig").Id;
const Ref = Bounded(session_id.bytes);

const attach = rsql.Write(.{
    .sql = "INSERT INTO session_child(sender_ref,sender_seq,child_ref,child_seq) SELECT session_ref,birth_id,?2,?3 FROM session WHERE session_ref=?1",
    .Args = struct { parent: []const u8, child: []const u8, birth_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const active_children = " FROM session_child c WHERE c.retired=0 AND c.sender_ref=";

const insert_action_mail = rsql.Write(.{
    .sql = "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind) " ++
        "VALUES(?1,?2,?3,?4,?5,?1,?2,?6,?7)",
    .Args = struct { sender: Ref, sender_seq: u64, target: Ref, target_seq: u64, id: u64, action: u64, kind: Kind },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub fn queueMessage(r: anytype, address: Address, action: u64) void {
    r.write(insert_action_mail, .{ .sender = address.sender, .sender_seq = address.sender_seq, .target = address.target, .target_seq = address.target_seq, .id = address.id, .action = action, .kind = .message });
}

const StopCause = @import("../mail_value.zig").StopCause;

const fan_out = rsql.Write(.{
    .sql = "INSERT INTO session_mail(sender_ref,sender_birth,target_ref,target_birth,outbox_id,kind,inline_value) " ++
        "SELECT sender_ref,sender_seq,child_ref,child_seq,?3-1+row_number() OVER (ORDER BY child_ref,child_seq),'stop',?4" ++ active_children ++ "?1 AND c.sender_seq=?2",
    .Args = struct { sender: []const u8, birth: u64, first: u64, frame: StopCause.Frame },
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

const send = rsql.Write(.{
    .sql = "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind) " ++
        "SELECT sender_ref,sender_seq,child_ref,child_seq,?6-1+row_number() OVER (ORDER BY child_ref,child_seq),?3,?4,?5,'stop'" ++ active_children ++ "?1 AND c.sender_seq=?2",
    .Args = struct { sender: []const u8, sender_seq: u64, origin: []const u8, origin_seq: u64, cause: u64, first: u64 },
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

pub fn propagate(a: anytype, sender: *const [session_id.bytes]u8, seq: u64, position: u64, count: u64, incoming: ?*const Envelope, relay: ?StopCause) !void {
    if (count == 0) return;
    if (a.usesSessionMail()) {
        const cause = relay orelse StopCause{ .origin = .{ .ref = sender.*, .id = seq }, .position = position };
        if (!cause.fan_out) return;
        a.writeCount(fan_out, .{ .sender = sender, .birth = seq, .first = try takeIds(a, count), .frame = try cause.encode() }, count);
        return;
    }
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

pub const Kind = enum { stop, ending, event, input, owed, message, create, approval };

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
            .birth = owner.birth_id,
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

const publish_parent = rsql.Write(.{
    .loop_debt = true,
    .sql = "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind) " ++
        "SELECT s.session_ref,s.birth_id,s.parent_ref,coalesce(s.parent_seq,0),?6,?2,coalesce(?3,s.birth_id),?4,?5 " ++
        "FROM session s WHERE s.session_ref=?1 AND s.parent_ref IS NOT NULL",
    .Args = struct { sender: []const u8, origin: []const u8, origin_seq: ?u64, cause: u64, kind: Kind, id: u64 },
    .expect = .{ .at_most = 1 },
});

const Origin = struct { ref: []const u8, seq: u64 };

pub fn publish(a: anytype, sender: []const u8, turn_id: u64, relay: ?*const Envelope) !void {
    try publishParent(a, sender, turn_id, if (relay) |mail| mail.origin() else null, if (relay == null) .ending else .event);
}

pub fn publishApproval(a: anytype, sender: []const u8, action_id: u64, origin_ref: []const u8, origin_seq: ?u64) !void {
    try publishParent(a, sender, action_id, if (origin_seq) |seq| .{ .ref = origin_ref, .seq = seq } else null, .approval);
}

fn publishParent(a: anytype, sender: []const u8, cause: u64, origin: ?Origin, kind: Kind) !void {
    a.write(publish_parent, .{
        .sender = sender,
        .origin = if (origin) |owner| owner.ref else sender,
        .origin_seq = if (origin) |owner| owner.seq else null,
        .cause = cause,
        .kind = kind,
        .id = try a.identity(.outbox_id),
    });
}

test "child ending publication takes a Store mail id and names the Turn as cause" {
    const Recorder = struct {
        row: publish_parent.Args = undefined,
        pub fn write(self: *@This(), comptime S: type, args: S.Args) void {
            self.row = args;
        }
        pub fn identity(_: *@This(), comptime _: anytype) !u64 {
            return 7;
        }
    };
    var recorded: Recorder = .{};
    try publish(&recorded, "abc123", 42, null);
    try std.testing.expectEqualStrings("abc123", recorded.row.sender);
    try std.testing.expectEqualStrings(recorded.row.sender, recorded.row.origin);
    try std.testing.expectEqual(42, recorded.row.cause);
    try std.testing.expectEqual(7, recorded.row.id);
    try std.testing.expectEqual(.ending, recorded.row.kind);
}

const store_id_length = 2 * @import("../schema.zig").store_id_bytes;
const key_format = idempotency_key.reserved_prefix ++ "{s}{s}/{s}/{s}/{d}/{s}/{d}/{d}";
const local_prefix = "do/";

fn largestRow(kind: Kind) pending.Row {
    const ref: Ref = .{ .bytes = @splat('x'), .len = session_id.bytes };
    const max = std.math.maxInt(u64);
    return .{
        .sender_ref = ref,
        .sender_seq = max,
        .target_ref = ref,
        .target_seq = max,
        .outbox_id = .of(1),
        .origin_ref = ref,
        .origin_seq = max,
        .cause_position = @fromBackingInt(max),
        .kind = kind,
        .since = null,
    };
}

comptime {
    @setEvalBranchQuota(100_000);
    const store: [store_id_length]u8 = @splat('f');
    for (std.enums.values(Kind)) |kind| {
        _ = Envelope.fromRow(largestRow(kind), &store) catch @compileError("delivery key too long for " ++ @tagName(kind));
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

pub const Address = struct {
    sender: Ref,
    sender_seq: u64,
    target: Ref,
    target_seq: u64,
    id: u64,
};

const address_sql = "sender_ref=?1 AND sender_seq=?2 AND target_ref=?3 AND target_seq=?4 AND outbox_id=?5";
const at_address = rsql.Read(.{
    .sql = mail_columns ++ "WHERE " ++ address_sql ++ " AND answer IS NULL",
    .Args = Address,
    .Row = pending.Row,
    .cardinality = .optional,
});
const preceding = "AND target_ref=?1 AND sender_ref=?2 AND outbox_id<?3 ";
const older_on_pair = rsql.Read(.{
    .sql = pending_pairs ++ preceding ++ "ORDER BY outbox_id LIMIT 1",
    .Args = struct { target: Ref, sender: Ref, before: u64 },
    .Row = pending.Row,
    .cardinality = .optional,
});

const earlier_create = rsql.Read(.{
    .sql = "SELECT EXISTS(SELECT 1 FROM session_outbox @index(session_outbox_target) WHERE answer IS NULL " ++ preceding ++ "AND kind='create') AS blocked",
    .Args = older_on_pair.Args,
    .Row = struct { blocked: bool },
    .cardinality = .one,
});

fn checkStopOrder(r: anytype, mail: *const Envelope, result: *earlier_create.Row) void {
    const row = &mail.row;
    r.read(earlier_create, .{ .target = row.target_ref, .sender = row.sender_ref, .before = row.outbox_id.get() }, result);
}

pub const Receipt = enum { applied, replayed, deferred, gone, conflict, infrastructure_failure };

const Key = Bounded(idempotency_key.max_bytes);

fn agentMessageKey(buffer: *[idempotency_key.max_bytes]u8, action_id: u64) []const u8 {
    return std.fmt.bufPrint(buffer, "rui.core/message_agent/{d}", .{action_id}) catch unreachable;
}

fn deliveryKey(row: *const pending.Row, store_id: []const u8, prefix: []const u8) !Key {
    var buffer: [idempotency_key.max_bytes]u8 = undefined;
    const tag = if (row.kind == .approval) "ask" else @tagName(row.kind);
    return Key.from(try std.fmt.bufPrint(&buffer, key_format, .{
        prefix,                 tag,            store_id,                                                                 row.target_ref.slice(), row.target_seq,
        row.origin_ref.slice(), row.origin_seq, if (row.kind == .owed) row.outbox_id.get() else row.cause_position.get(),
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
    arguments: ?@import("content.zig").StoredContent = null,
    row: pending.Row,
    key: Key,
    local_key: Key,

    pub fn fromRow(row: pending.Row, store_id: []const u8) !Envelope {
        var buffer: [idempotency_key.max_bytes]u8 = undefined;
        return .{
            .row = row,
            .key = try deliveryKey(&row, store_id, ""),
            .local_key = switch (row.kind) {
                .stop, .ending, .event, .input, .owed, .create, .approval => try deliveryKey(&row, store_id, local_prefix),
                .message => try Key.from(agentMessageKey(&buffer, row.cause_position.get())),
            },
        };
    }

    fn origin(mail: *const Envelope) Origin {
        return .{ .ref = mail.row.origin_ref.slice(), .seq = mail.row.origin_seq };
    }

    pub fn address(mail: *const Envelope) Address {
        const row = &mail.row;
        return .{ .sender = row.sender_ref, .sender_seq = row.sender_seq, .target = row.target_ref, .target_seq = row.target_seq, .id = row.outbox_id.get() };
    }

    pub fn needsEnding(mail: *const Envelope) bool {
        return switch (mail.row.kind) {
            .ending, .input => true,
            .stop, .event, .owed, .message, .create, .approval => false,
        };
    }

    pub fn wakingEnding(mail: *const Envelope) ?*const Ending {
        const payload = if (mail.ending) |*value| value else return null;
        return if (payload.wakes) payload else null;
    }

    pub fn target(mail: *const Envelope) []const u8 {
        return mail.row.target_ref.slice();
    }
};

pub const Discovery = struct {
    store: ?identity.Row = null,
    deferred: ?after_deferred.Args = null,

    pub fn skipPairOnce(self: *Discovery, mail: *const Envelope) void {
        self.deferred = .{ .target = mail.row.target_ref, .sender = mail.row.sender_ref };
    }

    pub fn deferStop(self: *Discovery, a: anytype, mail: *const Envelope) !bool {
        var order: earlier_create.Row = undefined;
        checkStopOrder(a, mail, &order);
        try a.run();
        if (order.blocked) self.skipPairOnce(mail);
        return order.blocked;
    }

    pub fn nextOnPair(self: *Discovery, a: anytype, address: Address) !?Envelope {
        var requested: pending.Result = null;
        var older: pending.Result = null;
        a.read(at_address, address, &requested);
        a.read(older_on_pair, .{ .target = address.target, .sender = address.sender, .before = address.id }, &older);
        const id = try self.run(a);
        const row = requested orelse return null;
        return try Envelope.fromRow(older orelse row, id);
    }

    pub fn next(self: *Discovery, a: anytype) !?Envelope {
        var found: pending.Result = null;
        var wrap: pending.Result = null;
        if (self.deferred) |pair| {
            a.read(after_deferred, pair, &found);
            a.read(first_pair, .{}, &wrap);
        } else a.read(pending, .{}, &found);
        const id = try self.run(a);
        self.deferred = null;
        return try Envelope.fromRow(found orelse wrap orelse return null, id);
    }

    fn run(self: *Discovery, a: anytype) ![]const u8 {
        var loaded: identity.Row = undefined;
        if (self.store == null) a.read(identity, .{}, &loaded);
        try a.run();
        if (self.store == null) self.store = loaded;
        return self.store.?.store_id.slice();
    }
};

pub fn Target(comptime carries_owed: bool) type {
    return struct {
        found: Evidence = undefined,
        owed: if (carries_owed) Owed else void = if (carries_owed) .{} else {},

        const Self = @This();

        pub fn read(target: *Self, r: anytype, mail: *const Envelope) void {
            if (mail.row.kind == .owed) {
                if (!carries_owed) unreachable;
                return target.owed.check(r, &mail.row, &target.found);
            }
            checkTarget(r, mail, &target.found);
        }

        pub fn present(target: *const Self) bool {
            return target.found.present;
        }

        pub fn applied(target: *const Self) bool {
            return target.found.applied;
        }

        pub fn canApply(target: *const Self, mail: *const Envelope) bool {
            return target.found.present and !target.found.applied and (!mail.needsEnding() or mail.ending != null);
        }

        pub fn applyOwed(target: *Self, r: anytype, row: *const pending.Row) !void {
            if (!carries_owed) unreachable;
            try target.owed.apply(r, row);
        }
    };
}

const Evidence = struct {
    present: bool,
    applied: bool,
};

const live_target = "EXISTS(SELECT 1 FROM session s JOIN session_state h ON h.session_ref=s.session_ref WHERE s.session_ref=?1 AND s.birth_id=?2)";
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

pub const edge_key = "session_child.sender_ref=r.session AND session_child.sender_seq=r.parent_seq " ++
    "AND session_child.child_ref=r.child AND session_child.child_seq=r.child_seq AND session_child.retired=0";

const owed_evidence = rsql.Read(.{
    .sql = "SELECT h.session_ref IS NOT NULL AND session_child.child_ref IS NOT NULL AS present," ++
        "coalesce(session_child.last_mail_id,0)>=r.id AS applied FROM @rows(?1) r " ++
        "LEFT JOIN session s ON s.session_ref=r.session AND s.birth_id=r.parent_seq " ++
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

const Owed = struct {
    changes: owed_evidence.Args.Buffer = .{},

    fn check(owed: *Owed, r: anytype, row: *const pending.Row, found: *Evidence) void {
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

    fn apply(owed: *Owed, r: anytype, row: *const pending.Row) !void {
        r.writeCount(replace_owed, owed.changes.args(), owed.changes.count);
        try r.reconcileEdges(&.{row.target_ref.bytes});
    }
};

pub const Children = struct {
    pub fn register(a: anytype, parent: *const [session_id.bytes]u8, child: *const [session_id.bytes]u8, birth_id: u64) void {
        a.write(attach, .{ .parent = parent, .child = child, .birth_id = birth_id });
    }

    pub fn countSql(comptime parent: []const u8, comptime birth: []const u8) []const u8 {
        return "(SELECT count(*)" ++ active_children ++ parent ++ " AND c.sender_seq=" ++ birth ++ ")";
    }

    pub const Edge = struct { session: Id, parent_seq: u64, child: Ref, child_seq: u64 };
    const live_sql = "SELECT DISTINCT s.session_ref,r.parent_seq,r.child,r.child_seq FROM @rows(?1) r " ++
        "JOIN session s ON s.session_ref=r.session AND s.birth_id=r.parent_seq " ++
        "JOIN session_state h ON h.session_ref=s.session_ref JOIN session_child ON " ++ edge_key;
    const live = rsql.Read(.{
        .sql = live_sql,
        .Args = rsql.RowList(Edge),
        .Row = struct { session_ref: Ref, parent_seq: u64, child: Ref, child_seq: u64 },
        .cardinality = .each,
    });
    const eligible = rsql.Read(.{
        .sql = live_sql ++ " WHERE NOT EXISTS(SELECT 1 FROM session_outbox o @index(session_outbox_target) " ++
            "WHERE o.target_ref=r.child AND o.sender_ref=r.session AND o.target_seq=r.child_seq " ++
            "AND o.sender_seq=r.parent_seq AND o.kind='create' AND o.answer IS NULL)",
        .Args = live.Args,
        .Row = live.Row,
        .cardinality = .each,
    });
    const clear = rsql.Write(.{
        .sql = "UPDATE session_child SET retired=1,since=NULL FROM @rows(?1) r WHERE " ++ edge_key,
        .Args = live.Args,
        .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
    });

    order: earlier_create.Row = undefined,
    keys: live.Args.Buffer = .{},
    matches: live.Args.Buffer = .{},
    owners: [live.Args.max]Id = undefined,

    pub fn check(self: *Children, r: anytype, edges: []const Edge) void {
        for (edges) |key| self.keys.add(key);
        r.readEach(eligible, self.keys.args(), self.keys.count, self);
    }

    pub fn checkCreate(self: *Children, r: anytype, mail: *const Envelope) void {
        std.debug.assert(mail.row.kind == .create);
        self.checkBirth(r, edge(mail));
    }

    pub fn checkBirth(self: *Children, r: anytype, key: Edge) void {
        self.keys.add(key);
        r.readEach(live, self.keys.args(), self.keys.count, self);
    }

    pub fn checkStop(r: anytype, mail: *const Envelope, present: bool) !*Children {
        r.resetDeclarations();
        const children = try r.declarationArena().create(Children);
        children.* = .{};
        checkStopOrder(r, mail, &children.order);
        if (!present) children.check(r, &.{edge(mail)});
        return children;
    }

    fn edge(mail: *const Envelope) Edge {
        const row = &mail.row;
        return .{ .session = row.sender_ref.bytes, .parent_seq = row.sender_seq, .child = row.target_ref, .child_seq = row.target_seq };
    }

    pub fn visit(self: *Children, row: *const live.Row) bool {
        self.owners[self.matches.count] = row.session_ref.bytes;
        self.matches.add(.{ .session = row.session_ref.bytes, .parent_seq = row.parent_seq, .child = row.child, .child_seq = row.child_seq });
        return true;
    }

    pub fn apply(self: *Children, r: anytype) !void {
        if (self.matches.count == 0) return;
        r.writeCount(clear, self.matches.args(), self.matches.count);
        try r.reconcileEdges(self.owners[0..self.matches.count]);
    }
};

fn checkTarget(r: anytype, mail: *const Envelope, found: *Evidence) void {
    const row = &mail.row;
    switch (row.kind) {
        .stop => r.read(stop_evidence, .{ .target = row.target_ref, .target_seq = row.target_seq, .local_key = mail.local_key.slice() }, found),
        .ending, .input, .event => r.read(ending_evidence, .{ .target = row.target_ref, .target_seq = row.target_seq, .local_key = mail.local_key.slice(), .cause = row.cause_position.get() }, found),
        .owed, .message, .create, .approval => unreachable,
    }
}

pub const pending_completion = rsql.Read(.{
    .sql = "SELECT kind,origin_ref,origin_seq,cause_position,EXISTS(SELECT 1 FROM session WHERE session_ref=?1 AND birth_id=?2) AS live " ++
        "FROM session_outbox WHERE " ++ address_sql ++ " AND answer IS NULL",
    .Args = Address,
    .Row = struct { kind: Kind, origin_ref: Ref, origin_seq: u64, cause_position: rsql.Positive, live: bool },
    .cardinality = .optional,
});

pub const answered_create = rsql.Read(.{
    .sql = "SELECT answer,reply_code,cause_position FROM session_outbox WHERE " ++ address_sql ++
        " AND kind='create' AND origin_ref=?1 AND origin_seq=?2 AND answer IS NOT NULL " ++
        "AND EXISTS(SELECT 1 FROM session s JOIN session_state h ON h.session_ref=s.session_ref WHERE s.session_ref=?1 AND s.birth_id=?2)",
    .Args = Address,
    .Row = struct { answer: bool, reply_code: ?Bounded(32), cause_position: rsql.Positive },
    .cardinality = .optional,
});

const answer_request = rsql.Write(.{
    .sql = "UPDATE session_outbox SET answer=?6,reply_code=?7 WHERE " ++ address_sql ++ " AND answer IS NULL",
    .Args = struct { sender: Ref, sender_seq: u64, target: Ref, target_seq: u64, id: u64, accepted: bool, code: []const u8 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.DeliveryAlreadyAnswered } },
});

const answer = rsql.Write(.{
    .sql = "UPDATE session_outbox SET answer=?6 WHERE " ++ address_sql ++ " AND answer IS NULL",
    .Args = struct { sender: Ref, sender_seq: u64, target: Ref, target_seq: u64, id: u64, accepted: bool },
    .expect = .{ .at_most = 1 },
});

pub fn record(r: anytype, mail: *const Envelope, accepted: bool, present: bool, code: ?[]const u8) !void {
    const row = &mail.row;
    if (row.kind == .message or row.kind == .create) {
        const text = code orelse return error.CorruptStore;
        if (text.len == 0) return error.CorruptStore;
        if (row.kind == .create and (accepted != present or
            !std.mem.eql(u8, text, if (accepted) "created" else "aborted"))) return error.CorruptStore;
        return r.write(answer_request, .{ .sender = row.sender_ref, .sender_seq = row.sender_seq, .target = row.target_ref, .target_seq = row.target_seq, .id = row.outbox_id.get(), .accepted = accepted, .code = text });
    }
    r.write(answer, .{ .sender = row.sender_ref, .sender_seq = row.sender_seq, .target = row.target_ref, .target_seq = row.target_seq, .id = row.outbox_id.get(), .accepted = accepted });
}

test "outbox keys fit every kind and preserve existing command identities" {
    const store = "0123456789abcdef0123456789abcdef";
    const kinds = std.enums.values(Kind);
    for (kinds, 0..) |kind, index| {
        var row = largestRow(kind);
        const full = try Envelope.fromRow(row, store);
        try std.testing.expect(full.key.len <= 128 and full.local_key.len <= 128);
        if (kind == .approval) {
            try std.testing.expectEqual(125, full.local_key.len);
            try std.testing.expect(std.mem.startsWith(u8, full.key.slice(), "rui.core/ask/"));
            try std.testing.expect(std.mem.startsWith(u8, full.local_key.slice(), "rui.core/do/ask/"));
        }
        if (kind == .message) {
            try std.testing.expectEqual(126, full.key.len);
            try std.testing.expectEqualStrings("rui.core/message_agent/18446744073709551615", full.local_key.slice());
        }
        for (kinds[0..index]) |other| {
            const prior = try Envelope.fromRow(largestRow(other), store);
            try std.testing.expect(!prior.key.eql(full.key.slice()));
            try std.testing.expect(!prior.local_key.eql(full.local_key.slice()));
        }
        row.target_seq -= 1;
        try std.testing.expect(!(try Envelope.fromRow(row, store)).key.eql(full.key.slice()));
        row = largestRow(kind);
        row.origin_seq -= 1;
        try std.testing.expect(!(try Envelope.fromRow(row, store)).key.eql(full.key.slice()));
        row = largestRow(kind);
        if (kind == .owed) row.outbox_id = .of(42) else row.cause_position = .of(42);
        const changed = try Envelope.fromRow(row, store);
        try std.testing.expect(!changed.key.eql(full.key.slice()));
        try std.testing.expect(!changed.local_key.eql(full.local_key.slice()));
    }
    var row = largestRow(.stop);
    row.target_ref = try .from("parent");
    row.target_seq = 2;
    row.origin_ref = try .from("child1");
    row.origin_seq = 3;
    row.cause_position = .of(42);
    const stop = try Envelope.fromRow(row, store);
    try std.testing.expectEqualStrings("rui.core/stop/" ++ store ++ "/parent/2/child1/3/42", stop.key.slice());
    try std.testing.expectEqualStrings("rui.core/do/stop/" ++ store ++ "/parent/2/child1/3/42", stop.local_key.slice());
}
