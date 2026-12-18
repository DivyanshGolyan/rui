const std = @import("std");
const mail = @import("mail.zig");
const protocol = @import("../session_mail.zig");
const peer = @import("peer.zig");
const commands = @import("command.zig");
const Stop = commands.StopSession;
const key = @import("../../idempotency_key.zig");

pub const Hook = struct {
    captured: ?*const @import("skills.zig").MessageCapture = null,
    approval: *@import("mail_activity.zig").Request = undefined,
    message: *commands.MessageDelivery = undefined,
    result: *commands.ReceiveResult = undefined,
    stop: *Selection = undefined,
    edges: *EdgeChanges = undefined,

    pub fn committed(_: *Hook, _: usize) void {}

    pub fn cleanupGone(_: *Hook, kind: protocol.Kind) bool {
        return kind == .message;
    }

    pub fn decide(_: *Hook, envelope: mail.Envelope) !mail.Effect {
        return switch (envelope.kind) {
            .approval, .message, .stop, .owed, .ending, .input, .event => .{ .apply = null },
            .reply => if (envelope.value == .small and (envelope.value.small == .gone or (envelope.value.small == .bytes and commands.MessageDelivery.isReply(envelope.value.small.bytes)))) .{ .apply = null } else .blocked,
            else => .blocked,
        };
    }

    pub fn stage(self: *Hook, r: anytype, batch: mail.Batch, ran: ?mail.Stage) !mail.Stage {
        if (!r.usesSessionMail()) return error.CorruptStore;
        if (ran == null) r.resetDeclarations();
        const first = &batch.items()[0];
        if (first.kind == .approval) {
            if (batch.items().len != 1) return error.TooManyLookupKeys;
            if (first.value != .retained) return error.CorruptStore;
            if (ran == null) self.approval = try r.declarationArena().create(@import("mail_activity.zig").Request);
            return self.approval.stage(r, &first.address.pair.to, first.value.retained, ran);
        }
        if (first.kind == .message or (first.kind == .reply and first.value.small == .bytes)) {
            if (batch.items().len != 1) return error.TooManyLookupKeys;
            if (ran == null) {
                self.message = try r.declarationArena().create(commands.MessageDelivery);
                self.message.* = .{};
            }
            return self.message.stage(r, batch, ran, self.captured);
        }
        if (first.kind == .ending or first.kind == .input or first.kind == .event) {
            if (batch.items().len != 1) return error.TooManyLookupKeys;
            if (ran == null) {
                self.result = try r.declarationArena().create(commands.ReceiveResult);
                self.result.* = .{};
            }
            if (first.value != .retained) return error.CorruptStore;
            return self.result.stage(r, &first.address, first.kind, first.value.retained, ran, self.captured);
        }
        if (first.kind == .stop) {
            if (batch.items().len != 1) return error.TooManyLookupKeys;
            if (ran == null) {
                self.stop = try r.declarationArena().create(Selection);
                try self.stop.start(first);
            }
            return self.stop.step(r);
        }
        if (ran == null) {
            self.edges = try r.declarationArena().create(EdgeChanges);
            self.edges.* = .{};
            for (batch.items()) |*item| {
                if (item.value != .small) return error.CorruptStore;
                try self.edges.add(item.address.pair, item.kind, item.value.small);
            }
            self.edges.read(r);
            return .metadata;
        }
        try self.edges.apply(r);
        return .done;
    }
};

const Selection = struct {
    buffer: [key.max_bytes]u8 = undefined,
    command: Stop = undefined,
    cancellations: commands.CancellationBatch = undefined,
    cause: mail_value.StopCause,
    next: ?Stop.rounds.At = null,

    fn start(self: *Selection, item: *const mail.Envelope) !void {
        if (item.value != .small) return error.CorruptStore;
        self.* = .{ .cause = try mail_value.StopCause.decode(item.value.small) };
        const target = &item.address.pair.to;
        const effect = try std.fmt.bufPrint(&self.buffer, key.reserved_prefix ++ "stop/{d}/{d}", .{ target.id, item.address.id });
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(effect, &digest, .{});
        self.command = .{ .input = .{ .scratch = &self.cancellations, .session = &target.ref, .key = effect, .digest = digest } };
    }

    fn step(self: *Selection, r: anytype) !mail.Stage {
        switch (try self.command.select(r, self.next, self.cause)) {
            .round => |next| {
                self.next = next;
                return if (next == .facts) .metadata else .effects;
            },
            .commit => return if (self.command.reply == .accepted) .done else error.CorruptStore,
            .done => return error.CorruptStore,
        }
    }
};

