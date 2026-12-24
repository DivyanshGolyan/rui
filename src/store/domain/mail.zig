const std = @import("std");
const Id = @import("../../change_ring.zig").Id;
const session_id = @import("../../session_id.zig");
const Ref = @import("../../bounded.zig").Bounded(session_id.bytes);
const mail = @import("../session_mail.zig");
const ready = @import("../mail_ready.zig");
const payload = @import("../mail_value.zig");
const content = @import("content.zig");
const rsql = @import("../rsql.zig");
const transition = @import("../transition.zig");
const width = ready.credit;

const insert = rsql.Write(.{
    .sql = "INSERT INTO session_mail(sender_ref,sender_birth,target_ref,target_birth,outbox_id,kind,inline_value,content_id) " ++
        "SELECT r.session,r.sender_birth,r.target_ref,r.target_birth,r.id,r.kind,@bytes(r.frame),r.content_id FROM @rows(?1) r " ++
        content.Field.join("c", "r.content_id") ++ "WHERE r.content_id IS NULL OR c.content_id IS NOT NULL",
    .Args = rsql.RowList(struct {
        session: Id,
        sender_birth: u64,
        target_ref: Ref,
        target_birth: u64,
        id: u64,
        kind: mail.Kind,
        frame: ?rsql.RowText(payload.limit),
        content_id: ?u64,
    }),
    .expect = .{ .counted = .{ .otherwise = error.CorruptStore } },
});

fn refOf(id: Id) Ref {
    return .{ .bytes = id, .len = id.len };
}

pub const Letter = struct { pair: mail.Pair, kind: mail.Kind, value: payload.Value };

pub const Posts = struct {
    rows: insert.Args.Buffer = .{},

    pub fn add(self: *Posts, writer: anytype, letter: Letter) !mail.Address {
        const address = try issue(writer, letter.pair);
        try self.append(address, letter.kind, letter.value);
        return address;
    }

    pub fn issue(writer: anytype, pair: mail.Pair) !mail.Address {
        return .{ .pair = pair, .id = try writer.identity(.outbox_id) };
    }

    pub fn append(self: *Posts, address: mail.Address, kind: mail.Kind, value: payload.Value) !void {
        if (self.rows.count >= width) return error.TooManyLookupKeys;
        const pair = address.pair;
        if (!session_id.valid(&pair.from.ref) or !session_id.valid(&pair.to.ref) or
            !payload.validId(pair.from.id) or !payload.validId(pair.to.id)) return error.CorruptStore;
        try value.validate(kind);
        var buffer: [payload.limit]u8 = undefined;
        const frame = switch (value) {
            .small => |small| try small.encode(&buffer),
            .content => null,
        };
        const id = address.id;
        self.rows.add(.{
            .session = pair.from.ref,
            .sender_birth = pair.from.id,
            .target_ref = refOf(pair.to.ref),
            .target_birth = pair.to.id,
            .id = id,
            .kind = kind,
            .frame = if (frame) |bytes| .{ .bytes = bytes } else null,
            .content_id = if (value == .content) value.content else null,
        });
    }

    pub fn post(self: *Posts, writer: anytype) void {
        if (self.rows.count != 0) writer.writeCount(insert, self.rows.args(), self.rows.count);
    }
};

const Stored = @import("../../bounded.zig").Bounded(4 * session_id.bytes);

pub const Cursor = struct { target: Stored, sender: Stored };
pub const Discover = Discovery(false);
pub const DiscoverHome = Discovery(true);

