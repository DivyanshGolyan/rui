const rsql = @import("../rsql.zig");
const store_core = @import("../Store.zig");
const transition = @import("../transition.zig");
const std = @import("std");
const change_ring = @import("../../change_ring.zig");

const per_access = change_ring.Touched.max;

const underived = rsql.Read(.{
    .sql = "SELECT " ++ rsql.session_head_columns ++ " FROM session s WHERE s.head IS NULL ORDER BY s.session_ref LIMIT " ++ std.fmt.comptimePrint("{d}", .{per_access}),
    .Args = struct {},
    .Row = struct { session: rsql.SessionHead },
    .cardinality = .each,
});

pub const DeriveHeads = struct {
    pub const rounds = transition.rounds(.{ .underived = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .underived;
    pub const Input = struct {};
    pub const Result = bool;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,
    sessions: [per_access]rsql.SessionHead = undefined,
    count: usize = 0,

    pub fn step(t: *DeriveHeads, r: *transition.Round(DeriveHeads), ran: ?rounds.At) !transition.Next(DeriveHeads) {
        if (ran == null) {
            r.readEach(underived, .{}, per_access, t);
            return .{ .round = .underived };
        }
        if (t.count == 0) return .{ .done = false };
        for (t.sessions[0..t.count]) |session| _ = try r.positions(session);
        return .commit;
    }

    pub fn visit(t: *DeriveHeads, row: *const underived.Row) bool {
        t.sessions[t.count] = row.session;
        t.count += 1;
        return true;
    }

    pub fn committed(t: *const DeriveHeads) Result {
        return t.count == per_access;
    }
};