const Id = @import("../../change_ring.zig").Id;
const session_id = @import("../../session_id.zig");
const Ref = @import("../../bounded.zig").Bounded(session_id.bytes);
const mail_value = @import("../mail_value.zig");
const rsql = @import("../rsql.zig");

const EdgeChanges = struct {
    const Item = struct { session: Id, parent_seq: u64, child: Ref, child_seq: u64, retire: u64, since: ?u64 };
    const matching = rsql.Read(.{
        .sql = "SELECT r.session AS owner,r.parent_seq,r.child,r.child_seq,r.retire,r.since FROM @rows(?1) r JOIN session_child ON " ++ peer.edge_key ++
            " WHERE r.retire=1 OR coalesce(session_child.since,0)<>coalesce(r.since,0)",
        .Args = rsql.RowList(Item),
        .Row = struct { owner: Ref, parent_seq: u64, child: Ref, child_seq: u64, retire: u64, since: ?u64 },
        .cardinality = .each,
    });
    const replace = rsql.Write(.{
        .sql = "UPDATE session_child SET retired=r.retire,since=r.since FROM @rows(?1) r WHERE " ++ peer.edge_key,
        .Args = matching.Args,
        .expect = .{ .counted = .{ .otherwise = error.SetCountMiss } },
    });

    keys: matching.Args.Buffer = .{},
    changes: matching.Args.Buffer = .{},
    owners: [matching.Args.max]Id = undefined,

    fn add(self: *EdgeChanges, pair: protocol.Pair, kind: protocol.Kind, value: mail_value.Inline) !void {
        const since = switch (kind) {
            .reply => if (value == .gone) null else return error.CorruptStore,
            .owed => switch (value) {
                .clear => null,
                .number => |time| if (mail_value.validId(time)) time else return error.CorruptStore,
                else => return error.CorruptStore,
            },
            else => return error.CorruptStore,
        };
        self.keys.add(.{ .session = pair.to.ref, .parent_seq = pair.to.id, .child = .{ .bytes = pair.from.ref, .len = session_id.bytes }, .child_seq = pair.from.id, .retire = @intFromBool(kind == .reply), .since = since });
    }

    fn read(self: *EdgeChanges, r: anytype) void {
        r.readEach(matching, self.keys.args(), self.keys.count, self);
    }

    pub fn visit(self: *EdgeChanges, row: *const matching.Row) bool {
        self.owners[self.changes.count] = row.owner.bytes;
        self.changes.add(.{ .session = row.owner.bytes, .parent_seq = row.parent_seq, .child = row.child, .child_seq = row.child_seq, .retire = row.retire, .since = row.since });
        return true;
    }

    fn apply(self: *EdgeChanges, r: anytype) !void {
        if (self.changes.count == 0) return;
        r.writeCount(replace, self.changes.args(), self.changes.count);
        try r.reconcileEdges(self.owners[0..self.changes.count]);
    }
};