fn Discovery(comptime directed: bool) type {
    const columns = "target_ref,sender_ref,outbox_id" ++ (if (directed) ",kind" else "");
    const pairs = rsql.Read(.{
        .compound = true,
        .loop_debt = true,
        .sql = "WITH remaining AS (SELECT " ++ columns ++ " FROM session_mail @index(session_mail_target) " ++
            "WHERE delivered IS NULL AND target_ref=?1 AND sender_ref>?2 ORDER BY sender_ref,outbox_id LIMIT 16)," ++
            "later AS (SELECT " ++ columns ++ " FROM session_mail @index(session_mail_target) " ++
            "WHERE delivered IS NULL AND target_ref>?1 ORDER BY target_ref,sender_ref,outbox_id LIMIT 16)," ++
            "page AS (SELECT " ++ columns ++ " FROM remaining UNION ALL SELECT " ++ columns ++ " FROM later) " ++
            "SELECT @bytes(target_ref) AS target,@bytes(sender_ref) AS sender" ++ (if (directed) ",kind" else "") ++ " FROM page ORDER BY target_ref,sender_ref,outbox_id LIMIT 16",
        .Args = struct { target: Stored, sender: Stored },
        .Row = if (directed) struct { target: rsql.Blob(@sizeOf(@FieldType(Stored, "bytes"))), sender: rsql.Blob(@sizeOf(@FieldType(Stored, "bytes"))), kind: mail.Kind } else struct { target: rsql.Blob(@sizeOf(@FieldType(Stored, "bytes"))), sender: rsql.Blob(@sizeOf(@FieldType(Stored, "bytes"))) },
        .cardinality = .{ .at_most = width },
    });

    return struct {
        const Self = @This();
        pub const rounds = transition.rounds(.{ .page = .{.always} });
        pub const round_budget = 1;
        pub const commit: transition.Commit = .none;
        pub const begin: ?rounds.At = null;
        pub const Input = ?Cursor;
        pub const Result = struct { keys: [width]ready.Key = undefined, creating: if (directed) [width]bool else void = undefined, len: usize = 0, after: ?Cursor = null };
        pub const Ordinary = error{};

        input: Input,
        rows: pairs.Result = .{},

        pub fn step(self: *Self, r: *transition.Round(Self), ran: ?rounds.At) !transition.Next(Self) {
            if (ran == null) {
                const cursor = self.input;
                r.read(pairs, .{
                    .target = if (cursor) |last| last.target else .{},
                    .sender = if (cursor) |last| last.sender else .{},
                }, &self.rows);
                return .{ .round = .page };
            }
            var result: Result = .{};
            for (self.rows.slice()) |*row| {
                if (!session_id.valid(row.target.slice()) or !session_id.valid(row.sender.slice())) continue;
                const key: ready.Key = .{ .sender = row.sender.bytes[0..session_id.bytes].*, .target = row.target.bytes[0..session_id.bytes].* };
                if (result.len > 0 and std.meta.eql(result.keys[result.len - 1], key)) continue;
                if (directed) result.creating[result.len] = row.kind == .create;
                result.keys[result.len] = key;
                result.len += 1;
            }
            if (self.rows.len == width) {
                const last = &self.rows.slice()[width - 1];
                result.after = .{ .target = .{ .bytes = last.target.bytes, .len = last.target.len }, .sender = .{ .bytes = last.sender.bytes, .len = last.sender.len } };
            }
            return .{ .done = result };
        }
    };
}

const heads = rsql.Read(.{
    .sql = "SELECT k.slot,m.sender_birth,m.target_birth,m.outbox_id,m.kind,m.inline_value," ++ content.Field.columns("c", "m.content_id") ++
        ",w.through_id,CASE WHEN m.kind='create' OR state.session_ref IS NOT NULL THEN s.birth_id END AS installed FROM @rows(?1) k JOIN session_mail m ON m.sender_ref=k.sender AND m.target_ref=k.session " ++
        "AND m.outbox_id=(SELECT p.outbox_id FROM session_mail p @index(session_mail_target) WHERE p.delivered IS NULL AND p.sender_ref=k.sender AND p.target_ref=k.session ORDER BY p.outbox_id LIMIT 1) " ++
        "LEFT JOIN session_received w ON w.target_ref=m.target_ref AND w.target_birth=m.target_birth AND w.sender_ref=m.sender_ref AND w.sender_birth=m.sender_birth " ++
        "LEFT JOIN session s ON s.session_ref=m.target_ref LEFT JOIN session_state state ON state.session_ref=s.session_ref " ++ content.Field.join("c", "m.content_id"),
    .Args = rsql.RowList(struct { slot: u64, sender: Ref, session: Id }),
    .Row = struct {
        slot: u64,
        sender_birth: rsql.Positive,
        target_birth: rsql.Positive,
        outbox_id: rsql.Positive,
        kind: mail.Kind,
        inline_value: ?rsql.Blob(payload.limit),
        c_ref: ?rsql.Positive,
        c_length: ?u64,
        c_digest: ?[32]u8,
        c_private: ?bool,
        c_form: ?u8,
        through_id: ?rsql.Positive,
        installed: ?rsql.Positive,
    },
    .cardinality = .{ .at_most = width },
});

