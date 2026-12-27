const std = @import("std");
const api = @import("../../diagnostic_read.zig");
const Evidence = @import("../../diagnostic.zig").Evidence;
const session_id = @import("../../session_id.zig");
const rsql = @import("../rsql.zig");
const facts = @import("diagnostic.zig");

const incarnation = rsql.Read(.{
    .sql = "SELECT created_seq FROM session WHERE session_ref=?1",
    .Args = struct { session: []const u8 },
    .Row = struct { created_seq: rsql.Positive },
    .cardinality = .optional,
});

const Key = struct {
    owner: u8,
    id: u64,
    occurrence: u64,
    edge: u8,

    fn last(subject: api.Subject) Key {
        return switch (subject) {
            .model => |m| .{ .owner = @backingInt(facts.Owner.model), .id = m.operation, .occurrence = m.attempt, .edge = @backingInt(facts.ModelEdge.settle) },
            .action => |a| .{ .owner = @backingInt(facts.Owner.action), .id = a.id, .occurrence = a.occurrence, .edge = @backingInt(a.edge) },
        };
    }
};

const Saved = struct {
    owner_kind: u8,
    owner_id: u64,
    occurrence: u64,
    edge: u8,
    observed_at: u64,
    retry_due_at_ms: ?u64,
    payload: ?rsql.Blob(Evidence.encoded_len),
    paired: bool,
    claim_retry: bool,
    claim: ?rsql.Blob(Evidence.encoded_len),
    present: bool,
    rejection: ?facts.Rejection,

    fn subject(self: *const Saved) !api.Subject {
        const owner = std.enums.fromInt(facts.Owner, self.owner_kind) orelse return error.CorruptStore;
        const value: api.Subject = switch (owner) {
            .model => .{ .model = .{ .operation = self.owner_id, .attempt = self.occurrence } },
            .action => .{ .action = .{ .id = self.owner_id, .occurrence = self.occurrence, .edge = std.enums.fromInt(api.ActionEdge, self.edge) orelse return error.CorruptStore } },
        };
        if (!value.valid() or self.claim_retry) return error.CorruptStore;
        switch (owner) {
            .model => {
                const edge = std.enums.fromInt(facts.ModelEdge, self.edge) orelse return error.CorruptStore;
                if (edge == .claim and self.retry_due_at_ms != null) return error.CorruptStore;
                if (@import("../../retry_policy.zig").isFinal(self.occurrence) and (self.retry_due_at_ms != null or self.paired or edge == .claim)) return error.CorruptStore;
            },
            .action => if (self.retry_due_at_ms != null) return error.CorruptStore,
        }
        return value;
    }

    fn evidence(self: *const Saved) ?Evidence {
        const value = facts.settledEvidence(self.payload, self.paired, self.claim) orelse return null;
        if (self.owner_kind == @backingInt(facts.Owner.model) and self.edge == @backingInt(facts.ModelEdge.claim) and !facts.validClaim(value)) return null;
        return value;
    }
};

const scan_limit = api.Page.capacity + 1;
const select = "SELECT f.owner_kind,f.owner_id,f.occurrence,f.edge,f.observed_at,f.retry_due_at_ms," ++
    "CASE WHEN @octets(f.facts_v1)=64 THEN f.facts_v1 END AS payload," ++
    "c.edge IS NOT NULL AS paired,c.retry_due_at_ms IS NOT NULL AS claim_retry,CASE WHEN @octets(c.facts_v1)=64 THEN c.facts_v1 END AS claim," ++
    "CASE WHEN f.owner_kind=1 THEN o.operation_id IS NOT NULL " ++
    "ELSE EXISTS(SELECT 1 FROM action_operation a WHERE a.action_id=f.owner_id AND a.session_ref=f.session_ref) END AS present," ++
    facts.rejection_sql ++ " " ++
    "FROM failure_fact f LEFT JOIN model_call o ON f.owner_kind=1 AND o.operation_id=f.owner_id AND o.session_ref=f.session_ref AND o.attempt_ordinal>=f.occurrence " ++
    "LEFT JOIN failure_fact c ON f.owner_kind=1 AND c.session_ref=f.session_ref AND c.session_created_seq=f.session_created_seq " ++
    "AND c.owner_kind=f.owner_kind AND c.owner_id=f.owner_id AND c.occurrence=f.occurrence AND c.edge=CASE WHEN f.edge=1 THEN 2 ELSE 1 END " ++
    "WHERE f.session_ref=?1 AND f.session_created_seq=?2 AND (f.edge<>1 OR c.edge IS NULL) AND ";
