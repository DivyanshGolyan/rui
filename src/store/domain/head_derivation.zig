const std = @import("std");
const agents_md = @import("agents_md.zig");
const rsql = @import("../rsql.zig");
const store_core = @import("../Store.zig");
const transition = @import("../transition.zig");
const change_ring = @import("../../change_ring.zig");
const session_state = @import("../../session_state.zig");
const store_slice = @import("../../store_slice.zig");
const session_facts = @import("session_facts.zig");

const per_access = @import("../access.zig").max_claims;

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

pub const Page = struct {
    pub const capacity = per_access;

    sessions: [capacity]rsql.SessionHead = undefined,
    count: usize = 0,

    pub fn visit(page: *Page, row: *const unchecked.Row) bool {
        page.sessions[page.count] = row.session;
        page.count += 1;
        return true;
    }

    pub fn heads(page: *const Page) []const rsql.SessionHead {
        return page.sessions[0..page.count];
    }

    pub fn after(page: *const Page) ?change_ring.Id {
        return if (page.count == capacity) page.sessions[capacity - 1].ref else null;
    }

    pub fn selectHome(page: *const Page, index: u8, count: u8, out: []rsql.SessionHead) []rsql.SessionHead {
        var len: usize = 0;
        for (page.heads()) |head| {
            if (store_slice.home(&head.ref, count) != index) continue;
            out[len] = head;
            len += 1;
        }
        return out[0..len];
    }
};

fn testRef(n: usize) change_ring.Id {
    var id: change_ring.Id = undefined;
    _ = std.fmt.bufPrint(&id, "{d:0>6}", .{n}) catch unreachable;
    return id;
}

fn nextHomed(next: *usize, count: u8, index: u8) change_ring.Id {
    while (true) : (next.* += 1) {
        const ref = testRef(next.*);
        if (store_slice.home(&ref, count) == index) {
            next.* += 1;
            return ref;
        }
    }
}

fn headOf(ref: change_ring.Id) rsql.SessionHead {
    return .{ .ref = ref, .workspace_key = undefined, .next_position = undefined };
}

fn fill(page: *Page, refs: []const change_ring.Id) !void {
    for (refs) |ref| {
        const row: unchecked.Row = .{ .session = headOf(ref) };
        try std.testing.expect(page.visit(&row));
    }
}

fn expectRefs(expected: []const change_ring.Id, actual: []const rsql.SessionHead) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, head| try std.testing.expectEqualSlices(u8, &want, &head.ref);
}

test "Page with no rows has no heads and no continuation" {
    const page: Page = .{};
    try std.testing.expectEqual(@as(usize, 0), page.heads().len);
    try std.testing.expect(page.after() == null);
    var out: [Page.capacity]rsql.SessionHead = undefined;
    for ([_]u8{ 1, 2, 4, 16 }) |count| {
        try std.testing.expectEqual(@as(usize, 0), page.selectHome(0, count, &out).len);
    }
}

test "Page takes a full page in order and continues after its last row" {
    var page: Page = .{};
    var refs: [Page.capacity]change_ring.Id = undefined;
    for (&refs, 0..) |*ref, n| ref.* = testRef(n + 1);
    try fill(&page, &refs);
    try std.testing.expectEqual(@as(usize, Page.capacity), page.count);
    try expectRefs(&refs, page.heads());
    const last = page.after() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, &refs[Page.capacity - 1], &last);
    var out: [Page.capacity]rsql.SessionHead = undefined;
    try expectRefs(&refs, page.selectHome(0, 1, &out));
}

test "Page with fewer rows than capacity has no continuation" {
    var page: Page = .{};
    var refs: [Page.capacity - 1]change_ring.Id = undefined;
    for (&refs, 0..) |*ref, n| ref.* = testRef(n + 1);
    try fill(&page, &refs);
    try std.testing.expectEqual(@as(usize, Page.capacity - 1), page.count);
    try std.testing.expect(page.after() == null);
    try expectRefs(&refs, page.heads());
}

test "Page selectHome keeps each home's rows in page order under interleaved homes" {
    var page: Page = .{};
    var refs: [Page.capacity]change_ring.Id = undefined;
    var next: usize = 1;
    for (&refs, 0..) |*ref, n| ref.* = nextHomed(&next, 2, @intCast(n % 2));
    try fill(&page, &refs);
    var want0: [Page.capacity / 2]change_ring.Id = undefined;
    var want1: [Page.capacity / 2]change_ring.Id = undefined;
    for (refs, 0..) |ref, n| {
        if (n % 2 == 0) want0[n / 2] = ref else want1[n / 2] = ref;
    }
    var out: [Page.capacity]rsql.SessionHead = undefined;
    try expectRefs(&want0, page.selectHome(0, 2, &out));
    try expectRefs(&want1, page.selectHome(1, 2, &out));
}