const Receipt = struct {
    session: Id,
    target_birth: u64,
    sender: Ref,
    sender_birth: u64,
    id: u64,
    previous: u64,
};
const same_pair = "session_received.target_ref=r.session AND session_received.target_birth=r.target_birth AND session_received.sender_ref=r.sender AND session_received.sender_birth=r.sender_birth";
const start = rsql.Write(.{
    .sql = "INSERT INTO session_received(target_ref,target_birth,sender_ref,sender_birth,through_id) " ++
        "SELECT r.session,r.target_birth,r.sender,r.sender_birth,r.id FROM @rows(?1) r LEFT JOIN session_received ON " ++ same_pair ++ " WHERE session_received.through_id IS NULL",
    .Args = rsql.RowList(Receipt),
    .expect = .{ .counted = .{ .otherwise = error.SetCountMiss } },
});
const advance = rsql.Write(.{
    .sql = "UPDATE session_received SET through_id=r.id FROM @rows(?1) r WHERE " ++ same_pair ++ " AND session_received.through_id=r.previous",
    .Args = rsql.RowList(Receipt),
    .expect = .{ .counted = .{ .otherwise = error.SetCountMiss } },
});

pub const Envelope = struct {
    address: mail.Address,
    kind: mail.Kind,
    gone: bool = false,
    value: union(enum) { small: payload.Inline, retained: content.Field.Present },

    fn read(row: *const heads.Row, key: ready.Key) !Envelope {
        const value = try payload.Value.load(row.kind, if (row.inline_value) |*blob| blob.slice() else null, rsql.Positive.optional(row.c_ref));
        return .{
            .address = .{ .pair = .{
                .from = .{ .ref = key.sender, .id = row.sender_birth.get() },
                .to = .{ .ref = key.target, .id = row.target_birth.get() },
            }, .id = row.outbox_id.get() },
            .kind = row.kind,
            .value = switch (value) {
                .small => |small| .{ .small = small },
                .content => switch ((try content.Field.maybe(row, "c")).?) {
                    .present => |found| blk: {
                        _ = try found.value();
                        break :blk .{ .retained = found };
                    },
                    .unavailable => return error.CorruptStore,
                },
            },
        };
    }
};

pub const Preview = struct {
    kind: mail.Kind,
    fresh: bool,
    value: @FieldType(Envelope, "value"),
};

fn verdictFor(row: *const heads.Row, envelope: Envelope) mail.Verdict {
    const target: mail.Target = if (row.installed) |birth| .{ .installed = birth.get() } else .vacant;
    return mail.decide(envelope.address, envelope.kind, rsql.Positive.optional(row.through_id) orelse 0, target);
}

pub fn preview(a: anytype, keys: []const ready.Key, work: *Scratch, out: []?Preview) !void {
    queuePreview(a, keys, work);
    try a.run();
    try finishPreview(keys, work, out);
}

pub fn queuePreview(a: anytype, keys: []const ready.Key, work: *Scratch) void {
    work.* = .{};
    for (keys, 0..) |key, slot| work.keys.add(.{ .slot = slot, .sender = refOf(key.sender), .session = key.target });
    a.read(heads, work.keys.args(), &work.rows);
}

pub fn finishPreview(keys: []const ready.Key, work: *Scratch, out: []?Preview) !void {
    for (work.rows.slice()) |*row| {
        if (row.slot >= keys.len or out[row.slot] != null) return error.CorruptStore;
        const envelope = try Envelope.read(row, keys[row.slot]);
        const verdict = verdictFor(row, envelope);
        if (verdict == .damaged) return error.CorruptStore;
        out[row.slot] = .{ .kind = envelope.kind, .fresh = verdict == .apply, .value = envelope.value };
    }
}

pub const Effect = union(enum) { blocked, apply: ?payload.Value };
pub const DeliveryToken = struct { address: mail.Address };
pub const Settlement = union(enum) { empty, blocked, delivered: struct { token: DeliveryToken, replied: bool } };
pub const Results = [width]Settlement;

pub const Stage = enum { metadata, payload, effects, blocked, done };

pub const Scratch = struct {
    count: usize = 0,
    slots: [width]usize = undefined,
    keys: heads.Args.Buffer = .{},
    rows: heads.Result = .{},
    inserts: start.Args.Buffer = .{},
    advances: advance.Args.Buffer = .{},
    replies: Posts = .{},
    effects: [width]Envelope = undefined,
};

comptime {
    std.debug.assert(@sizeOf(Scratch) <= 28336);
}

pub const Batch = struct {
    work: *Scratch,
    results: *Results,

    pub fn items(batch: Batch) []const Envelope {
        return batch.work.effects[0..batch.work.count];
    }

    pub fn reply(batch: Batch, writer: anytype, index: usize, value: payload.Value) !void {
        const delivered = &batch.results[batch.work.slots[index]].delivered;
        if (delivered.replied) return error.CorruptStore;
        _ = try batch.work.replies.add(writer, .{ .pair = delivered.token.address.pair.reversed(), .kind = .reply, .value = value });
        delivered.replied = true;
    }
};