const Args = struct { session: []const u8, seq: u64, owner: u8, id: u64, occurrence: u64, edge: u8 };
const exact = rsql.Read(.{
    .sql = select ++ "f.owner_kind=?3 AND f.owner_id=?4 AND f.occurrence=?5 AND (f.owner_kind=1 OR f.edge=?6) LIMIT 1",
    .Args = Args,
    .Row = Saved,
    .cardinality = .optional,
});
const following = rsql.Read(.{
    .sql = select ++ "@after(f.owner_kind,f.owner_id,f.occurrence,f.edge,?3,?4,?5,?6) " ++
        "ORDER BY f.owner_kind,f.owner_id,f.occurrence,f.edge LIMIT " ++ std.fmt.comptimePrint("{d}", .{scan_limit}),
    .Args = Args,
    .Row = Saved,
    .cardinality = .{ .at_most = scan_limit },
});

fn append(out: *api.Page, row: *const Saved) !void {
    if (!row.present) return;
    const subject = try row.subject();
    const model = subject == .model;
    out.rows[out.count] = facts.withRejection(.{
        .subject = subject,
        .observed_at = row.observed_at,
        .retry_due_ms = row.retry_due_at_ms,
        .evidence = row.evidence(),
        .claimed = row.paired or (model and row.edge == @backingInt(facts.ModelEdge.claim)),
        .settled = !model or row.edge == @backingInt(facts.ModelEdge.settle),
    }, row.rejection);
    out.count += 1;
}

pub const Reading = struct {
    request: *const api.Request,
    out: *api.Page,
    head: incarnation.Result = undefined,
    single: exact.Result = undefined,
    page: following.Result = undefined,

    pub const Stage = enum { session, operations };

    pub fn step(self: *Reading, r: anytype, ran: ?Stage) !?Stage {
        const request = self.request;
        const session = request.session.slice();
        const out = self.out;
        if (ran == null) {
            try request.validate();
            out.* = .{};
            if (!session_id.valid(session)) return error.SessionNotFound;
            r.read(incarnation, .{ .session = session }, &self.head);
            return .session;
        }
        if (ran == .session) {
            const seq = (self.head orelse return error.SessionNotFound).created_seq.get();
            const key: Key = switch (request.selector) {
                .one => |subject| .last(subject),
                .list => |after| if (after) |cursor| blk: {
                    if (!std.mem.eql(u8, &cursor.session, session) or cursor.created_seq != seq) return error.InvalidCursor;
                    break :blk .last(cursor.after);
                } else .{ .owner = 0, .id = 0, .occurrence = 0, .edge = 0 },
            };
            const args: Args = .{ .session = session, .seq = seq, .owner = key.owner, .id = key.id, .occurrence = key.occurrence, .edge = key.edge };
            if (request.selector == .one) r.read(exact, args, &self.single) else r.read(following, args, &self.page);
            return .operations;
        }
        if (request.selector == .one) {
            if (self.single) |*row| try append(out, row);
            return null;
        }
        const rows = self.page.slice();
        for (rows[0..@min(rows.len, api.Page.capacity)]) |*row| try append(out, row);
        if (rows.len > api.Page.capacity) out.next = .{ .session = session[0..session_id.bytes].*, .created_seq = self.head.?.created_seq.get(), .after = try rows[api.Page.capacity - 1].subject() };
        return null;
    }
};

pub fn read(a: anytype, request: *const api.Request, out: *api.Page) !void {
    const access = @import("../access.zig");
    var reading: Reading = .{ .request = request, .out = out };
    var stage: ?Reading.Stage = null;
    while (try reading.step(a, stage)) |next| {
        switch (next) {
            .session => try access.runAs(a, error.SessionReadFailed),
            .operations => try access.runAs(a, error.OperationReadFailed),
        }
        stage = next;
    }
}
