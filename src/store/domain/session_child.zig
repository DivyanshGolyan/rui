const Bounded = @import("../../bounded.zig").Bounded;
const session_id = @import("../../session_id.zig");
const rsql = @import("../rsql.zig");
const Id = @import("../../change_ring.zig").Id;
const Ref = Bounded(session_id.bytes);

const attach = rsql.Write(.{
    .sql = "INSERT INTO session_child(sender_ref,sender_birth,child_ref,child_birth) SELECT session_ref,birth_id,?2,?3 FROM session WHERE session_ref=?1",
    .Args = struct { parent: []const u8, child: []const u8, birth_id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

const active_children = " FROM session_child c WHERE c.retired=0 AND c.sender_ref=";

const StopCause = @import("../mail_value.zig").StopCause;

const fan_out = rsql.Write(.{
    .sql = "INSERT INTO session_mail(sender_ref,sender_birth,target_ref,target_birth,outbox_id,kind,inline_value) " ++
        "SELECT sender_ref,sender_birth,child_ref,child_birth,?3-1+row_number() OVER (ORDER BY child_ref,child_birth),'stop',?4" ++ active_children ++ "?1 AND c.sender_birth=?2",
    .Args = struct { sender: []const u8, birth: u64, first: u64, frame: StopCause.Frame },
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

pub fn propagate(a: anytype, sender: *const [session_id.bytes]u8, seq: u64, position: u64, count: u64, relay: ?StopCause) !void {
    if (count == 0) return;
    const cause = relay orelse StopCause{ .origin = .{ .ref = sender.*, .id = seq }, .position = position };
    if (!cause.fan_out) return;
    a.writeCount(fan_out, .{ .sender = sender, .birth = seq, .first = try takeIds(a, count), .frame = try cause.encode() }, count);
}

fn takeIds(a: anytype, count: u64) !u64 {
    const first = try a.identity(.outbox_id);
    for (1..count) |offset| if (try a.identity(.outbox_id) != first + offset) return error.CorruptStore;
    return first;
}

pub const edge_key = "session_child.sender_ref=r.session AND session_child.sender_birth=r.parent_birth " ++
    "AND session_child.child_ref=r.child AND session_child.child_birth=r.child_birth AND session_child.retired=0";

pub const Children = struct {
    pub fn register(a: anytype, parent: *const [session_id.bytes]u8, child: *const [session_id.bytes]u8, birth_id: u64) void {
        a.write(attach, .{ .parent = parent, .child = child, .birth_id = birth_id });
    }

    pub fn countSql(comptime parent: []const u8, comptime birth: []const u8) []const u8 {
        return "(SELECT count(*)" ++ active_children ++ parent ++ " AND c.sender_birth=" ++ birth ++ ")";
    }

    pub const Edge = struct { session: Id, parent_birth: u64, child: Ref, child_birth: u64 };
    const live_sql = "SELECT DISTINCT s.session_ref,r.parent_birth,r.child,r.child_birth FROM @rows(?1) r " ++
        "JOIN session s ON s.session_ref=r.session AND s.birth_id=r.parent_birth " ++
        "JOIN session_state h ON h.session_ref=s.session_ref JOIN session_child ON " ++ edge_key;
    const live = rsql.Read(.{
        .sql = live_sql,
        .Args = rsql.RowList(Edge),
        .Row = struct { session_ref: Ref, parent_birth: u64, child: Ref, child_birth: u64 },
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

    pub fn checkBirth(self: *Children, r: anytype, key: Edge) void {
        self.keys.add(key);
        r.readEach(live, self.keys.args(), self.keys.count, self);
    }

    pub fn visit(self: *Children, row: *const live.Row) bool {
        self.owners[self.matches.count] = row.session_ref.bytes;
        self.matches.add(.{ .session = row.session_ref.bytes, .parent_birth = row.parent_birth, .child = row.child, .child_birth = row.child_birth });
        return true;
    }

    pub fn apply(self: *Children, r: anytype) !void {
        if (self.matches.count == 0) return;
        r.writeCount(clear, self.matches.args(), self.matches.count);
        try r.reconcileEdges(self.owners[0..self.matches.count]);
    }
};
