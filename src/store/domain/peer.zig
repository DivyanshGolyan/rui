const std = @import("std");
const Bounded = @import("../../bounded.zig").Bounded;
const session_id = @import("../../session_id.zig");
const idempotency_key = @import("../../idempotency_key.zig");
const rsql = @import("../rsql.zig");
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
        "SELECT sender_ref,sender_seq,child_ref,child_seq,?3,?4,?5,?6,'stop'" ++ active_children ++ "?1 AND c.sender_seq=?2",
    .Args = struct { sender: []const u8, sender_seq: u64, position: u64, origin: []const u8, origin_seq: u64, cause: u64 },
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

pub fn propagate(a: anytype, sender: *const [session_id.bytes]u8, seq: u64, position: u64, count: u64, incoming: ?*const Envelope) void {
    if (count == 0) return;
    a.writeCount(send, .{
        .sender = sender,
        .sender_seq = seq,
        .position = position,
        .origin = if (incoming) |mail| mail.row.origin_ref.slice() else sender,
        .origin_seq = if (incoming) |mail| mail.row.origin_seq else seq,
        .cause = if (incoming) |mail| mail.row.cause_position.get() else position,
    }, count);
}

const Kind = enum { stop };
const store_id_length = 2 * @import("../schema.zig").store_id_bytes;
const key_format = idempotency_key.reserved_prefix ++ "{s}{s}/{s}/{s}/{d}/{s}/{d}/{d}";
const local_prefix = "do/";

comptime {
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

const pending = rsql.Read(.{
    .sql = "SELECT sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind " ++
        "FROM session_outbox @index(session_outbox_pending) " ++
        "WHERE answer IS NULL ORDER BY outbox_id,sender_ref,sender_seq,target_ref,target_seq LIMIT 1",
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
    },
    .cardinality = .optional,
});

pub const Receipt = enum { applied, replayed, gone, conflict, infrastructure_failure };

const Key = Bounded(idempotency_key.max_bytes);

fn deliveryKey(row: *const pending.Row, store_id: []const u8, prefix: []const u8) !Key {
    var buffer: [idempotency_key.max_bytes]u8 = undefined;
    return Key.from(try std.fmt.bufPrint(&buffer, key_format, .{
        prefix,                 @tagName(row.kind), store_id,                 row.target_ref.slice(), row.target_seq,
        row.origin_ref.slice(), row.origin_seq,     row.cause_position.get(),
    }));
}

pub const Envelope = struct {
    row: pending.Row,
    key: Key,
    local_key: Key,

    pub fn target(mail: *const Envelope) []const u8 {
        return mail.row.target_ref.slice();
    }

    pub fn digest(_: *const Envelope) [32]u8 {
        var bytes: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash("", &bytes, .{});
        return bytes;
    }
};

pub const Discovery = struct {
    store: ?identity.Row = null,

    pub fn next(self: *Discovery, a: anytype) !?Envelope {
        var loaded: identity.Row = undefined;
        if (self.store == null) a.read(identity, .{}, &loaded);
        var found: pending.Result = null;
        a.read(pending, .{}, &found);
        try a.run();
        if (self.store == null) self.store = loaded;
        const row = found orelse return null;
        const id = self.store.?.store_id.slice();
        return .{ .row = row, .key = try deliveryKey(&row, id, ""), .local_key = try deliveryKey(&row, id, local_prefix) };
    }
};

const evidence = rsql.Read(.{
    .sql = "SELECT EXISTS(SELECT 1 FROM session s JOIN session_state h ON h.session_ref=s.session_ref WHERE s.session_ref=?1 AND s.created_seq=?2) AS present," ++
        "EXISTS(SELECT 1 FROM command WHERE command_key=?3) AS applied",
    .Args = struct { target: Ref, target_seq: u64, local_key: []const u8 },
    .Row = struct {
        present: bool,
        applied: bool,

        pub fn canApply(self: @This()) bool {
            return self.present and !self.applied;
        }
    },
    .cardinality = .one,
});

pub const Evidence = evidence.Row;

pub fn checkTarget(r: anytype, mail: *const Envelope, found: *Evidence) void {
    r.read(evidence, .{ .target = mail.row.target_ref, .target_seq = mail.row.target_seq, .local_key = mail.local_key.slice() }, found);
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
    if (!present) r.write(retire, .{ .sender = row.sender_ref, .sender_seq = row.sender_seq, .child = row.target_ref, .child_seq = row.target_seq });
}