const content = @import("content.zig");
const transition = @import("../transition.zig");
pub const held_head = rsql.Read(.{
    .sql = "SELECT p.source_ref,p.source_birth,p.turn_id,p.order_id,p.kind,p.since," ++ content.Field.columns("c", "p.frame_content_id") ++
        " FROM pending_child_result p @index(pending_child_result_order) JOIN session s ON s.session_ref=p.target_ref AND s.birth_id=p.target_birth " ++
        content.Field.join("c", "p.frame_content_id") ++ "WHERE p.delivered IS NULL AND p.target_ref=?1 AND p.target_birth=?2 ORDER BY p.order_id LIMIT 1",
    .Args = struct { target: []const u8, birth: u64 },
    .Row = struct {
        source_ref: Ref,
        source_birth: rsql.Positive,
        turn_id: rsql.Positive,
        order_id: rsql.Positive,
        kind: protocol.Kind,
        since: rsql.Positive,
        c_ref: ?rsql.Positive,
        c_length: ?u64,
        c_digest: ?[32]u8,
        c_private: ?bool,
        c_form: ?u8,
    },
    .cardinality = .optional,
});
const release = rsql.Write(.{
    .sql = "UPDATE pending_child_result SET delivered=1 WHERE delivered IS NULL AND target_ref=?1 AND target_birth=?2 AND source_ref=?3 AND source_birth=?4 AND turn_id=?5 AND order_id=?6",
    .Args = struct { target: []const u8, birth: u64, source: []const u8, child: u64, turn: u64, id: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub const Drain = struct {
    pub const path: transition.Path = .edge;
    pub const rounds = transition.rounds(.{ .head = .{.always}, .payload = .{.raw}, .effects = .{.paged} });
    pub const round_budget = 2;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = .head;
    pub const Input = struct { target: protocol.Birth, captured: ?*const @import("skills.zig").MessageCapture = null };
    pub const Result = enum { empty, blocked, admitted };
    pub const Ordinary = error{};
    pub const Guards = error{SetCountMiss};
    pub const Declined = error{};

    input: Input,
    row: held_head.Result = null,
    address: protocol.Address = undefined,
    result: *commands.ReceiveResult = undefined,

    pub fn owner(self: *const Drain) transition.Owner {
        return transition.ownerOf(&self.input.target.ref);
    }

    pub fn step(self: *Drain, r: *transition.Round(Drain), ran: ?rounds.At) !transition.Next(Drain) {
        const target = &self.input.target;
        const at = ran orelse {
            if (!r.usesSessionMail()) return error.CorruptStore;
            r.read(held_head, .{ .target = &target.ref, .birth = target.id }, &self.row);
            return .{ .round = .head };
        };
        const row = if (self.row) |*found| found else return .{ .done = .empty };
        if (at == .head) {
            if (row.kind != .ending and row.kind != .input) return error.CorruptStore;
            r.resetDeclarations();
            self.result = try r.declarationArena().create(commands.ReceiveResult);
            self.result.* = .{ .draining = .{ .turn = row.turn_id.get(), .since = row.since.get() } };
            self.address = .{ .id = row.order_id.get(), .pair = .{ .from = .{ .ref = row.source_ref.bytes, .id = row.source_birth.get() }, .to = target.* } };
        }
        const value = (try content.Field.maybe(row, "c")) orelse return error.CorruptStore;
        if (value != .present) return error.CorruptStore;
        const prior: ?mail.Stage = switch (at) {
            .head => null,
            .payload => .payload,
            .effects => .effects,
        };
        switch (try self.result.stage(r, &self.address, row.kind, value.present, prior, self.input.captured)) {
            .metadata => unreachable,
            .payload => return .{ .round = .payload },
            .effects => return .{ .round = .effects },
            .blocked => return .{ .done = .blocked },
            .done => {},
        }
        r.write(release, .{ .target = &target.ref, .birth = target.id, .source = row.source_ref.slice(), .child = row.source_birth.get(), .turn = row.turn_id.get(), .id = row.order_id.get() });
        if (r.faults().before_commit) return error.InjectedCommitFailure;
        return .commit;
    }

    pub fn committed(_: *const Drain) Result {
        return .admitted;
    }
};

const credit = @import("../mail_ready.zig").credit;
const ready_targets = rsql.Read(.{
    .sql = "SELECT target_ref,target_birth FROM pending_child_result @index(pending_child_result_order) " ++
        "WHERE delivered IS NULL AND target_ref>?1 ORDER BY target_ref,target_birth,order_id LIMIT 16",
    .Args = struct { after: Ref },
    .Row = struct { target_ref: Ref, target_birth: rsql.Positive },
    .cardinality = .{ .at_most = credit },
});

pub const DiscoverHeld = struct {
    pub const rounds = transition.rounds(.{ .page = .{.always} });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .none;
    pub const begin: ?rounds.At = null;
    pub const Input = ?Id;
    pub const Result = struct { targets: [credit]protocol.Birth = undefined, len: usize, after: ?Id = null };
    pub const Ordinary = error{};

    input: Input = null,
    rows: ready_targets.Result = .{},

    pub fn queue(self: *DiscoverHeld, r: anytype, input: Input) !void {
        if (!r.usesSessionMail()) return error.CorruptStore;
        r.read(ready_targets, .{ .after = if (input) |id| .{ .bytes = id, .len = id.len } else .{} }, &self.rows);
    }

    pub fn finish(self: *const DiscoverHeld) !Result {
        var result: Result = .{ .len = 0 };
        for (self.rows.slice()) |*row| {
            if (!session_id.valid(row.target_ref.slice())) return error.CorruptStore;
            const target: protocol.Birth = .{ .ref = row.target_ref.bytes, .id = row.target_birth.get() };
            if (result.len > 0 and result.targets[result.len - 1].eql(target)) continue;
            result.targets[result.len] = target;
            result.len += 1;
        }
        if (self.rows.len == credit) result.after = result.targets[result.len - 1].ref;
        return result;
    }

    pub fn step(self: *DiscoverHeld, r: *transition.Round(DiscoverHeld), ran: ?rounds.At) !transition.Next(DiscoverHeld) {
        if (ran == null) {
            try self.queue(r, self.input);
            return .{ .round = .page };
        }
        return .{ .done = try self.finish() };
    }
};