pub fn Receive(comptime Hook: type) type {
    return struct {
        const Self = @This();
        pub const path: transition.Path = .edge;
        pub const answers_damaged = true;
        pub const rounds = transition.rounds(.{ .select = .{.always}, .metadata = .{.branch}, .payload = .{.raw}, .effects = .{.paged} });
        pub const round_budget = 2;
        pub const commit: transition.Commit = .transaction;
        pub const begin: ?rounds.At = .select;
        pub const Input = struct { keys: []const ready.Key, hook: *Hook, scratch: *Scratch };
        pub const Ordinary = error{SetCountMiss};
        pub const Guards = error{ SetCountMiss, CorruptStore, SessionUpdateFailed, StaleActionAttemptBinding, InterruptionTargetChanged, StopSelectionChanged };
        pub const Declined = error{};
        pub const Result = Results;

        input: Input,
        results: Results = @splat(.empty),

        pub fn cohort(self: *const Self) transition.Cohort {
            return .{ .context = self, .holds = holds };
        }

        fn holds(context: *const anyopaque, ref: *const Id) bool {
            const self: *const Self = @ptrCast(@alignCast(context));
            for (self.input.keys) |*key| if (std.mem.eql(u8, &key.target, ref)) return true;
            return false;
        }

        pub fn step(self: *Self, r: *transition.Round(Self), ran: ?rounds.At) !transition.Next(Self) {
            const work = self.input.scratch;
            const keys = self.input.keys;
            if (ran == null) {
                if (keys.len > width) return error.TooManyLookupKeys;
                if (keys.len == 0) return .{ .done = self.results };
                work.* = .{};
                for (keys, 0..) |key, slot| {
                    if (!session_id.valid(&key.sender) or !session_id.valid(&key.target)) return error.CorruptStore;
                    for (keys[0..slot]) |prior| if (std.mem.eql(u8, &key.target, &prior.target)) return error.CorruptStore;
                    work.keys.add(.{ .slot = slot, .sender = refOf(key.sender), .session = key.target });
                }
                r.read(heads, work.keys.args(), &work.rows);
                return .{ .round = .select };
            }
            if (ran == .select) try self.select(r);
            if (work.count != 0) {
                const batch: Batch = .{ .work = work, .results = &self.results };
                switch (try self.input.hook.stage(r, batch, switch (ran.?) {
                    .select => null,
                    .metadata => .metadata,
                    .payload => .payload,
                    .effects => .effects,
                })) {
                    .done => {},
                    .blocked => {
                        if (keys.len != 1) return error.TooManyLookupKeys;
                        self.results[0] = .blocked;
                        return .{ .done = self.results };
                    },
                    .metadata => return .{ .round = .metadata },
                    .payload => return .{ .round = .payload },
                    .effects => return .{ .round = .effects },
                }
            }
            work.replies.post(r);
            if (work.inserts.count != 0) r.writeCount(start, work.inserts.args(), work.inserts.count);
            if (work.advances.count != 0) r.writeCount(advance, work.advances.args(), work.advances.count);
            if (r.faults().before_commit) return error.InjectedCommitFailure;
            return .commit;
        }

        fn select(self: *Self, r: *transition.Round(Self)) !void {
            const work = self.input.scratch;
            const keys = self.input.keys;
            for (work.rows.slice()) |*row| {
                if (row.slot >= keys.len or self.results[row.slot] != .empty) return error.CorruptStore;
                var envelope = try Envelope.read(row, keys[row.slot]);
                const address = envelope.address;
                const through = rsql.Positive.optional(row.through_id) orelse 0;
                const verdict = verdictFor(row, envelope);
                var reply: ?payload.Value = null;
                switch (verdict) {
                    .damaged => return error.CorruptStore,
                    .replay => {},
                    .gone, .apply => {
                        envelope.gone = verdict == .gone;
                        if (envelope.gone and verdict.gone.reply) reply = .{ .small = .{ .gone = address.id } };
                        if (!envelope.gone or self.input.hook.cleanupGone(envelope.kind)) switch (try self.input.hook.decide(envelope)) {
                            .blocked => {
                                self.results[row.slot] = .blocked;
                                continue;
                            },
                            .apply => |response| {
                                reply = response;
                                work.slots[work.count] = row.slot;
                                work.effects[work.count] = envelope;
                                work.count += 1;
                            },
                        };
                    },
                }
                if (verdict != .replay) {
                    const list = if (through == 0) &work.inserts else &work.advances;
                    list.add(.{ .session = address.pair.to.ref, .target_birth = address.pair.to.id, .sender = refOf(address.pair.from.ref), .sender_birth = address.pair.from.id, .id = address.id, .previous = through });
                }
                if (reply) |value| _ = try work.replies.add(r, .{ .pair = address.pair.reversed(), .kind = .reply, .value = value });
                self.results[row.slot] = .{ .delivered = .{ .token = .{ .address = address }, .replied = reply != null } };
            }
        }

        pub fn announced(self: *const Self) ?@import("../Store.zig").Announcement {
            const work = self.input.scratch;
            for (work.effects[0..work.count]) |*effect| {
                if (effect.kind == .stop) return .control;
                if (comptime @hasDecl(Hook, "announced")) return self.input.hook.announced(effect);
            }
            return null;
        }

        pub fn committed(self: *const Self) Result {
            self.input.hook.committed(self.input.scratch.count);
            return self.results;
        }
    };
}

