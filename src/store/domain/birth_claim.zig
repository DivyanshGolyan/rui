const std = @import("std");
const rsql = @import("../rsql.zig");
const mail = @import("../session_mail.zig");
const creation = @import("creation.zig");
const Id = @import("../../change_ring.zig").Id;
const Ref = @import("../../bounded.zig").Bounded(@import("../../session_id.zig").bytes);

const lookup = rsql.Read(.{
    .sql = "SELECT sender_ref,sender_birth,target_ref,birth_id,request_id,source,input_digest FROM birth_reservation WHERE command_key=?1",
    .Args = struct { key: []const u8 },
    .Row = struct { sender_ref: Ref, sender_birth: rsql.Positive, target_ref: Ref, birth_id: rsql.Positive, request_id: ?rsql.Positive, source: creation.Source, input_digest: [32]u8 },
    .cardinality = .optional,
});
const namespace = rsql.Read(.{
    .sql = "SELECT (SELECT birth_id FROM session WHERE session_ref=?1) AS sender_birth,(SELECT app_lane FROM session WHERE session_ref=?1) AS app_lane,(SELECT head.app_tool_set_id FROM session lane" ++ rsql.headRevisionSql("lane", "head") ++ "WHERE lane.session_ref=(SELECT app_lane FROM session WHERE session_ref=?1)) AS app_tool_set_id,EXISTS(SELECT 1 FROM command WHERE command_key=?2) AS occupied",
    .Args = struct { session: []const u8, key: []const u8 },
    .Row = struct { sender_birth: ?rsql.Positive, app_lane: ?Ref, app_tool_set_id: ?rsql.Positive, occupied: bool },
    .cardinality = .one,
});
const pending = rsql.Read(.{
    .sql = "SELECT EXISTS(SELECT 1 FROM session_mail WHERE delivered IS NULL AND target_ref=?1) AS taken",
    .Args = creation.reference_taken.Args,
    .Row = struct { taken: bool },
    .cardinality = .one,
});

pub const Selection = union(enum) {
    fresh: struct { sender: mail.Birth, candidate: Id, offer: ?@import("tool_set.zig").AppOffer = null },
    join: mail.Address,
    conflict,
    aborted,
    existing_command,
};

const transition = @import("../transition.zig");

pub const Select = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .claim = .{.always}, .candidate = .{.paged} });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .none;
    pub const begin: ?rounds.At = null;
    pub const Result = Selection;
    pub const Ordinary = error{};
    pub const Input = struct { io: std.Io, parent: Id, key: []const u8, source: creation.Source, digest: [32]u8 };
    input: Input,
    saved: lookup.Result = null,
    facts: namespace.Row = undefined,
    ref: Id = undefined,
    taken: creation.reference_taken.Row = undefined,
    stale: pending.Row = undefined,

    pub fn owner(self: *const Select) transition.Owner {
        return .{ .session = self.input.parent };
    }

    pub fn step(self: *Select, r: *transition.Round(Select), ran: ?rounds.At) !transition.Next(Select) {
        return if (try self.queue(r, ran)) |at| .{ .round = at } else .{ .done = self.result() };
    }

    fn queue(self: *Select, a: anytype, ran: ?rounds.At) !?rounds.At {
        if (ran == null) {
            a.read(lookup, .{ .key = self.input.key }, &self.saved);
            a.read(namespace, .{ .session = &self.input.parent, .key = self.input.key }, &self.facts);
            return .claim;
        }
        if (self.saved != null or self.facts.occupied or (ran == .candidate and !self.taken.taken and !self.stale.taken)) return null;
        try creation.newReference(self.input.io, &self.ref);
        const args: creation.reference_taken.Args = .{ .reference = try .from(&self.ref) };
        a.read(creation.reference_taken, args, &self.taken);
        a.read(pending, args, &self.stale);
        return .candidate;
    }

    fn result(self: *const Select) Selection {
        const facts = self.facts;
        const sender = self.input.parent;
        const source = self.input.source;
        const digest = self.input.digest;
        const saved = self.saved;
        const from: mail.Birth = .{ .ref = sender, .id = rsql.Positive.optional(facts.sender_birth) orelse 0 };
        if (saved) |row| {
            if (!row.sender_ref.eql(&sender) or row.sender_birth.get() != from.id or row.source != source or !std.mem.eql(u8, &row.input_digest, &digest)) return .conflict;
            const id = row.request_id orelse return if (facts.occupied) .existing_command else .aborted;
            return .{ .join = .{ .id = id.get(), .pair = .{ .from = from, .to = .{ .ref = row.target_ref.bytes, .id = row.birth_id.get() } } } };
        }
        if (facts.occupied) return .existing_command;
        return .{ .fresh = .{ .sender = from, .candidate = self.ref, .offer = if (facts.app_lane) |lane| .{ .lane = lane.bytes, .set_id = rsql.Positive.optional(facts.app_tool_set_id) } else null } };
    }
};

pub fn select(a: anytype, io: std.Io, sender: Id, key: []const u8, source: creation.Source, digest: [32]u8) !Selection {
    var query: Select = .{ .input = .{ .io = io, .parent = sender, .key = key, .source = source, .digest = digest } };
    var ran: ?Select.rounds.At = null;
    while (try query.queue(a, ran)) |at| {
        try a.run();
        ran = at;
    }
    return query.result();
}

const Fields = struct {
    sender: []const u8,
    sender_birth: u64,
    target: []const u8,
    birth: u64,
    key: []const u8,
    digest: [32]u8,
    source: creation.Source,
    request: u64,
};
const reserve = rsql.Write(.{
    .sql = "INSERT INTO birth_reservation(sender_ref,sender_birth,target_ref,birth_id,command_key,input_digest,source,request_id) VALUES(?1,?2,?3,?4,?5,?6,?7,?8)",
    .Args = Fields,
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});
const complete = rsql.Write(.{
    .sql = "UPDATE birth_reservation SET request_id=NULL" ++
        " WHERE sender_ref=?1 AND sender_birth=?2 AND target_ref=?3 AND birth_id=?4 AND command_key=?5 AND input_digest=?6 AND source=?7 AND request_id=?8",
    .Args = Fields,
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

fn fields(req: *const creation.Request) Fields {
    return .{ .sender = &req.key.sender.ref, .sender_birth = req.key.sender.seq, .target = req.key.child(), .birth = req.key.target.seq, .key = req.command_key.slice(), .digest = req.input_digest, .source = req.source, .request = req.key.outbox_id };
}

pub fn claim(r: anytype, req: *const creation.Request) void {
    r.write(reserve, fields(req));
}

pub fn finish(r: anytype, req: *const creation.Request) void {
    r.write(complete, fields(req));
}
