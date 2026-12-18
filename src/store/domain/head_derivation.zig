const std = @import("std");
const agents_md = @import("agents_md.zig");
const rsql = @import("../rsql.zig");
const store_core = @import("../Store.zig");
const transition = @import("../transition.zig");
const change_ring = @import("../../change_ring.zig");
const session_state = @import("../../session_state.zig");
const session_facts = @import("session_facts.zig");

const per_access = @import("../access.zig").max_claims;
const Slice = @import("../../store_slice.zig").Slice;

const unchecked = rsql.Read(.{
    .sql = "SELECT " ++ rsql.session_head_columns ++ " FROM session s LEFT JOIN session_state s_state ON s_state.session_ref=s.session_ref " ++
        "WHERE s.session_ref>?1 AND (s_state.detail IS NULL OR s_state.detail<>?2 OR s_state.context_base_position<>0 OR " ++
        "EXISTS(SELECT 1 FROM turn active WHERE active.session_ref=s.session_ref AND active.outcome_at=0) OR " ++
        "EXISTS(SELECT 1 FROM session_revision r WHERE " ++ session_facts.unappliedInstructionsSql("s.session_ref") ++ ") OR " ++
        agents_md.pendingCountSql("s.session_ref") ++ ">0) ORDER BY s.session_ref LIMIT " ++
        std.fmt.comptimePrint("{d}", .{per_access}),
    .Args = struct { after: []const u8, idle: []const u8 },
    .Row = struct { session: rsql.SessionHead },
    .cardinality = .each,
});

pub const CheckHeads = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .unchecked = .{.always}, .derived = .{.always} });
    pub const round_budget = 3;
    pub const commit: transition.Commit = .transaction;
    pub fn owner(_: *const CheckHeads) transition.Owner {
        return .chosen;
    }
    pub const begin: ?rounds.At = .unchecked;
    pub const Scratch = session_facts.Derived(per_access);
    pub const Input = struct { after: []const u8, slice: Slice, derived: *Scratch };
    pub const Result = ?change_ring.Id;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,
    sessions: [per_access]rsql.SessionHead = undefined,
    count: usize = 0,
    read: usize = 0,
    last: change_ring.Id = undefined,

    pub fn step(t: *CheckHeads, r: *transition.Round(CheckHeads), ran: ?rounds.At) !transition.Next(CheckHeads) {
        const at = ran orelse {
            r.readEach(unchecked, .{ .after = t.input.after, .idle = session_state.detail.idle_text }, per_access, t);
            return .{ .round = .unchecked };
        };
        switch (at) {
            .unchecked => {
                if (t.count == 0) return .{ .done = t.committed() };
                for (t.sessions[0..t.count]) |*session| r.own(&session.ref);
                var ids: [per_access]change_ring.Id = undefined;
                for (t.sessions[0..t.count], ids[0..t.count]) |session, *id| id.* = session.ref;
                t.input.derived.queue(r, ids[0..t.count]);
                return .{ .round = .derived };
            },
            .derived => {
                for (t.sessions[0..t.count], 0..) |session, index| {
                    const state = t.input.derived.head(index) orelse return error.CorruptStore;
                    (try r.positions(session)).derived(state);
                    r.obligationsChanged(session);
                }
                return .commit;
            },
        }
    }

    pub fn visit(t: *CheckHeads, row: *const unchecked.Row) bool {
        t.read += 1;
        t.last = row.session.ref;
        if (!t.input.slice.contains(&row.session.ref)) return true;
        t.sessions[t.count] = row.session;
        t.count += 1;
        return true;
    }

    pub fn committed(t: *const CheckHeads) Result {
        return if (t.read == per_access) t.last else null;
    }
};