const mark_delivered = rsql.Write(.{
    .sql = "UPDATE session_mail SET delivered=1 FROM @each(?1) r WHERE session_mail.outbox_id=r.id AND session_mail.sender_ref=r.session AND session_mail.sender_birth=r.birth AND session_mail.target_ref=r.target AND session_mail.target_birth=r.target_birth AND session_mail.delivered IS NULL",
    .Args = rsql.RowList(struct { session: Id, birth: u64, target: Ref, target_birth: u64, id: u64 }),
    .expect = .{ .at_most = width },
});

pub const Forget = struct {
    pub const rounds = transition.rounds(.{});
    pub const round_budget = 1;
    pub const commit: transition.Commit = .transaction;
    pub const begin: ?rounds.At = null;
    pub const Input = []const DeliveryToken;
    pub const Result = void;
    pub const Ordinary = error{};
    pub const Guards = error{};
    pub const Declined = error{};

    input: Input,

    pub fn cohort(self: *const Forget) transition.Cohort {
        return .{ .context = self, .holds = holds };
    }

    fn holds(context: *const anyopaque, ref: *const Id) bool {
        const self: *const Forget = @ptrCast(@alignCast(context));
        for (self.input) |*token| if (std.mem.eql(u8, &token.address.pair.from.ref, ref)) return true;
        return false;
    }

    pub fn step(self: *Forget, r: *transition.Round(Forget), _: ?rounds.At) !transition.Next(Forget) {
        if (self.input.len == 0) return .{ .done = {} };
        if (self.input.len > width) return error.CorruptStore;
        r.resetDeclarations();
        const rows = try r.declarationArena().create(mark_delivered.Args.Buffer);
        rows.* = .{};
        for (self.input) |*token| {
            const address = &token.address;
            rows.add(.{ .session = address.pair.from.ref, .birth = address.pair.from.id, .target = refOf(address.pair.to.ref), .target_birth = address.pair.to.id, .id = address.id });
        }
        r.write(mark_delivered, rows.args());
        return .commit;
    }

    pub fn committed(_: *const Forget) void {}
};

test "mail cohorts admit targets for receipt and senders for cleanup before the first round" {
    const Unit = @import("../unit.zig").Unit;
    const a: mail.Birth = .{ .ref = "aaaaaa".*, .id = 1 };
    const b: mail.Birth = .{ .ref = "bbbbbb".*, .id = 2 };
    const c: mail.Birth = .{ .ref = "cccccc".*, .id = 3 };
    const ab: mail.Pair = .{ .from = a, .to = b };
    const bc: mail.Pair = .{ .from = b, .to = c };
    var scratch: Scratch = undefined;
    var hook: void = {};
    const receive: Receive(void) = .{ .input = .{ .keys = &.{ .of(ab), .of(bc) }, .hook = &hook, .scratch = &scratch } };
    const forget: Forget = .{ .input = &.{ .{ .address = .{ .pair = ab, .id = 4 } }, .{ .address = .{ .pair = bc, .id = 5 } } } };
    const targets: Unit = .{ .cohort = receive.cohort() };
    const senders: Unit = .{ .cohort = forget.cohort() };
    try std.testing.expect(!targets.admits(&a.ref) and targets.admits(&b.ref) and targets.admits(&c.ref));
    try std.testing.expect(senders.admits(&a.ref) and senders.admits(&b.ref) and !senders.admits(&c.ref));
}
