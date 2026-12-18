const std = @import("std");
const mail = @import("mail.zig");
const protocol = @import("../session_mail.zig");
const peer = @import("peer.zig");
const commands = @import("command.zig");
const Stop = commands.StopSession;
const key = @import("../../idempotency_key.zig");

pub const Hook = struct {
    captured: ?*const @import("skills.zig").MessageCapture = null,
    result: *commands.ReceiveResult = undefined,
    stop: *Selection = undefined,
    edges: *EdgeChanges = undefined,

    pub fn committed(_: *Hook, _: usize) void {}

    pub fn cleanupGone(_: *Hook, _: protocol.Kind) bool {
        return false;
    }

    pub fn decide(_: *Hook, envelope: mail.Envelope) !mail.Effect {
        return switch (envelope.kind) {
            .stop, .owed, .ending, .input, .event => .{ .apply = null },
            .reply => if (envelope.value == .small and envelope.value.small == .gone) .{ .apply = null } else .blocked,
            else => .blocked,
        };
    }

    pub fn stage(self: *Hook, r: anytype, batch: mail.Batch, ran: ?mail.Stage) !mail.Stage {
        if (!r.usesSessionMail()) return error.CorruptStore;
        if (ran == null) r.resetDeclarations();
        const first = &batch.items()[0];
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
    cause: mail_value.StopCause,
    next: ?Stop.rounds.At = null,

    fn start(self: *Selection, item: *const mail.Envelope) !void {
        if (item.value != .small) return error.CorruptStore;
        self.* = .{ .cause = try mail_value.StopCause.decode(item.value.small) };
        const target = &item.address.pair.to;
        const effect = try std.fmt.bufPrint(&self.buffer, key.reserved_prefix ++ "stop/{d}/{d}", .{ target.id, item.address.id });
        self.command = .{ .input = .{ .session = &target.ref, .key = effect, .digest = undefined } };
        std.crypto.hash.sha2.Sha256.hash(effect, &self.command.input.digest, .{});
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