test "Page selectHome partitions a page across homes without losing or reordering rows" {
    for ([_]u8{ 1, 2, 3, 16 }) |count| {
        var n: usize = 1;
        while (n <= Page.capacity) : (n += 1) {
            var page: Page = .{};
            var refs: [Page.capacity]change_ring.Id = undefined;
            for (refs[0..n], 0..) |*ref, i| ref.* = testRef(i + 1);
            try fill(&page, refs[0..n]);
            var total: usize = 0;
            var index: u8 = 0;
            while (index < count) : (index += 1) {
                var out: [Page.capacity]rsql.SessionHead = undefined;
                const selected = page.selectHome(index, count, &out);
                total += selected.len;
                for (selected, 0..) |head, i| {
                    try std.testing.expectEqual(index, store_slice.home(&head.ref, count));
                    if (i > 0) try std.testing.expect(std.mem.lessThan(u8, &selected[i - 1].ref, &head.ref));
                }
            }
            try std.testing.expectEqual(page.count, total);
        }
    }
}

pub fn queueDerived(r: anytype, heads: []const rsql.SessionHead, derived: *CheckHeads.Scratch) void {
    var ids: [Page.capacity]change_ring.Id = undefined;
    for (heads, ids[0..heads.len]) |head, *id| id.* = head.ref;
    derived.queue(r, ids[0..heads.len]);
}

pub fn applyDerived(r: anytype, heads: []const rsql.SessionHead, derived: *CheckHeads.Scratch) !void {
    for (heads, 0..) |head, index| {
        const state = derived.head(index) orelse return error.CorruptStore;
        (try r.positions(head)).derived(state);
        r.obligationsChanged(head);
    }
}

pub const CheckHeads = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .unchecked = .{.always}, .derived = .{.always} });
    pub const round_budget = 3;
    pub const commit: transition.Commit = .transaction;
    pub const scans_sessions: transition.Scan = .opening;
    pub const begin: ?rounds.At = .unchecked;
    pub const Scratch = session_facts.Derived(per_access);
    pub const Input = struct { after: []const u8, derived: *Scratch };
    pub const Result = ?change_ring.Id;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,
    page: Page = .{},

    pub fn step(t: *CheckHeads, r: *transition.Round(CheckHeads), ran: ?rounds.At) !transition.Next(CheckHeads) {
        const at = ran orelse {
            r.readEach(unchecked, .{ .after = t.input.after, .idle = session_state.detail.idle_text }, Page.capacity, &t.page);
            return .{ .round = .unchecked };
        };
        switch (at) {
            .unchecked => {
                if (t.page.count == 0) return .{ .done = t.committed() };
                for (t.page.heads()) |head| r.discovered(&head.ref);
                queueDerived(r, t.page.heads(), t.input.derived);
                return .{ .round = .derived };
            },
            .derived => {
                try applyDerived(r, t.page.heads(), t.input.derived);
                return .commit;
            },
        }
    }

    pub fn committed(t: *const CheckHeads) Result {
        return t.page.after();
    }
};

pub const ReadPage = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .unchecked = .{.always} });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .none;
    pub const begin: ?rounds.At = null;
    pub const Input = struct { after: []const u8, page: *Page };
    pub const Result = void;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,

    pub fn step(t: *ReadPage, r: *transition.Round(ReadPage), ran: ?rounds.At) !transition.Next(ReadPage) {
        if (ran != null) return .{ .done = {} };
        t.input.page.count = 0;
        r.readEach(unchecked, .{ .after = t.input.after, .idle = session_state.detail.idle_text }, Page.capacity, t.input.page);
        return .{ .round = .unchecked };
    }
};

pub const RepairPage = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .derived = .{.always} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const scans_sessions: transition.Scan = .opening;
    pub const begin: ?rounds.At = .derived;
    pub const Input = struct { selected: []const rsql.SessionHead, derived: *CheckHeads.Scratch };
    pub const Result = void;
    pub const Ordinary = store_core.Ordinary.none;
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,

    pub fn step(t: *RepairPage, r: *transition.Round(RepairPage), ran: ?rounds.At) !transition.Next(RepairPage) {
        const at = ran orelse {
            queueDerived(r, t.input.selected, t.input.derived);
            return .{ .round = .derived };
        };
        switch (at) {
            .derived => {
                for (t.input.selected) |head| r.discovered(&head.ref);
                try applyDerived(r, t.input.selected, t.input.derived);
                return .commit;
            },
        }
    }

    pub fn committed(_: *const RepairPage) Result {}
};
