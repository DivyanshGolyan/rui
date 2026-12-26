const std = @import("std");
const testing = @import("../testing.zig");
const Store = @import("../Store.zig").Store;
const fixtures = @import("../tests.zig");
const transition = @import("../transition.zig");
const rsql = @import("../rsql.zig");
const mail = @import("../domain/mail.zig");
const protocol = @import("../session_mail.zig");
const wire_protocol = @import("../../protocol.zig");
const ready = @import("../mail_ready.zig");
const change_ring = @import("../../change_ring.zig");
const store_slice = @import("../../store_slice.zig");
const skills_domain = @import("../domain/skills.zig");
const content_domain = @import("../domain/content.zig");
const content_string = @import("../../content_string.zig");
const command_reply = @import("../../command_reply.zig");
const syncer = @import("../syncer.zig");
const poll = @import("test_poll");
const wire_request = @import("../../wire_request.zig");
const mail_round = @import("../mail_round.zig");
const store_core = @import("../Store.zig");
const Key = ready.Key;
const count = testing.queryU64;
const engineOf = testing.engineOf;
const sender: protocol.Birth = .{ .ref = "aaaaaa".*, .id = 41 };
const vacant: protocol.Birth = .{ .ref = "bbbbbb".*, .id = 42 };

fn installed(storage: *Store) !protocol.Birth {
    return installedNamed(storage, "target");
}

fn installedNamed(storage: *Store, name: []const u8) !protocol.Birth {
    const ref = try testing.configureTestSession(storage, name);
    return .{ .ref = ref.slice()[0..6].*, .id = try count(storage, "SELECT birth_id FROM session WHERE session_ref=?1", .{ref.slice()}) };
}

fn letter(pair: protocol.Pair, kind: protocol.Kind) mail.Letter {
    return .{ .pair = pair, .kind = kind, .value = .{ .small = .{ .bytes = "a\x00\xff" } } };
}

fn owed(pair: protocol.Pair) mail.Letter {
    return .{ .pair = pair, .kind = .owed, .value = .{ .small = .clear } };
}

const Send = struct {
    pub const Guards = error{CorruptStore};
    letters: []const mail.Letter,
    posts: mail.Posts = .{},
    sent: [ready.credit]protocol.Address = undefined,

    pub fn step(self: *Send, writer: anytype, _: u32) !fixtures.TestingAsk {
        for (self.letters, 0..) |item, i| self.sent[i] = try self.posts.add(writer, item);
        self.posts.post(writer);
        return .commit;
    }
};

fn postHeld(lane: *@import("../Store.zig").Lane, letters: []const mail.Letter) ![ready.credit]protocol.Address {
    return post(lane, letters);
}

fn post(lane: *@import("../Store.zig").Lane, letters: []const mail.Letter) ![ready.credit]protocol.Address {
    var send: Send = .{ .letters = letters };
    try transition.apply(lane, fixtures.TestingScript(Send), &send, .{});
    return send.sent;
}

const Hook = struct {
    staged: usize = 0,
    reply: bool = false,
    block: bool = false,
    lose_guard: ?u64 = null,
    secret: ?*const Private = null,
    parts: ?u64 = null,

    pub fn committed(_: *Hook, _: usize) void {}

    pub fn cleanupGone(_: *Hook, _: protocol.Kind) bool {
        return false;
    }

    pub fn decide(self: *Hook, envelope: mail.Envelope) !mail.Effect {
        if (self.block) return .blocked;
        if (envelope.value == .retained) {
            const found = envelope.value.retained;
            const retained = try found.value();
            switch (envelope.kind) {
                .create => {
                    const secret = self.secret.?;
                    try std.testing.expectEqual(secret.id, retained.content_id);
                    try std.testing.expect(found.metadata.private);
                    try std.testing.expectEqual(secret.value.length, retained.reference.bytes.length);
                    try std.testing.expectEqual(secret.value.digest, retained.reference.bytes.digest);
                },
                .input => {
                    try std.testing.expectEqual(self.parts.?, retained.content_id);
                    try std.testing.expect(!found.metadata.private);
                    try std.testing.expect(retained.reference == .parts);
                },
                else => return error.TestUnexpectedResult,
            }
        }
        if (envelope.kind == .event) try std.testing.expectEqualSlices(u8, "a\x00\xff", envelope.value.small.bytes);
        return .{ .apply = if (self.reply and envelope.kind != .reply) .{ .small = .clear } else null };
    }

    pub fn stage(self: *Hook, writer: anytype, batch: mail.Batch, _: ?mail.Stage) !mail.Stage {
        const applied = batch.items();
        self.staged += applied.len;
        if (self.lose_guard) |previous| {
            const address = &applied[0].address;
            writer.write(rsql.Write(.{
                .sql = "UPDATE session_received SET through_id=?1 WHERE target_ref=?2 AND target_birth=?3 AND sender_ref=?4 AND sender_birth=?5 AND through_id=?6",
                .Args = struct { next: u64, target: []const u8, target_birth: u64, sender_ref: []const u8, sender_birth: u64, previous: u64 },
                .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
            }), .{ .next = address.id, .target = &address.pair.to.ref, .target_birth = address.pair.to.id, .sender_ref = &address.pair.from.ref, .sender_birth = address.pair.from.id, .previous = previous });
        }
        return .done;
    }
};

fn receive(storage: *Store, hook: *Hook, keys: []const Key) !mail.Results {
    var scratch: mail.Scratch = undefined;
    return transition.apply(storage.testingLane(), mail.Receive(Hook), .{ .keys = keys, .hook = hook, .scratch = &scratch }, .{});
}

fn forget(storage: *Store, tokens: []const mail.DeliveryToken) !void {
    try transition.apply(storage.testingLane(), mail.Forget, tokens, .{});
}

fn drainMail(storage: *Store) !void {
    for (0..8) |_| if (!try storage.pollCapturedForTesting(null, .{})) return;
    return error.TestUnexpectedResult;
}

const RoundStage = mail_round.Stage;
const Stall = syncer.Syncer.Stall;
const parked_stages = [_]RoundStage{ .discover, .forget, .finish };
const ParkFault = enum { lost, redone };

fn holdSync(storage: *Store, stall: *Stall) void {
    storage.holdSyncForTesting(stall);
}

fn openAll(stalls: []Stall) void {
    for (stalls) |*stall| stall.open.set(std.testing.io);
}

fn unblock(stall: *Stall) void {
    stall.waiting.set(std.testing.io);
    stall.open.set(std.testing.io);
}

fn releaseWhenWaiting(io: std.Io, stall: *Stall) void {
    stall.waiting.waitUncancelable(io);
    stall.open.set(io);
}

fn releaseProof(storage: *Store, stall: *Stall) !void {
    stall.open.set(std.testing.io);
    try storage.settle();
}

fn expectParked(storage: *Store, stage: RoundStage) !*mail_round.Round {
    const self = storage.mailState();
    const round = mail_round.parkedRound(self) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(stage, round.stage);
    try std.testing.expect(round.proving);
    try std.testing.expectEqual(@as(usize, 0), self.testing.waits);
    try std.testing.expectEqual(@as(usize, 0), storage.queue().testing.locked_waits);
    return round;
}

fn expectPending(storage: *Store) !void {
    const passes = storage.testingAccessPasses().*;
    try std.testing.expect(!try storage.pollCapturedForTesting(null, .{}));
    try std.testing.expectEqual(passes, storage.testingAccessPasses().*);
}

fn expectUndelivered(storage: *Store, keys: u64) !void {
    try std.testing.expectEqual(keys, try count(storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
}

fn expectDelivered(storage: *Store, keys: u64) !void {
    try std.testing.expectEqual(@as(u64, 0), try count(storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
    try std.testing.expectEqual(keys, try count(storage, "SELECT count(*) FROM session_mail WHERE delivered IS NOT NULL", .{}));
}

fn drainParked(storage: *Store) !void {
    for (0..16) |_| {
        if (try storage.pollCapturedForTesting(null, .{})) continue;
        if (storage.mailState().parked == null) return;
        try storage.settle();
    }
    return error.TestUnexpectedResult;
}

fn reachPark(storage: *Store, stalls: *[3]Stall, index: usize, stage: RoundStage) !*mail_round.Round {
    holdSync(storage, &stalls[0]);
    try std.testing.expect(!try storage.pollCapturedForTesting(null, .{}));
    for (1..index + 1) |k| {
        try releaseProof(storage, &stalls[k - 1]);
        holdSync(storage, &stalls[k]);
        _ = try storage.pollCapturedForTesting(null, .{});
    }
    return expectParked(storage, stage);
}

fn expectStages(storage: *Store, stalls: *[3]Stall, keys: u64) !void {
    holdSync(storage, &stalls[0]);
    try std.testing.expect(!try storage.pollCapturedForTesting(null, .{}));
    for (parked_stages, 0..) |stage, index| {
        const round = try expectParked(storage, stage);
        try expectPending(storage);
        if (index > 0) try std.testing.expectEqual(@as(usize, @intCast(keys)), round.pass.count);
        if (index < 2) try expectUndelivered(storage, keys) else try expectDelivered(storage, keys);
        try releaseProof(storage, &stalls[index]);
        if (index + 1 < stalls.len) holdSync(storage, &stalls[index + 1]);
        _ = try storage.pollCapturedForTesting(null, .{});
    }
    try std.testing.expect(storage.mailState().parked == null);
    try drainParked(storage);
    try expectDelivered(storage, keys);
}

fn faultAt(case: *testing.Case, index: usize, stage: RoundStage, fault: ParkFault) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var stalls = [_]Stall{ .{}, .{}, .{} };
    defer openAll(&stalls);
    const live = try installed(&storage);
    storage.mailState().testing.park = true;
    const deferral = storage.queue().groupForTesting();
    defer deferral.end();
    _ = try post(storage.testingLane(), &.{owed(.{ .from = sender, .to = live })});
    _ = try reachPark(&storage, &stalls, index, stage);
    switch (fault) {
        .lost => {
            store_core.fence(&storage, error.CanonicalStorageFull) catch {};
            try std.testing.expect(try storage.pollCapturedForTesting(null, .{}));
            try std.testing.expect(storage.mailState().parked == null);
            try std.testing.expect(storage.mailState().notice_pending.load(.acquire));
            try std.testing.expectEqual(stage != .discover, storage.mailState().pairs.pending().queued);
        },
        .redone => {
            engineOf(storage.testingLane()).mysql.state.testing_drop = .before_commit;
            _ = try testing.configureTestSession(&storage, "redo-loss");
            try std.testing.expectError(error.StoreFenced, storage.closeGroup());
            try std.testing.expect(storage.redoPending());
            try std.testing.expect(!storage.isFenced());
            try std.testing.expect(try storage.pollCapturedForTesting(null, .{}));
            try std.testing.expect(storage.mailState().parked == null);
            try std.testing.expect(storage.mailState().notice_pending.load(.acquire));
            try std.testing.expectEqual(stage != .discover, storage.mailState().pairs.pending().queued);
            try expectPending(&storage);
            try expectUndelivered(&storage, 1);
            openAll(&stalls);
            try storage.finishRedo();
            try std.testing.expect(!storage.redoPending());
            try drainParked(&storage);
            try storage.settle();
            try expectDelivered(&storage, 1);
        },
    }
}

test "Session mail replays a lost token and forgets only the exact address before a sparse successor" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const pair: protocol.Pair = .{ .from = sender, .to = try installed(&storage) };
            const other: protocol.Pair = .{ .from = sender, .to = vacant };
            const sent = try post(storage.testingLane(), &.{ letter(pair, .event), letter(other, .input), letter(pair, .stop) });
            try std.testing.expect(sent[0].id < sent[1].id and sent[1].id < sent[2].id);
            const page = try transition.apply(storage.testingLane(), mail.Discover, null, .{});
            try std.testing.expectEqual(2, page.len);
            const keys = [_]Key{Key.of(pair)};
            var hook: Hook = .{ .reply = true };
            const first = (try receive(&storage, &hook, &keys))[0].delivered;
            try std.testing.expectEqual(sent[0], first.token.address);
            try std.testing.expect(first.replied);
            try storage.close();
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            const again = (try receive(&storage, &hook, &keys))[0].delivered;
            try std.testing.expectEqual(first.token, again.token);
            try std.testing.expect(!again.replied);
            try std.testing.expectEqual(1, hook.staged);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='reply'", .{}));
            var wrong: [5]mail.DeliveryToken = @splat(first.token);
            wrong[0].address.pair.from.id += 1;
            wrong[1].address.pair.to.id += 1;
            wrong[2].address.pair.from.ref = vacant.ref;
            wrong[3].address.pair.to.ref[0] ^= 1;
            wrong[4].address.id = sent[1].id;
            try forget(&storage, &wrong);
            try std.testing.expectEqual(4, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
            try forget(&storage, &.{ first.token, again.token });
            try forget(&storage, &.{first.token});
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered=1 AND outbox_id=?1", .{sent[0].id}));
            const next = (try receive(&storage, &hook, &keys))[0].delivered;
            try std.testing.expectEqual(sent[2], next.token.address);
            try std.testing.expectEqual(2, hook.staged);
            try std.testing.expectEqual(sent[2].id, try count(&storage, "SELECT through_id FROM session_received", .{}));
        }
    }.run);
}

test "Session mail gone sends only the required reverse reply and reused refs keep separate receipts" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            try testing.exec(&storage, "UPDATE store_lane SET birth_id_mark=7", .{});
            try testing.reloadIdentities(&storage);
            const live = try installed(&storage);
            try std.testing.expectEqual(8, live.id);
            const old: protocol.Pair = .{ .from = sender, .to = .{ .ref = live.ref, .id = 1 } };
            const now: protocol.Pair = .{ .from = sender, .to = live };
            const missing: protocol.Pair = .{ .from = live, .to = vacant };
            const sent = try post(storage.testingLane(), &.{ letter(old, .message), letter(now, .event), letter(missing, .ending) });
            var hook: Hook = .{};
            const keys = [_]Key{ Key.of(now), Key.of(missing) };
            const deliveries = try receive(&storage, &hook, &keys);
            try std.testing.expectEqual(0, hook.staged);
            try std.testing.expectEqual(sent[0], deliveries[0].delivered.token.address);
            try std.testing.expect(deliveries[0].delivered.replied);
            try std.testing.expect(!deliveries[1].delivered.replied);
            _ = try receive(&storage, &hook, &keys);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='reply' AND sender_birth=?1 AND target_birth=?2", .{ old.to.id, sender.id }));
            try std.testing.expectEqual(2, try count(&storage, "SELECT count(*) FROM session_received", .{}));
            try forget(&storage, &.{ deliveries[0].delivered.token, deliveries[1].delivered.token });
            const second = try receive(&storage, &hook, &keys);
            try std.testing.expectEqual(sent[1], second[0].delivered.token.address);
            try std.testing.expect(second[1] == .empty);
            try std.testing.expectEqual(1, hook.staged);
            try std.testing.expectEqual(3, try count(&storage, "SELECT count(*) FROM session_received", .{}));
        }
    }.run);
}

test "Session mail guard loss rolls back the whole cohort including its reverse post" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const pair: protocol.Pair = .{ .from = sender, .to = try installed(&storage) };
            const gone: protocol.Pair = .{ .from = sender, .to = vacant };
            const sent = try post(storage.testingLane(), &.{ letter(pair, .event), letter(pair, .event), letter(gone, .ending) });
            const keys = [_]Key{ Key.of(pair), Key.of(gone) };
            var hook: Hook = .{};
            const first = try receive(&storage, &hook, keys[0..1]);
            try forget(&storage, &.{first[0].delivered.token});
            hook = .{ .lose_guard = sent[0].id, .reply = true };
            try std.testing.expectError(error.SetCountMiss, receive(&storage, &hook, &keys));
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_received", .{}));
            try std.testing.expectEqual(sent[0].id, try count(&storage, "SELECT through_id FROM session_received", .{}));
            try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='reply'", .{}));
            hook = .{ .reply = true };
            const retry = try receive(&storage, &hook, &keys);
            try std.testing.expectEqual(sent[1], retry[0].delivered.token.address);
            try std.testing.expectEqual(sent[2], retry[1].delivered.token.address);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='reply'", .{}));
        }
    }.run);
}

pub const Driver = struct {
    storage: *Store,
    queue: ready.Ready = .init(1),
    hook: Hook = .{},

    pub fn discover(self: *Driver) !usize {
        var cursor: ?mail.Cursor = null;
        var total: usize = 0;
        while (true) {
            const page = try transition.apply(self.storage.testingLane(), mail.Discover, cursor, .{});
            for (page.keys[0..page.len]) |key| try self.queue.notice(std.testing.allocator, key);
            total += page.len;
            cursor = page.after orelse return total;
        }
    }

    fn poll(self: *Driver) !usize {
        return self.deliver(&self.hook, false, .{});
    }

    pub fn deliver(self: *Driver, hook: anytype, lose: bool, faults: @import("../Store.zig").Faults) !usize {
        const pass = self.queue.poll();
        const keys = pass.by_lane[0].slice();
        if (keys.len == 0) return 0;
        errdefer for (keys) |key| self.queue.finish(key, .retry);
        const Receive = mail.Receive(@TypeOf(hook.*));
        const Job = struct {
            fn commit(lane: *@import("../Store.zig").Lane, input: Receive.Input, initial: @TypeOf(hook.*), injected: @import("../Store.zig").Faults) !mail.Results {
                input.hook.* = initial;
                return transition.apply(lane, Receive, input, injected);
            }
        };
        var scratch: mail.Scratch = undefined;
        var tentative = hook.*;
        const results = try self.storage.queue().write(Job.commit, self.storage.testingLane(), .{ Receive.Input{ .keys = keys, .hook = &tentative, .scratch = &scratch }, hook.*, faults });
        hook.* = tentative;
        if (lose) {
            for (keys) |key| self.queue.finish(key, .retry);
            return keys.len;
        }
        var tokens: [ready.credit]mail.DeliveryToken = undefined;
        var len: usize = 0;
        for (results[0..keys.len]) |result| if (result == .delivered) {
            const done = result.delivered;
            tokens[len] = done.token;
            len += 1;
            if (done.replied) try self.queue.notice(std.testing.allocator, Key.of(done.token.address.pair.reversed()));
        };
        try forget(self.storage, tokens[0..len]);
        for (keys, 0..) |key, slot| self.queue.finish(key, switch (results[slot]) {
            .blocked => .blocked,
            .empty => .empty,
            .delivered => .cleaned,
        });
        return keys.len;
    }
};

test "Session mail rests after empty scans until new mail commits" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const deferral = storage.queue().groupForTesting();
            defer deferral.end();
            try std.testing.expect(!try storage.pollCapturedForTesting(null, .{}));
            _ = try testing.configureTestSession(&storage, "unrelated");
            try storage.settle();
            const passes = storage.testingAccessPasses().*;
            try std.testing.expect(!try storage.pollCapturedForTesting(null, .{}));
            try std.testing.expectEqual(passes, storage.testingAccessPasses().*);
            _ = try post(storage.testingLane(), &.{letter(.{ .from = sender, .to = vacant }, .event)});
            try storage.settle();
            try std.testing.expect(try storage.pollCapturedForTesting(null, .{}));
            try storage.settle();
            try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
        }
    }.run);
}

test "Session mail idle poll ignores an unrelated commit without settling or sweeping" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const deferral = storage.queue().groupForTesting();
            defer deferral.end();
            try std.testing.expect(!try storage.pollCapturedForTesting(null, .{}));
            _ = try testing.configureTestSession(&storage, "unrelated");
            const passes = storage.testingAccessPasses().*;
            const settled = storage.settledGeneration();
            if (case.engine == .sqlite) try std.testing.expect(settled < storage.commitGeneration());
            try std.testing.expect(!try storage.pollCapturedForTesting(null, .{}));
            try std.testing.expectEqual(passes, storage.testingAccessPasses().*);
            try std.testing.expectEqual(settled, storage.settledGeneration());
        }
    }.run);
}

test "Session mail posted without a settle is delivered by the next poll" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            try std.testing.expect(!try storage.pollCapturedForTesting(null, .{}));
            _ = try post(storage.testingLane(), &.{letter(.{ .from = sender, .to = vacant }, .event)});
            if (case.engine == .sqlite) try std.testing.expect(storage.settledGeneration() < storage.commitGeneration());
            try std.testing.expect(try storage.pollCapturedForTesting(null, .{}));
            try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
        }
    }.run);
}

test "Session mail retries a blocked pair after an unrelated commit with no new mail" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const live = try installed(&storage);
            const deferral = storage.queue().groupForTesting();
            defer deferral.end();
            _ = try post(storage.testingLane(), &.{.{ .pair = .{ .from = sender, .to = live }, .kind = .reply, .value = .{ .small = .clear } }});
            try storage.settle();
            try drainMail(&storage);
            try storage.settle();
            try drainMail(&storage);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
            try drainMail(&storage);
            const before = storage.testingAccessPasses().*;
            try std.testing.expect(!try storage.pollCapturedForTesting(null, .{}));
            try std.testing.expectEqual(before, storage.testingAccessPasses().*);
            _ = try testing.configureTestSession(&storage, "unrelated");
            try storage.settle();
            const passes = storage.testingAccessPasses().*;
            _ = try storage.pollCapturedForTesting(null, .{});
            try std.testing.expect(passes != storage.testingAccessPasses().*);
            try drainMail(&storage);
            try storage.settle();
            try drainMail(&storage);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
        }
    }.run);
}

test "Session mail survives a lost inline commit reply after empty discovery" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            if (case.engine != .mysql or case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            try std.testing.expect(!try storage.pollCapturedForTesting(null, .{}));
            const state = storage.bindTo(&sender.ref).engineOf().mysql.state;
            state.testing_metrics = .{};
            state.testing_drop = .after_commit;
            const letters = [_]mail.Letter{letter(.{ .from = sender, .to = vacant }, .event)};
            _ = try storage.queue().write(postHeld, storage.bindTo(&sender.ref), .{&letters});
            try std.testing.expectEqual(1, state.testing_metrics.inline_commits);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
            try std.testing.expect(try storage.pollCapturedForTesting(null, .{}));
            try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
        }
    }.run);
}

test "Session mail cold poll spans index pages and a blocked self send resumes ahead of its own reply" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const live = try installed(&storage);
            const self: protocol.Pair = .{ .from = live, .to = live };
            var letters: [ready.credit]mail.Letter = undefined;
            for (&letters, 0..) |*item, i| {
                var target = vacant;
                target.ref[5] = @import("../../session_id.zig").alphabet[i];
                item.* = letter(.{ .from = sender, .to = target }, .input);
            }
            _ = try post(storage.testingLane(), &letters);
            _ = try post(storage.testingLane(), &.{ letter(self, .event), letter(self, .event) });
            var driver: Driver = .{ .storage = &storage, .hook = .{ .block = true } };
            defer driver.queue.deinit(std.testing.allocator);
            try std.testing.expectEqual(17, try driver.discover());
            try std.testing.expectEqual(ready.credit, try driver.poll());
            _ = try driver.poll();
            _ = try driver.poll();
            try std.testing.expectEqual(0, try driver.poll());
            try std.testing.expectEqual(2, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
            try std.testing.expectEqual(16, try count(&storage, "SELECT count(*) FROM session_received", .{}));
            driver.hook = .{ .reply = true };
            try driver.queue.notice(std.testing.allocator, Key.of(self));
            for (0..4) |_| try std.testing.expectEqual(1, try driver.poll());
            try std.testing.expectEqual(4, driver.hook.staged);
            try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
            try std.testing.expectEqual(17, try count(&storage, "SELECT count(*) FROM session_received", .{}));
            try std.testing.expectEqual(1, try driver.poll());
            try std.testing.expectEqual(0, try driver.poll());
        }
    }.run);
}

const content = @import("../domain/content.zig");
const Private = struct {
    pub const Guards = error{};
    bytes: []const u8,
    value: content.Import,
    id: u64 = undefined,

    pub fn step(self: *Private, r: anytype, ran: u32) !fixtures.TestingAsk {
        if (ran == 0) {
            content.lookup(r, &self.value);
            return .round;
        }
        self.id = try content.ContentCopy.saveBytes(r, &self.value, self.bytes) orelse return .round;
        return .commit;
    }
};

test "Session mail retains private bytes and multipart handles across post, receive and cleanup" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const target = try installed(&storage);
            try testing.submitTestMessageParts(&storage, &tmp, "parts", &target.ref, &.{ .{ .bytes = "one" }, .{ .bytes = "two" } });
            const parts = try count(&storage, "SELECT primary_content_id FROM command WHERE command_key='parts'", .{});
            const bytes: [4096]u8 = @splat('x');
            var secret: Private = .{ .bytes = &bytes, .value = .ofBytes(&bytes, true) };
            try transition.apply(storage.testingLane(), fixtures.TestingScript(Private), &secret, .{});
            const create: protocol.Pair = .{ .from = sender, .to = vacant };
            const input: protocol.Pair = .{ .from = sender, .to = target };
            _ = try post(storage.testingLane(), &.{
                .{ .pair = create, .kind = .create, .value = .{ .content = secret.id } },
                .{ .pair = input, .kind = .input, .value = .{ .content = parts } },
            });
            try std.testing.expectEqual(2, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND inline_value IS NULL AND content_id IS NOT NULL", .{}));
            var hook: Hook = .{ .secret = &secret, .parts = parts };
            const result = try receive(&storage, &hook, &.{ Key.of(create), Key.of(input) });
            try std.testing.expectEqual(2, hook.staged);
            try forget(&storage, &.{ result[0].delivered.token, result[1].delivered.token });
            try std.testing.expectEqual(2, try count(&storage, "SELECT count(*) FROM content WHERE content_id IN (?1,?2)", .{ secret.id, parts }));
        }
    }.run);
}

const Tree = @import("../domain/tree_mail.zig").Hook;

pub fn hop(storage: *Store, from: []const u8, to: []const u8, tree: *Tree, lose: bool) !void {
    var driver: Driver = .{ .storage = storage };
    defer driver.queue.deinit(std.testing.allocator);
    try driver.queue.notice(std.testing.allocator, .{ .sender = from[0..6].*, .target = to[0..6].* });
    try std.testing.expectEqual(1, try driver.deliver(tree, lose, .{}));
}

test "Session mail ending before clear, direct wake and quiet parent Stop across three levels" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]enum { answer, quiet, direct }{ .answer, .quiet, .direct }) |scenario| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const root = try testing.configureTestSession(&storage, "root");
                const parent = try testing.configureTestSession(&storage, "parent");
                const child = try testing.configureTestSession(&storage, "child");
                try testing.attach(&storage, root.slice(), parent.slice());
                try testing.attach(&storage, parent.slice(), child.slice());
                const capture: @import("../domain/skills.zig").MessageCapture = .{ .bound = .{ .skills = &.{.{ .name = "example", .bytes = "bound at admission" }} } };
                var tree: Tree = .{ .captured = &capture };
                try testing.submitTestMessage(&storage, &tmp, "child-task", "child-task", child.slice(), "answer");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const sessions = [_][]const u8{ root.slice(), parent.slice(), child.slice() };
                const compare = @import("obligation.zig").expectOracleAgrees;
                try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session WHERE obligation_since IS NOT NULL", .{}));
                try hop(&storage, child.slice(), parent.slice(), &tree, false);
                try hop(&storage, parent.slice(), root.slice(), &tree, false);
                try compare(&storage, &sessions, "initial busy");
                if (scenario == .answer) {
                    try testing.settleItemsForTesting(&storage, &tmp, model, &.{"{\"type\":\"message\",\"id\":\"answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"saved answer\"}]}"}, "saved answer");
                } else {
                    const stop = try fixtures.completeSessionStop("stop", if (scenario == .quiet) root.slice() else child.slice());
                    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                    if (scenario == .quiet) {
                        try hop(&storage, root.slice(), parent.slice(), &tree, false);
                        try hop(&storage, parent.slice(), child.slice(), &tree, false);
                    }
                }
                try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail e JOIN session_mail o ON e.sender_ref=o.sender_ref AND o.outbox_id>e.outbox_id WHERE e.kind='ending' AND o.kind='owed'", .{}));
                try hop(&storage, child.slice(), parent.slice(), &tree, true);
                try hop(&storage, child.slice(), parent.slice(), &tree, false);
                try hop(&storage, child.slice(), parent.slice(), &tree, false);
                for (0..3) |_| {
                    if (try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND target_ref=?1", .{root.slice()}) == 0) break;
                    try hop(&storage, parent.slice(), root.slice(), &tree, false);
                }
                const wakes: u64 = @intFromBool(scenario != .quiet);
                try std.testing.expectEqual(wakes, try count(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{parent.slice()}));
                try std.testing.expectEqual(wakes, try count(&storage, "SELECT count(*) FROM context_capture WHERE session_ref=?1 AND kind='skill'", .{parent.slice()}));
                try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{root.slice()}));
                try std.testing.expectEqual(2, try count(&storage, "SELECT count(*) FROM session_inbox WHERE source_ref=?1 AND source_id=?2 AND position IS NOT NULL", .{ child.slice(), model.turn_id }));
                try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
                try compare(&storage, &sessions, "after clear");
                var request: @import("../../protocol.zig").ActivityPage = .{ .kinds = .initMany(&.{.turn_ended}) };
                try request.session.set(root.slice());
                const page = try @import("../Store.zig").activityPageForTesting(&storage, request);
                try std.testing.expectEqual(1, page.count);
                const fact = page.items[0].value.turn_ended;
                try std.testing.expectEqualStrings(child.slice(), fact.session.slice());
                try std.testing.expectEqual(model.turn_id, fact.turn);
                try std.testing.expectEqual(model.operation_id, fact.operation);
            }
        }
    }.run);
}

test "Session mail input completes a positioned ending without repeating Activity" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try testing.configureTestSession(&storage, "input-parent");
            const child = try testing.configureTestSession(&storage, "input-child");
            try testing.attach(&storage, parent.slice(), child.slice());
            var tree: Tree = .{};
            try testing.answerTestTurn(&storage, &tmp, child.slice(), "input-task", &.{.{ .encoded = "answer", .decoded = "answer" }});
            try hop(&storage, child.slice(), parent.slice(), &tree, false);
            try testing.exec(&storage, "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position) SELECT 1000,?1,?2,'ending',turn_id,1 FROM turn WHERE session_ref=?2", .{ parent.slice(), child.slice() });
            try testing.exec(&storage, "UPDATE session_state SET next_position=2 WHERE session_ref=?1", .{parent.slice()});
            try testing.exec(&storage, "UPDATE session_mail SET kind='input' WHERE kind='ending'", .{});
            try hop(&storage, child.slice(), parent.slice(), &tree, true);
            try hop(&storage, child.slice(), parent.slice(), &tree, false);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_inbox WHERE position=1", .{}));
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{parent.slice()}));
            try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='event'", .{}));
        }
    }.run);
}

test "Session mail overlapping Stops cover wide and deep live edges and retire only the gone birth" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const root = try testing.configureTestSession(&storage, "stop-root");
            const relay = try testing.configureTestSession(&storage, "relay");
            const leaf = try testing.configureTestSession(&storage, "leaf");
            try testing.attach(&storage, root.slice(), relay.slice());
            try testing.attach(&storage, relay.slice(), leaf.slice());
            const root_birth = try count(&storage, "SELECT birth_id FROM session WHERE session_ref=?1", .{root.slice()});
            for (0..18) |i| {
                var name: [6]u8 = undefined;
                const id = if (i < 2) leaf.slice() else try std.fmt.bufPrint(&name, "9{d:0>5}", .{i});
                try testing.exec(&storage, "INSERT INTO session_child(sender_ref,sender_seq,child_ref,child_seq,retired) VALUES(?1,?2,?3,?4,?5)", .{ root.slice(), root_birth, id, @as(u64, 100 + i), @as(u64, @intFromBool(i == 17)) });
            }
            var tree: Tree = .{};
            for ([_][]const u8{ "first", "second" }) |key| {
                const stop = try fixtures.completeSessionStop(key, root.slice());
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                try std.testing.expect(storage.stopSession(&stop, .{}).accepted.replayed);
            }
            try std.testing.expectEqual(36, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='stop'", .{}));
            for (0..2) |_| try hop(&storage, root.slice(), relay.slice(), &tree, false);
            try std.testing.expectEqual(2, try count(&storage, "SELECT count(*) FROM session_mail a JOIN session_mail b ON a.inline_value=b.inline_value AND b.target_birth=100 WHERE a.sender_ref=?1", .{relay.slice()}));
            for (0..2) |_| try hop(&storage, relay.slice(), leaf.slice(), &tree, false);
            try std.testing.expectEqual(2, try count(&storage, "SELECT count(*) FROM command WHERE session_ref=?1 AND parent_caused=1", .{leaf.slice()}));
            const before_gone = storage.controlGeneration();
            try hop(&storage, root.slice(), leaf.slice(), &tree, true);
            try hop(&storage, root.slice(), leaf.slice(), &tree, false);
            try std.testing.expectEqual(before_gone, storage.controlGeneration());
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='reply'", .{}));
            try hop(&storage, leaf.slice(), root.slice(), &tree, true);
            try hop(&storage, leaf.slice(), root.slice(), &tree, false);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_child WHERE retired=1 AND child_seq=100 AND since IS NULL", .{}));
            try std.testing.expectEqual(2, try count(&storage, "SELECT count(*) FROM session_child WHERE retired=0 AND child_ref=?1", .{leaf.slice()}));
        }
    }.run);
}

fn sendNext(storage: *Store) !u64 {
    const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const message = try storage.decodeAgentMessage(arena.allocator(), input.session.slice(), input.arguments);
    return sendBody(storage, input.binding, message.id.slice(), message.text);
}

fn sendBody(storage: *Store, binding: @import("../domain/action.zig").ActionAttemptBinding, target: []const u8, text: []const u8) !u64 {
    const send = @import("../domain/command.zig").SendAgentMessage;
    const birth = try storage.targetBirth(target);
    const Job = struct {
        fn commit(lane: *@import("../Store.zig").Lane, args: send.Input) !send.Result {
            return transition.apply(lane, send, args, .{});
        }
    };
    const result = try storage.queue().write(Job.commit, storage.testingLane(), .{send.Input{ .target = target, .birth = birth, .binding = binding, .message = text }});
    return result.queued.id;
}

fn drain(storage: *Store, target: protocol.Birth, faults: @import("../Store.zig").Faults) !@import("../domain/tree_mail.zig").Drain.Result {
    const Drain = @import("../domain/tree_mail.zig").Drain;
    const Job = struct {
        fn commit(lane: *@import("../Store.zig").Lane, input: Drain.Input, inject: @import("../Store.zig").Faults) !Drain.Result {
            return transition.apply(lane, Drain, input, inject);
        }
    };
    return storage.queue().write(Job.commit, storage.testingLane(), .{ Drain.Input{ .target = target }, faults });
}

test "Session mail claimed Message reply completes archive while the child ending stays in custody" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            var opened = true;
            defer if (opened) storage.close() catch unreachable;
            const parent = try fixtures.configurePeerSender(&storage, "claim");
            const child = try testing.configureTestSession(&storage, "answer");
            try testing.attach(&storage, parent.slice(), child.slice());
            var tree: Tree = .{};
            try testing.answerTestTurn(&storage, &tmp, child.slice(), "answer-task", &.{.{ .encoded = "answer", .decoded = "answer" }});
            try hop(&storage, child.slice(), parent.slice(), &tree, false);
            _ = try fixtures.proposeMessageAgent(&storage, &tmp, parent.slice(), child.slice(), "work");
            const claim = try sendNext(&storage);
            try hop(&storage, parent.slice(), child.slice(), &tree, false);
            var archive: @import("../../protocol.zig").SessionArchiveCommand = .{ .archived = true };
            try archive.key.set("wait-for-claim");
            try archive.session.set(parent.slice());
            try std.testing.expectEqual(.pending, storage.archiveSession(&archive, .{}).accepted.completion);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail a JOIN session_mail b ON b.sender_ref=a.sender_ref AND b.target_ref=a.target_ref WHERE a.kind='ending' AND b.kind='reply' AND a.outbox_id<b.outbox_id", .{}));
            const target: protocol.Birth = .{ .ref = parent.slice()[0..6].*, .id = try count(&storage, "SELECT birth_id FROM session WHERE session_ref=?1", .{parent.slice()}) };
            const discoverResults = @import("../mail_round.zig").discoverResults;
            try std.testing.expectEqual(0, (try discoverResults(&storage, null)).len);
            try hop(&storage, child.slice(), parent.slice(), &tree, true);
            const retained = try discoverResults(&storage, null);
            try std.testing.expectEqual(1, retained.len);
            try std.testing.expectEqual(target, retained.targets[0]);
            try hop(&storage, child.slice(), parent.slice(), &tree, false);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM pending_child_result WHERE delivered IS NULL", .{}));
            try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_inbox", .{}));
            try std.testing.expectEqual(1, (try discoverResults(&storage, null)).len);
            try std.testing.expectEqual(.blocked, try drain(&storage, target, .{}));
            try hop(&storage, child.slice(), parent.slice(), &tree, false);
            try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_child WHERE since IS NOT NULL", .{}));
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM action_operation WHERE peer_outbox_id=?1 AND resolution_code IS NULL", .{claim}));
            try std.testing.expectEqual(.archiving, (try storage.inspectSessionForTesting(parent.slice())).archive_state);
            try testing.exec(&storage, "UPDATE session_child SET retired=1 WHERE child_ref=?1", .{child.slice()});
            try hop(&storage, child.slice(), parent.slice(), &tree, false);
            try std.testing.expectEqual(.archived, (try storage.inspectSessionForTesting(parent.slice())).archive_state);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session s JOIN pending_child_result p ON s.session_ref=p.target_ref AND s.obligation_since=p.since", .{}));
            const compared = try fixtures.compareWorkForTesting(&storage, parent.slice());
            try compared.status;
            try std.testing.expect(compared.staged.inputs.latest.?.stop_remaining);
            try std.testing.expectEqual(try count(&storage, "SELECT since FROM pending_child_result WHERE delivered IS NULL", .{}), compared.staged.inputs.owed_since.?);
            try std.testing.expectError(error.InjectedCommitFailure, drain(&storage, target, .{ .before_commit = true }));
            try storage.close();
            opened = false;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            opened = true;
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM pending_child_result WHERE delivered IS NULL", .{}));
            const page = try discoverResults(&storage, null);
            try std.testing.expectEqual(1, page.len);
            try std.testing.expectEqual(target, page.targets[0]);
            try testing.drainPeerMail(&storage);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM pending_child_result WHERE delivered=1", .{}));
            try std.testing.expectEqual(0, (try discoverResults(&storage, null)).len);
            try std.testing.expectEqual(.empty, try drain(&storage, target, .{}));
            try std.testing.expectEqual(.active, (try storage.inspectSessionForTesting(parent.slice())).archive_state);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_inbox WHERE target_ref=?1", .{parent.slice()}));
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1 AND turn_id IS NULL", .{parent.slice()}));
        }
    }.run);
}

test "Session mail Message to self or crossed uses ordinary replies and settles once" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]bool{ false, true }) |crossed| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const one = try fixtures.configurePeerSender(&storage, "one");
                const two = if (crossed) try fixtures.configurePeerSender(&storage, "two") else one;
                var tree: Tree = .{};
                _ = try fixtures.proposeMessageAgent(&storage, &tmp, one.slice(), two.slice(), "first");
                _ = try sendNext(&storage);
                if (crossed) {
                    _ = try fixtures.proposeMessageAgent(&storage, &tmp, two.slice(), one.slice(), "second");
                    _ = try sendNext(&storage);
                }
                for (0..2) |_| {
                    try hop(&storage, one.slice(), two.slice(), &tree, true);
                    try hop(&storage, one.slice(), two.slice(), &tree, false);
                    if (crossed) try hop(&storage, two.slice(), one.slice(), &tree, false);
                }
                const n: u64 = if (crossed) 2 else 1;
                try std.testing.expectEqual(n, try count(&storage, "SELECT count(*) FROM admission WHERE source_kind=2", .{}));
                try std.testing.expectEqual(n, try count(&storage, "SELECT count(*) FROM action_operation WHERE peer_outbox_id IS NOT NULL AND resolution_code='succeeded'", .{}));
                try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
            }
        }
    }.run);
}

test "Session mail Message answers occupied keys, failed skill and unavailable recipients without admission" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]enum { occupied, skill, replaced, missing_state }{ .occupied, .skill, .replaced, .missing_state }) |reason| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const one = try fixtures.configurePeerSender(&storage, "source");
                const two = try testing.configureTestSession(&storage, "destination");
                const binding = try fixtures.proposeMessageAgent(&storage, &tmp, one.slice(), two.slice(), "hello");
                const claim = try sendNext(&storage);
                const digest = @import("../../content_string.zig").digest;
                const failure: @import("../domain/skills.zig").MessageCapture = .{ .failed = .{ .skill = .{ .code = .skill_file_unavailable, .bytes = &@as([200]u8, @splat('x')) } } };
                var tree: Tree = .{ .captured = &failure };
                var buffer: [128]u8 = undefined;
                const key = try std.fmt.bufPrint(&buffer, "rui.core/message_agent/{d}", .{binding.action_id});
                switch (reason) {
                    .occupied => try testing.exec(&storage, "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq) VALUES(?1,2,?2,?3,1,'',0,0,1000000)", .{ key, two.slice(), testing.Blob{ .bytes = &digest("taken") } }),
                    .missing_state => try testing.handDelete(&storage, "DELETE FROM session_state WHERE session_ref=?1", .{two.slice()}),
                    .replaced => try testing.exec(&storage, "UPDATE session SET birth_id=birth_id+100 WHERE session_ref=?1", .{two.slice()}),
                    .skill => {},
                }
                try hop(&storage, one.slice(), two.slice(), &tree, true);
                tree.captured = null;
                try hop(&storage, one.slice(), two.slice(), &tree, false);
                try hop(&storage, two.slice(), one.slice(), &tree, false);
                try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{two.slice()}));
                try std.testing.expectEqual(@as(u64, @intFromBool(reason == .occupied)), try count(&storage, "SELECT count(*) FROM command WHERE command_key=?1 AND input_digest=?2", .{ key, testing.Blob{ .bytes = &digest("taken") } }));
                var text: [128]u8 = undefined;
                const expected = switch (reason) {
                    .occupied => "Rui could not send this Message: its command key is already taken. Nothing was sent.",
                    .skill => @as([120]u8, @splat('x')) ++ " Nothing was sent.",
                    .replaced, .missing_state => try std.fmt.bufPrint(&text, "No Session {s} in this Store; nothing was sent.", .{two.slice()}),
                };
                try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.peer_outbox_id=?1 AND a.resolution_code='failed' AND c.digest=?2", .{ claim, testing.Blob{ .bytes = &digest(expected) } }));
                try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
            }
        }
    }.run);
}

test "Session mail approval survives origin replacement and positions history without waking either ancestor" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const root = try testing.configureTestSession(&storage, "approval-root");
            const parent = try testing.configureTestSession(&storage, "approval-parent");
            const child = try fixtures.configureTestSessionAsk(&storage, "approval-child");
            try testing.attach(&storage, root.slice(), parent.slice());
            try testing.attach(&storage, parent.slice(), child.slice());
            var tree: Tree = .{};
            try testing.submitTestMessage(&storage, &tmp, "approval-input", "approval-input", child.slice(), "request");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try hop(&storage, child.slice(), parent.slice(), &tree, false);
            try hop(&storage, parent.slice(), root.slice(), &tree, false);
            try fixtures.settleTwoActionsForTesting(&storage, &tmp, binding, "approvals");
            try std.testing.expectEqual(2, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='approval'", .{}));
            try testing.exec(&storage, "UPDATE session SET birth_id=birth_id+100 WHERE session_ref=?1", .{child.slice()});
            for (0..2) |_| {
                try hop(&storage, child.slice(), parent.slice(), &tree, true);
                try hop(&storage, child.slice(), parent.slice(), &tree, false);
                try hop(&storage, parent.slice(), root.slice(), &tree, false);
            }
            try std.testing.expectEqual(4, try count(&storage, "SELECT count(*) FROM session_inbox WHERE kind='approval' AND source_ref=?1 AND position IS NOT NULL", .{child.slice()}));
            try std.testing.expectEqual(2, try count(&storage, "SELECT count(*) FROM session_inbox a JOIN session_inbox b ON a.frame_content_id=b.frame_content_id AND a.source_id=b.source_id WHERE a.target_ref=?1 AND b.target_ref=?2", .{ parent.slice(), root.slice() }));
            try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM admission WHERE session_ref<>?1", .{child.slice()}));
            try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
            try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM action_operation WHERE authorized=1", .{}));
            try testing.exec(&storage, "UPDATE action_operation SET approval_position=NULL WHERE session_ref=?1", .{child.slice()});
            var request: @import("../../protocol.zig").ActivityPage = .{ .kinds = .initMany(&.{.approval_requested}) };
            try request.session.set(root.slice());
            const page = try @import("../Store.zig").activityPageForTesting(&storage, request);
            try std.testing.expectEqual(2, page.count);
            for (page.items[0..page.count]) |*item| {
                const fact = &item.value.approval_requested;
                try std.testing.expectEqualStrings(child.slice(), fact.session.slice());
                try std.testing.expectEqual(binding.operation_id, fact.operation);
                try std.testing.expect(fact.tool != null and fact.description != null);
            }
        }
    }.run);
}

pub fn measureMail(case: *testing.Case, meter: *fixtures.RoundMeter) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: Store = undefined;
    try testing.testingStore(case, &db, &tmp, std.testing.io);
    defer db.close() catch unreachable;
    const previous = meter.storage;
    meter.storage = &db;
    defer meter.storage = previous;
    const pair: protocol.Pair = .{ .from = sender, .to = try installed(&db) };
    _ = try post(db.testingLane(), &.{letter(pair, .event)});
    var hook: Hook = .{};
    try @import("../mail_pump.zig").measureForTesting(&db, meter, pair, &hook);
}

test "Session mail discovery and head lookup stay flat behind ten thousand delivered addresses" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var db: Store = undefined;
            try testing.testingStore(case, &db, &tmp, std.testing.io);
            defer db.close() catch unreachable;
            const pair: protocol.Pair = .{ .from = sender, .to = try installed(&db) };
            const first = (try post(db.testingLane(), &.{letter(pair, .event)}))[0];
            const baseline = try measure(case, &db, first);
            var hook: Hook = .{};
            const token = (try receive(&db, &hook, &.{Key.of(pair)}))[0].delivered.token;
            try forget(&db, &.{token});
            try testing.exec(&db, "INSERT INTO session_mail(sender_ref,sender_birth,target_ref,target_birth,outbox_id,kind,inline_value,delivered) " ++
                "WITH RECURSIVE digits(n) AS (SELECT 0 UNION ALL SELECT n+1 FROM digits WHERE n<99) " ++
                "SELECT m.sender_ref,m.sender_birth,m.target_ref,m.target_birth,m.outbox_id+1+a.n*100+b.n,m.kind,m.inline_value,1 " ++
                "FROM session_mail m CROSS JOIN digits a CROSS JOIN digits b WHERE m.outbox_id=?1", .{first.id});
            try @import("../Store.zig").reloadIdentitiesForTesting(db.testingLane());
            const last = (try post(db.testingLane(), &.{letter(pair, .event)}))[0];
            try std.testing.expect(last.id > first.id + 10_000);
            const large = try measure(case, &db, last);
            try std.testing.expect(baseline > 0 and large > 0 and large <= baseline + baseline / 10 + 2);
        }

        fn measure(case: *testing.Case, db: *Store, address: protocol.Address) !u64 {
            var counter: testing.ReadWork = .{};
            try counter.begin(case, db);
            errdefer counter.cancel();
            const page = try transition.apply(db.testingLane(), mail.Discover, null, .{});
            try std.testing.expectEqual(1, page.len);
            {
                const entry = try @import("../Store.zig").enterFixture(db.testingLane(), .none);
                defer entry.release();
                var reader: @import("../domain/reads.zig").EdgeReadAccess = .open(&entry);
                defer reader.deinit();
                var scratch: mail.Scratch = undefined;
                var facts: [1]?mail.Preview = .{null};
                try entry.finish(error{}, mail.preview(&reader, page.keys[0..1], &scratch, &facts));
                try std.testing.expect(facts[0].?.fresh);
                try std.testing.expectEqual(address.id, scratch.rows.slice()[0].outbox_id.get());
            }
            return counter.finish();
        }
    }.run);
}

test "Session mail suspends a fresh Message across queue and packet limits and claims it once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try @import("../mysql_testing.zig").openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    const session = try fixtures.configurePeerSender(&storage, "sender");
    const action = try fixtures.proposeMessageAgent(&storage, &tmp, session.slice(), session.slice(), "body");
    const text = try std.testing.allocator.alloc(u8, @import("../wire/mysql_connection.zig").batch_bytes / 2 + 1);
    defer std.testing.allocator.free(text);
    @memset(text, 'p');
    transition.Delay.watch(transition.Run(@import("../domain/command.zig").SendAgentMessage));
    defer _ = transition.Delay.stop();
    _ = try sendBody(&storage, action, session.slice(), text);
    try std.testing.expect(transition.Delay.stop() >= 12);
    try @import("content.zig").expectStoredBytes(&storage, text);
    try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='message'", .{}));
    var tree: Tree = .{};
    try hop(&storage, session.slice(), session.slice(), &tree, true);
    try hop(&storage, session.slice(), session.slice(), &tree, false);
    try hop(&storage, session.slice(), session.slice(), &tree, false);
    try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM admission WHERE source_kind=2", .{}));
    try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
}

fn peerOnHome(storage: *Store, home: u8, lanes: u8, prefix: []const u8) !wire_protocol.Bounded(wire_protocol.max_session_bytes) {
    var key: [64]u8 = undefined;
    for (0..64) |index| {
        const candidate = try fixtures.configurePeerSender(storage, try std.fmt.bufPrint(&key, "{s}-{d}", .{ prefix, index }));
        try std.testing.expect(candidate.slice().len >= change_ring.id_bytes);
        const id: change_ring.Id = candidate.slice()[0..change_ring.id_bytes].*;
        if (store_slice.home(&id, lanes) == home) return candidate;
    }
    return error.TestUnexpectedResult;
}

fn undelivered(storage: *Store) !u64 {
    return count(storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{});
}

fn inboxCount(storage: *Store, ref: []const u8) !u64 {
    return count(storage, "SELECT count(*) FROM session_inbox WHERE target_ref=?1", .{ref});
}

fn mailHomes(case: *testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const width: u8 = @intCast(storage.lanes().len);
    const parent = try peerOnHome(&storage, 0, width, "parent");
    const child = try testing.configureTestSessionHomedOn(&storage, if (width > 1) 1 else 0, width, "child");
    try testing.attach(&storage, parent.slice(), child.slice());
    try testing.answerTestTurn(&storage, &tmp, child.slice(), "answer-task", &.{.{ .encoded = "answer", .decoded = "answer" }});
    const binding = try fixtures.proposeMessageAgent(&storage, &tmp, parent.slice(), child.slice(), "work");
    const sent = try storage.sendAgentMessage(binding, child.slice(), .{});
    try std.testing.expect(sent == .queued);
    try std.testing.expectEqual(0, try inboxCount(&storage, child.slice()));
    try std.testing.expectEqual(0, try inboxCount(&storage, parent.slice()));
    try std.testing.expect(try undelivered(&storage) > 0);
    try testing.drainPeerMail(&storage);
    try std.testing.expectEqual(0, try undelivered(&storage));
    const child_inbox = try inboxCount(&storage, child.slice());
    const parent_inbox = try inboxCount(&storage, parent.slice());
    try std.testing.expect(child_inbox + parent_inbox > 0);
    try testing.drainPeerMail(&storage);
    try std.testing.expectEqual(0, try undelivered(&storage));
    try std.testing.expectEqual(child_inbox, try inboxCount(&storage, child.slice()));
    try std.testing.expectEqual(parent_inbox, try inboxCount(&storage, parent.slice()));
}

test "opening skips missing Session state while delivering mail to other recipients" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            const missing = try testing.configureTestSession(&storage, "missing");
            const healthy = try testing.configureTestSession(&storage, "healthy");
            const from = try fixtures.configurePeerSender(&storage, "sender");
            const first = try fixtures.proposeMessageAgentCalls(&storage, &tmp, from.slice(), &.{
                .{ .id = missing.slice(), .text = "one" },
                .{ .id = healthy.slice(), .text = "two" },
            });
            try std.testing.expect(try storage.sendAgentMessage(first, missing.slice(), .{}) == .queued);
            _ = try sendNext(&storage);
            try std.testing.expectEqual(2, try undelivered(&storage));
            try testing.handDelete(&storage, "DELETE FROM session_state WHERE session_ref=?1", .{missing.slice()});
            try storage.close();
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            try drainMail(&storage);
            const next = try storage.admitModelAttempt(.tool_continuation, .{}) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(first.turn_id, next.permit.binding.turn_id);
            try std.testing.expectEqual(0, try undelivered(&storage));
            try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{missing.slice()}));
            try std.testing.expectEqual(1, (try storage.inspectSessionForTesting(healthy.slice())).pending_messages);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "Session mail leaves out a damaged recipient and delivers to the others" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            inline for (.{
                "UPDATE session SET provider='' WHERE session_ref=?1",
                "UPDATE session_state SET detail='invalid' WHERE session_ref=?1",
                "UPDATE session_mail SET target_ref='bad-id' WHERE target_ref=?1",
                "UPDATE session_mail SET target_ref=?2 WHERE target_ref=?1",
                "UPDATE session_mail SET target_ref='0000000000000000000000000' WHERE target_ref=?1",
                "UPDATE session_mail SET kind='unknown' WHERE target_ref=?1",
            }) |damage| try check(case, damage);
        }

        fn check(case: *testing.Case, comptime damage: [:0]const u8) !void {
            errdefer std.debug.print("damage: {s}\n", .{damage});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            if (testing.refusesDamage(&storage, damage)) return;
            const damaged = try testing.configureTestSession(&storage, "damaged");
            const healthy = try testing.configureTestSession(&storage, "healthy");
            const from = try fixtures.configurePeerSender(&storage, "sender");
            const first = try fixtures.proposeMessageAgentCalls(&storage, &tmp, from.slice(), &.{
                .{ .id = damaged.slice(), .text = "one" },
                .{ .id = healthy.slice(), .text = "two" },
            });
            try std.testing.expect(try storage.sendAgentMessage(first, damaged.slice(), .{}) == .queued);
            _ = try sendNext(&storage);
            try std.testing.expectEqual(2, try undelivered(&storage));
            const arguments = if (comptime std.mem.indexOf(u8, damage, "?2") != null) .{ damaged.slice(), "\xff00000" } else .{damaged.slice()};
            try testing.handDelete(&storage, damage, arguments);
            try drainMail(&storage);
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectEqual(1, (try storage.inspectSessionForTesting(healthy.slice())).pending_messages);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND (kind='message' OR kind='unknown')", .{}));
            try std.testing.expect(!try storage.pollCapturedForTesting(null, .{}));
        }
    }.run);
}

test "Session mail leaves out a lost sender or a damaged message frame and delivers another sender's message" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]bool{ true, false }) |sender_lost| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const target = try testing.configureTestSession(&storage, "target");
                const healthy = try testing.configureTestSession(&storage, "healthy");
                var senders: [2]wire_protocol.Bounded(wire_protocol.max_session_bytes) = undefined;
                inline for (.{ "damaged-sender", "healthy-sender" }, .{ target, healthy }, &senders) |name, to, *source| {
                    source.* = try fixtures.configurePeerSender(&storage, name);
                    const first = try fixtures.proposeMessageAgentCalls(&storage, &tmp, source.slice(), &.{.{ .id = to.slice(), .text = "one" }});
                    try std.testing.expect(try storage.sendAgentMessage(first, to.slice(), .{}) == .queued);
                }
                try std.testing.expectEqual(2, try undelivered(&storage));
                if (sender_lost) {
                    try testing.handDelete(&storage, "DELETE FROM session WHERE session_ref=?1", .{senders[0].slice()});
                } else {
                    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                    defer arena.deinit();
                    const frame: @import("../domain/command.zig").MessagePost = .{ .binding = .{ .turn_id = 1, .parent_operation_id = 1, .action_id = 1 }, .content_id = 1, .length = std.math.maxInt(u64), .digest = @splat(0) };
                    try testing.handDelete(&storage, "UPDATE session_mail SET inline_value=?2 WHERE sender_ref=?1", .{ senders[0].slice(), testing.Blob{ .bytes = try @import("../domain/frozen_creation.zig").encode(arena.allocator(), &frame) } });
                }
                try drainMail(&storage);
                try std.testing.expect(!storage.isFenced());
                try std.testing.expectEqual(1, (try storage.inspectSessionForTesting(healthy.slice())).pending_messages);
            }
        }
    }.run);
}

test "a stop relayed to a chat whose waiting call has a damaged id is left out, and the other child still stops" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try testing.configureTestSession(&storage, "parent");
            const healthy = try testing.configureTestSession(&storage, "healthy");
            const damaged = try fixtures.configurePeerSender(&storage, "damaged");
            const first = try fixtures.proposeMessageAgentCalls(&storage, &tmp, damaged.slice(), &.{
                .{ .id = healthy.slice(), .text = "one" },
                .{ .id = healthy.slice(), .text = "two" },
            });
            for ([_][]const u8{ damaged.slice(), healthy.slice() }) |child| try testing.attach(&storage, parent.slice(), child);
            const damage = "UPDATE action_operation SET action_id=-1 WHERE action_id=?1";
            if (testing.refusesDamage(&storage, damage)) return;
            try testing.handDelete(&storage, damage, .{first.action_id});
            const stop = try fixtures.completeSessionStop("parent-stop", parent.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try drainMail(&storage);
            try std.testing.expect(!storage.isFenced());
            for ([_][]const u8{ damaged.slice(), healthy.slice() }, 0..) |child, stopped| {
                try std.testing.expectEqual(stopped, try count(&storage, "SELECT count(*) FROM command WHERE session_ref=?1 AND parent_caused=1", .{child}));
            }
        }
    }.run);
}

test "Session mail leaves out a recipient whose skill binding is damaged and delivers to the others" {
    try testing.forEachEngine(struct {
        var damaged_ref: change_ring.Id = undefined;

        fn bind(_: std.mem.Allocator, _: *Store, session: []const u8, _: Store.MailBinding) anyerror!?skills_domain.MessageCapture {
            if (std.mem.eql(u8, session, &damaged_ref)) return error.SessionDamaged;
            return null;
        }

        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const damaged = try testing.configureTestSession(&storage, "damaged");
            const healthy = try testing.configureTestSession(&storage, "healthy");
            const from = try fixtures.configurePeerSender(&storage, "sender");
            const first = try fixtures.proposeMessageAgentCalls(&storage, &tmp, from.slice(), &.{
                .{ .id = damaged.slice(), .text = "one" },
                .{ .id = healthy.slice(), .text = "two" },
            });
            try std.testing.expect(try storage.sendAgentMessage(first, damaged.slice(), .{}) == .queued);
            _ = try sendNext(&storage);
            damaged_ref = damaged.slice()[0..@sizeOf(change_ring.Id)].*;
            for (0..8) |_| {
                if (!try storage.pollMail(bind, .{})) break;
            } else return error.TestUnexpectedResult;
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectEqual(1, (try storage.inspectSessionForTesting(healthy.slice())).pending_messages);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='message'", .{}));
            try std.testing.expect(!try storage.pollMail(bind, .{}));
        }
    }.run);
}

test "held result discovery steps over a row without a birth" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const damage = "INSERT INTO pending_child_result(target_ref,target_birth,source_ref,source_birth,turn_id,order_id,kind,frame_content_id,since) VALUES(?1,0,?1,1,1,1,'ending',1,1)";
            if (testing.refusesDamage(&storage, damage)) return;
            const damaged = try testing.configureTestSession(&storage, "damaged");
            try testing.handDelete(&storage, damage, .{damaged.slice()});
            try std.testing.expectEqual(0, (try mail_round.discoverResults(&storage, null)).len);
            try drainMail(&storage);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "L1 T07a mail between chats on different lanes is delivered once" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            try mailHomes(case);
        }
    }.run);
}

const Recorded = struct {
    var parent: change_ring.Id = undefined;
    var parent_calls: usize = 0;
    var stored: usize = 0;
    var workspace: usize = 0;
    var reference: ?content_domain.ContentReference = null;
    var failures: usize = 0;
};

fn recordBinding(_: std.mem.Allocator, _: *Store, target: []const u8, binding: Store.MailBinding) anyerror!?skills_domain.MessageCapture {
    if (!std.mem.eql(u8, target, &Recorded.parent)) return null;
    Recorded.parent_calls += 1;
    switch (binding) {
        .workspace_only => Recorded.workspace += 1,
        .stored => |reference| {
            Recorded.stored += 1;
            Recorded.reference = reference;
        },
    }
    return null;
}

fn answerBindings(case: *testing.Case, cross: bool) !void {
    Recorded.parent_calls = 0;
    Recorded.stored = 0;
    Recorded.workspace = 0;
    Recorded.reference = null;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const width: u8 = @intCast(storage.lanes().len);
    const parent = try peerOnHome(&storage, 0, width, "parent");
    const child = try testing.configureTestSessionHomedOn(&storage, if (cross and width > 1) 1 else 0, width, "child");
    try testing.attach(&storage, parent.slice(), child.slice());
    try testing.answerTestTurn(&storage, &tmp, child.slice(), "answer-task", &.{.{ .encoded = "answer", .decoded = "answer" }});
    Recorded.parent = parent.slice()[0..change_ring.id_bytes].*;
    while (try storage.pollMail(recordBinding, .{})) {}
    try std.testing.expect(Recorded.parent_calls > 0);
    try std.testing.expectEqual(0, Recorded.workspace);
    try std.testing.expectEqual(Recorded.parent_calls, Recorded.stored);
    const reference = Recorded.reference orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(6, reference.length);
    try std.testing.expectEqualSlices(u8, &content_string.digest("answer"), &reference.digest);
    try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM admission a JOIN content c ON c.content_id=a.content_id WHERE a.session_ref=?1 AND c.digest=?2", .{ parent.slice(), testing.Blob{ .bytes = &content_string.digest("answer") } }));
}

test "L1 T07a a child's answer on another lane reaches its parent's mail binder as stored content" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            try answerBindings(case, true);
        }
    }.run);
}

test "L1 T07a a child's answer on the same lane reaches its parent's mail binder as stored content" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            try answerBindings(case, false);
        }
    }.run);
}

fn failOnceBinding(allocator: std.mem.Allocator, storage: *Store, target: []const u8, binding: Store.MailBinding) anyerror!?skills_domain.MessageCapture {
    if (Recorded.failures == 0 and std.mem.eql(u8, target, &Recorded.parent)) {
        Recorded.failures += 1;
        return error.OutOfMemory;
    }
    return recordBinding(allocator, storage, target, binding);
}

test "Session mail retries a held child result whose binder failed once, with no new mail" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            Recorded.parent_calls = 0;
            Recorded.stored = 0;
            Recorded.workspace = 0;
            Recorded.reference = null;
            Recorded.failures = 0;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try fixtures.configurePeerSender(&storage, "held");
            const child = try testing.configureTestSession(&storage, "held-answer");
            try testing.attach(&storage, parent.slice(), child.slice());
            var tree: Tree = .{};
            try testing.answerTestTurn(&storage, &tmp, child.slice(), "answer-task", &.{.{ .encoded = "answer", .decoded = "answer" }});
            try hop(&storage, child.slice(), parent.slice(), &tree, false);
            _ = try fixtures.proposeMessageAgent(&storage, &tmp, parent.slice(), child.slice(), "work");
            const claim = try sendNext(&storage);
            try hop(&storage, parent.slice(), child.slice(), &tree, false);
            var archive: @import("../../protocol.zig").SessionArchiveCommand = .{ .archived = true };
            try archive.key.set("held-retry");
            try archive.session.set(parent.slice());
            try std.testing.expectEqual(.pending, storage.archiveSession(&archive, .{}).accepted.completion);
            try hop(&storage, child.slice(), parent.slice(), &tree, true);
            try hop(&storage, child.slice(), parent.slice(), &tree, false);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM pending_child_result WHERE delivered IS NULL", .{}));
            const target: protocol.Birth = .{ .ref = parent.slice()[0..6].*, .id = try count(&storage, "SELECT birth_id FROM session WHERE session_ref=?1", .{parent.slice()}) };
            try std.testing.expectEqual(.blocked, try drain(&storage, target, .{}));
            try hop(&storage, child.slice(), parent.slice(), &tree, false);
            try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_child WHERE since IS NOT NULL", .{}));
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM action_operation WHERE peer_outbox_id=?1 AND resolution_code IS NULL", .{claim}));
            try std.testing.expectEqual(.archiving, (try storage.inspectSessionForTesting(parent.slice())).archive_state);
            try testing.exec(&storage, "UPDATE session_child SET retired=1 WHERE child_ref=?1", .{child.slice()});
            try hop(&storage, child.slice(), parent.slice(), &tree, false);
            try std.testing.expectEqual(.archived, (try storage.inspectSessionForTesting(parent.slice())).archive_state);
            Recorded.parent = parent.slice()[0..change_ring.id_bytes].*;
            var polls: usize = 0;
            while (polls < 64) : (polls += 1) {
                _ = storage.pollMail(failOnceBinding, .{}) catch |err| {
                    try std.testing.expectEqual(error.OutOfMemory, err);
                    break;
                };
            }
            try std.testing.expect(polls < 64);
            try std.testing.expectEqual(1, Recorded.failures);
            try std.testing.expectEqual(0, Recorded.parent_calls);
            _ = try storage.pollMail(failOnceBinding, .{});
            try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM pending_child_result WHERE delivered IS NULL", .{}));
            polls = 0;
            while (polls < 64 and try storage.pollMail(failOnceBinding, .{})) : (polls += 1) {}
            try std.testing.expect(polls < 64);
            try std.testing.expect(Recorded.parent_calls > 0);
            try std.testing.expectEqual(Recorded.parent_calls, Recorded.stored);
            try std.testing.expectEqual(0, Recorded.workspace);
            try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM pending_child_result WHERE delivered IS NULL", .{}));
        }
    }.run);
}

const Ref = @FieldType(command_reply.AcceptedConfiguration, "session");
const Binding = @typeInfo(@TypeOf(Store.startAgent)).@"fn".param_types[1].?;
const Kind = enum { configure, message, start_agent };
const wait_limit: std.Io.Duration = .fromSeconds(60);
const rounds_per_thread = 200;

fn childSpec(parent: []const u8) !wire_request.Configuration {
    var spec = try fixtures.testingAgentSpec(&.{}, "bypass");
    spec.parent.state = .value;
    try spec.parent.value.set(parent);
    spec.model.state = .value;
    try spec.model.value.set("model-a");
    return spec;
}

fn childCommand(key: []const u8, parent: []const u8) !wire_request.ConfigureCommand {
    var command: wire_request.ConfigureCommand = .{};
    try command.key.set(key);
    command.configuration = try childSpec(parent);
    return command;
}

fn parentSession(storage: *Store) !Ref {
    var workspace_buffer: [wire_protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try testing.canonicalCwd(std.testing.io, &workspace_buffer);
    var create = try testing.completeConfiguration("table-root", "", workspace, "model-a");
    create.configuration.tools = try .of(&.{"start_agent"});
    return (try storage.configure(&create, .{})).accepted.session;
}

const Creator = struct {
    const task = "read";
    const attached = true;
    const Outcome = struct { replayed: bool = false, session: Ref = .{} };
    const Reply = struct { tag: []const u8 = "", code: []const u8 = "", replayed: bool = false };

    storage: *Store,
    kind: Kind,
    key: []const u8,
    parent: Ref = .{},
    arena: std.heap.ArenaAllocator,
    configure_cmd: wire_request.ConfigureCommand = undefined,
    message_cmd: wire_request.MessageCommand = undefined,
    binding: Binding = undefined,
    start_spec: *wire_request.Configuration = undefined,
    outcome: Outcome = .{},
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,
    reply: Reply = .{},

    fn prepare(self: *Creator, tmp: *std.testing.TmpDir) !void {
        switch (self.kind) {
            .configure => self.configure_cmd = try childCommand(self.key, self.parent.slice()),
            .message => {
                self.message_cmd = .{ .configuration = try childSpec(self.parent.slice()) };
                try self.message_cmd.key.set(self.key);
                self.message_cmd.text = try fixtures.testingBytesContent(tmp, self.key, "hello");
            },
            .start_agent => try self.prepareStart(tmp),
        }
    }

    fn prepareStart(self: *Creator, tmp: *std.testing.TmpDir) !void {
        try testing.submitTestMessage(self.storage, tmp, "table-start", "start-key", self.parent.slice(), "start a child");
        const parent_model = (try self.storage.admitNextModelAttempt(.{})).?.permit.binding;
        try fixtures.settleCallsForTesting(self.storage, tmp, parent_model, "table-call", &.{.{
            .item_id = "table-item",
            .name = "start_agent",
            .encoded_call_id = "table-call",
            .decoded_call_id = "table-call",
            .encoded_arguments = "{}",
            .decoded_arguments = "{}",
        }});
        const action = (try self.storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
        self.binding = action.binding;
        self.start_spec = try self.arena.allocator().create(wire_request.Configuration);
        self.start_spec.* = .{};
        self.start_spec.model.state = .value;
        try self.start_spec.model.value.set("model-a");
    }

    fn run(self: *Creator) void {
        self.create() catch |err| {
            self.err = err;
        };
        self.done.store(true, .release);
    }

    fn reset(self: *Creator) void {
        self.done.store(false, .release);
        self.err = null;
        self.reply = .{};
    }

    fn create(self: *Creator) !void {
        switch (self.kind) {
            .configure => {
                const reply = try self.storage.configure(&self.configure_cmd, .{});
                switch (reply) {
                    .accepted => |accepted| try self.record(accepted.replayed, accepted.session),
                    .rejected => |rejected| self.reply = .{ .tag = "rejected", .code = @tagName(rejected.code), .replayed = rejected.replayed },
                    .infrastructure_failure => self.reply = .{ .tag = "infrastructure_failure" },
                    else => return error.NotAccepted,
                }
            },
            .message => {
                const reply = self.storage.submitMessageWithModel(&self.message_cmd, null, .{});
                switch (reply) {
                    .accepted => |accepted| try self.record(accepted.replayed, accepted.session),
                    .rejected => |rejected| self.reply = .{ .tag = "rejected", .code = @tagName(rejected.code), .replayed = rejected.replayed },
                    .infrastructure_failure => self.reply = .{ .tag = "infrastructure_failure" },
                    else => return error.NotAccepted,
                }
            },
            .start_agent => try self.startChild(),
        }
    }

    fn startChild(self: *Creator) !void {
        const started = try self.storage.startAgent(self.binding, self.parent.slice(), task, attached, self.start_spec, .{ .context = self, .call = onChild }, .{});
        if (started != .started) return error.NotStarted;
    }

    fn onChild(context: *anyopaque, admission: Store.MessageAdmission) void {
        const self: *Creator = @ptrCast(@alignCast(context));
        self.outcome.session.set(admission.session) catch unreachable;
    }

    fn record(self: *Creator, replayed: bool, session: Ref) !void {
        self.outcome = .{ .replayed = replayed };
        try self.outcome.session.set(session.slice());
    }

    fn deinit(self: *Creator) void {
        if (self.kind == .message) self.message_cmd.removeTemporaryContent(std.testing.io) catch unreachable;
        self.arena.deinit();
    }
};

const Rounds = struct {
    storage: *Store,
    tag: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,

    fn run(self: *Rounds) void {
        self.rounds() catch |err| {
            self.err = err;
        };
        self.done.store(true, .release);
    }

    fn rounds(self: *Rounds) !void {
        var workspace_buffer: [wire_protocol.max_workspace_bytes]u8 = undefined;
        const workspace = try testing.canonicalCwd(std.testing.io, &workspace_buffer);
        var key_buffer: [64]u8 = undefined;
        for (0..rounds_per_thread) |round| {
            const key = try std.fmt.bufPrint(&key_buffer, "{s}-{d}", .{ self.tag, round });
            var command = try testing.completeConfiguration(key, "", workspace, "model-a");
            switch (try self.storage.configure(&command, .{})) {
                .accepted => {},
                else => return error.NotAccepted,
            }
        }
    }
};

fn allSet(flags: []const *std.atomic.Value(bool)) bool {
    for (flags) |flag| if (!flag.load(.acquire)) return false;
    return true;
}

fn awaitDone(flags: []const *std.atomic.Value(bool)) !void {
    try poll.waitUntil(std.testing.io, poll.after(std.testing.io, wait_limit), flags, allSet);
}

fn expectCreated(storage: *Store, creator: *Creator, sessions: u64) !void {
    if (creator.err) |err| return err;
    try std.testing.expect(!creator.outcome.replayed);
    try std.testing.expectEqual(sessions, try count(storage, "SELECT count(*) FROM session", .{}));
    try std.testing.expectEqual(@as(u64, 1), try count(storage, "SELECT count(*) FROM session WHERE session_ref=?1", .{creator.outcome.session.slice()}));
}

fn settledSessionCount(storage: *Store) !u64 {
    try storage.settle();
    return count(storage, "SELECT count(*) FROM session", .{});
}

fn creatingCase(case: *testing.Case, kind: Kind, from_other_thread: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var creator: Creator = .{ .storage = &storage, .kind = kind, .key = "table-child", .arena = .init(std.testing.allocator) };
    defer creator.deinit();
    creator.parent = try parentSession(&storage);
    try creator.prepare(&tmp);
    const before = try settledSessionCount(&storage);
    if (from_other_thread) {
        const thread = try std.Thread.spawn(.{}, Creator.run, .{&creator});
        try awaitDone(&.{&creator.done});
        thread.join();
    } else {
        creator.run();
    }
    try storage.settle();
    try expectCreated(&storage, &creator, before + 1);
}

test "offline mail: a creating command on either caller creates one Session" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            inline for ([_]Kind{ .configure, .message, .start_agent }) |kind| {
                try creatingCase(case, kind, false);
                try creatingCase(case, kind, true);
            }
        }
    }.run);
}

test "Session mail parks each stage on its proof and resumes when the proof lands" {
    var case: testing.Case = .{ .engine = .sqlite };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingStore(&case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var stalls = [_]Stall{ .{}, .{}, .{} };
    defer openAll(&stalls);
    const live = try installed(&storage);
    storage.mailState().testing.park = true;
    const deferral = storage.queue().groupForTesting();
    defer deferral.end();
    _ = try post(storage.testingLane(), &.{owed(.{ .from = sender, .to = live })});
    try expectStages(&storage, &stalls, 1);
}

test "Session mail parks on each stage for every taken key" {
    var case: testing.Case = .{ .engine = .sqlite };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingStore(&case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var stalls = [_]Stall{ .{}, .{}, .{} };
    defer openAll(&stalls);
    const live = try installed(&storage);
    const second = try installedNamed(&storage, "target-two");
    storage.mailState().testing.park = true;
    const deferral = storage.queue().groupForTesting();
    defer deferral.end();
    _ = try post(storage.testingLane(), &.{ owed(.{ .from = sender, .to = live }), owed(.{ .from = vacant, .to = second }) });
    try expectStages(&storage, &stalls, 2);
}

test "Session mail marks delivery only after the receive proof is durable and finishes the key after the forget proof" {
    var case: testing.Case = .{ .engine = .sqlite };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingStore(&case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var stalls = [_]Stall{ .{}, .{}, .{} };
    defer openAll(&stalls);
    const live = try installed(&storage);
    storage.mailState().testing.park = true;
    const deferral = storage.queue().groupForTesting();
    defer deferral.end();
    _ = try post(storage.testingLane(), &.{owed(.{ .from = sender, .to = live })});
    const received = try reachPark(&storage, &stalls, 1, .forget);
    try expectUndelivered(&storage, 1);
    try std.testing.expectEqual(@as(usize, 1), received.pass.count);
    try releaseProof(&storage, &stalls[1]);
    holdSync(&storage, &stalls[2]);
    try std.testing.expect(!try storage.pollCapturedForTesting(null, .{}));
    const finishing = try expectParked(&storage, .finish);
    try expectDelivered(&storage, 1);
    try std.testing.expectEqual(@as(usize, 1), finishing.pass.count);
    try expectPending(&storage);
    openAll(&stalls);
    try drainParked(&storage);
    try expectDelivered(&storage, 1);
}

test "Session mail returns its taken keys when a parked proof is lost" {
    var case: testing.Case = .{ .engine = .sqlite };
    for (parked_stages, 0..) |stage, index| try faultAt(&case, index, stage, .lost);
}

test "Session mail redelivers after a parked proof is redone, exactly once" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            if (case.engine != .mysql or case.rerun) return;
            try faultAt(case, 0, .forget, .redone);
        }
    }.run);
}

test "Session mail poll without an owner returns only after its round is durable" {
    var case: testing.Case = .{ .engine = .sqlite };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingStore(&case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const live = try installed(&storage);
    try storage.settle();
    var stall: Stall = .{};
    const releaser = try std.Thread.spawn(.{}, releaseWhenWaiting, .{ std.testing.io, &stall });
    defer releaser.join();
    defer unblock(&stall);
    holdSync(&storage, &stall);
    {
        const deferral = storage.queue().groupForTesting();
        defer deferral.end();
        _ = try post(storage.testingLane(), &.{owed(.{ .from = sender, .to = live })});
    }
    _ = try storage.pollCapturedForTesting(null, .{});
    try std.testing.expect(storage.mailState().parked == null);
    try expectDelivered(&storage, 1);
}

test "Session mail waits in place when its parked round cannot be allocated" {
    var case: testing.Case = .{ .engine = .sqlite };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingStore(&case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const live = try installed(&storage);
    try storage.settle();
    var stall: Stall = .{};
    const releaser = try std.Thread.spawn(.{}, releaseWhenWaiting, .{ std.testing.io, &stall });
    defer releaser.join();
    defer unblock(&stall);
    storage.mailState().testing.park = true;
    const deferral = storage.queue().groupForTesting();
    defer deferral.end();
    mail_round.testing_fail_alloc = true;
    defer mail_round.testing_fail_alloc = false;
    holdSync(&storage, &stall);
    _ = try post(storage.testingLane(), &.{owed(.{ .from = sender, .to = live })});
    _ = try storage.pollCapturedForTesting(null, .{});
    try std.testing.expect(storage.mailState().parked == null);
    try std.testing.expect(storage.mailState().testing.waits > 0);
    try expectDelivered(&storage, 1);
}

test "Session mail finishes a parked round on explicit drain" {
    var case: testing.Case = .{ .engine = .sqlite };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingStore(&case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const live = try installed(&storage);
    try storage.settle();
    var stall: Stall = .{};
    const releaser = try std.Thread.spawn(.{}, releaseWhenWaiting, .{ std.testing.io, &stall });
    defer releaser.join();
    defer unblock(&stall);
    storage.mailState().testing.park = true;
    const deferral = storage.queue().groupForTesting();
    defer deferral.end();
    holdSync(&storage, &stall);
    _ = try post(storage.testingLane(), &.{owed(.{ .from = sender, .to = live })});
    try std.testing.expect(!try storage.pollCapturedForTesting(null, .{}));
    _ = try expectParked(&storage, .discover);
    try storage.finishParkedMail();
    try std.testing.expect(storage.mailState().parked == null);
    try expectDelivered(&storage, 1);
}

test "Session mail drains a parked round on every engine" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const live = try installed(&storage);
            storage.mailState().testing.park = true;
            const deferral = storage.queue().groupForTesting();
            defer deferral.end();
            _ = try post(storage.testingLane(), &.{owed(.{ .from = sender, .to = live })});
            try drainParked(&storage);
            try storage.settle();
            try std.testing.expect(storage.mailState().parked == null);
            try std.testing.expectEqual(@as(usize, 0), storage.mailState().testing.waits);
            try expectDelivered(&storage, 1);
        }
    }.run);
}

test "offline mail: a replayed create answers its first Session and joiners share one" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try parentSession(&storage);
            const before = try settledSessionCount(&storage);
            var first: Creator = .{ .storage = &storage, .kind = .configure, .key = "replay-child", .parent = parent, .arena = .init(std.testing.allocator) };
            defer first.deinit();
            try first.prepare(&tmp);
            var again: Creator = .{ .storage = &storage, .kind = .configure, .key = "replay-child", .parent = parent, .arena = .init(std.testing.allocator) };
            defer again.deinit();
            try again.prepare(&tmp);
            var left: Creator = .{ .storage = &storage, .kind = .configure, .key = "join-child", .parent = parent, .arena = .init(std.testing.allocator) };
            defer left.deinit();
            try left.prepare(&tmp);
            var right: Creator = .{ .storage = &storage, .kind = .configure, .key = "join-child", .parent = parent, .arena = .init(std.testing.allocator) };
            defer right.deinit();
            try right.prepare(&tmp);

            first.run();
            try storage.settle();
            try expectCreated(&storage, &first, before + 1);

            const replay_thread = try std.Thread.spawn(.{}, Creator.run, .{&again});
            const left_thread = try std.Thread.spawn(.{}, Creator.run, .{&left});
            const right_thread = try std.Thread.spawn(.{}, Creator.run, .{&right});
            try awaitDone(&.{ &again.done, &left.done, &right.done });
            replay_thread.join();
            left_thread.join();
            right_thread.join();
            try storage.settle();

            if (again.err) |err| return err;
            try std.testing.expect(again.outcome.replayed);
            try std.testing.expectEqualStrings(first.outcome.session.slice(), again.outcome.session.slice());
            if (left.err) |err| return err;
            if (right.err) |err| return err;
            try std.testing.expectEqualStrings(left.outcome.session.slice(), right.outcome.session.slice());
            try std.testing.expectEqual(before + 2, try count(&storage, "SELECT count(*) FROM session", .{}));
        }
    }.run);
}

test "offline mail: two threads without an owner each finish 200 creates" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const before = try count(&storage, "SELECT count(*) FROM session", .{});
            var left: Rounds = .{ .storage = &storage, .tag = "left" };
            var right: Rounds = .{ .storage = &storage, .tag = "right" };
            const left_thread = try std.Thread.spawn(.{}, Rounds.run, .{&left});
            const right_thread = try std.Thread.spawn(.{}, Rounds.run, .{&right});
            try awaitDone(&.{ &left.done, &right.done });
            left_thread.join();
            right_thread.join();
            if (left.err) |err| return err;
            if (right.err) |err| return err;
            try std.testing.expectEqual(before + 2 * rounds_per_thread, try count(&storage, "SELECT count(*) FROM session", .{}));
        }
    }.run);
}

const Waiting = struct {
    storage: *Store,

    fn ready(self: Waiting) bool {
        return self.storage.mailState().owner.contendedForTesting();
    }
};

const Drainer = struct {
    storage: *Store,
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,

    fn run(self: *Drainer) void {
        drainMail(self.storage) catch |err| {
            self.err = err;
        };
        self.done.store(true, .release);
    }
};

test "offline mail: mail posted while another caller owns the pump is delivered after it" {
    var case: testing.Case = .{ .engine = .sqlite };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingStore(&case, &storage, &tmp, io);
    defer storage.close() catch unreachable;
    const live = try installed(&storage);
    var creator: Creator = .{ .storage = &storage, .kind = .configure, .key = "owned-child", .parent = try parentSession(&storage), .arena = .init(std.testing.allocator) };
    defer creator.deinit();
    try creator.prepare(&tmp);
    try drainMail(&storage);
    try storage.settle();
    var stall: Stall = .{};
    holdSync(&storage, &stall);
    const owner = try std.Thread.spawn(.{}, Creator.run, .{&creator});
    defer owner.join();
    defer stall.open.set(io);
    try poll.waitUntil(io, poll.after(io, wait_limit), Held{ .stall = &stall, .creator = &creator }, Held.ready);
    try std.testing.expect(!creator.done.load(.acquire));
    const mutex = &storage.mailState().owner.mutex;
    try std.testing.expect(mutex.tryLock());
    mutex.unlock(io);
    _ = try post(storage.testingLane(), &.{owed(.{ .from = sender, .to = live })});
    var drainer: Drainer = .{ .storage = &storage };
    const second = try std.Thread.spawn(.{}, Drainer.run, .{&drainer});
    defer second.join();
    defer stall.open.set(io);
    try poll.waitUntil(io, poll.after(io, wait_limit), Waiting{ .storage = &storage }, Waiting.ready);
    try std.testing.expect(!drainer.done.load(.acquire));
    stall.open.set(io);
    try awaitDone(&.{ &creator.done, &drainer.done });
    if (creator.err) |err| return err;
    if (drainer.err) |err| return err;
    try storage.settle();
    try std.testing.expectEqual(@as(u64, 0), try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
}

const Held = struct {
    stall: *syncer.Syncer.Stall,
    creator: *Creator,

    fn ready(self: Held) bool {
        return self.stall.waiting.isSet() or self.creator.done.load(.acquire);
    }
};

fn serveRefusal(creator: *Creator, stall: ?*syncer.Syncer.Stall) !void {
    const io = std.testing.io;
    const thread = try std.Thread.spawn(.{}, Creator.run, .{creator});
    defer thread.join();
    if (stall) |held| {
        defer held.open.set(io);
        try poll.waitUntil(io, poll.after(io, wait_limit), Held{ .stall = held, .creator = creator }, Held.ready);
        try std.testing.expect(!creator.done.load(.acquire));
        try std.testing.expect(held.waiting.isSet());
    }
}

fn firstRefusal(storage: *Store, creator: *Creator) !void {
    const deferral = storage.queue().groupForTesting();
    defer deferral.end();
    creator.run();
    if (creator.err) |err| return err;
    try std.testing.expectEqualStrings("rejected", creator.reply.tag);
    try std.testing.expect(!creator.reply.replayed);
}

fn expectReply(creator: *const Creator, tag: []const u8, code: []const u8, replayed: bool) !void {
    if (creator.err) |err| return err;
    try std.testing.expectEqualStrings(tag, creator.reply.tag);
    try std.testing.expectEqualStrings(code, creator.reply.code);
    try std.testing.expectEqual(replayed, creator.reply.replayed);
}

const Refusal = enum { plain, held, failed };

fn refusalCase(case: *testing.Case, kind: Kind, replay: bool, mode: Refusal) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var creator: Creator = .{ .storage = &storage, .kind = kind, .key = "refused-child", .arena = .init(std.testing.allocator) };
    defer creator.deinit();
    try creator.parent.set("zzzzzz");
    try creator.prepare(&tmp);
    if (replay) {
        try firstRefusal(&storage, &creator);
        creator.reset();
    }
    switch (mode) {
        .plain => {
            try serveRefusal(&creator, null);
            try expectReply(&creator, "rejected", "unknown_session", replay);
        },
        .held => {
            var stall: syncer.Syncer.Stall = .{};
            storage.syncerForTesting().testing_stall = &stall;
            defer storage.syncerForTesting().testing_stall = null;
            try serveRefusal(&creator, &stall);
            try expectReply(&creator, "rejected", "unknown_session", replay);
        },
        .failed => {
            var wal_fault: testing.TestingWalSyncFault = undefined;
            try wal_fault.arm(&storage);
            defer wal_fault.disarm();
            try serveRefusal(&creator, null);
            try expectReply(&creator, "infrastructure_failure", "", false);
        },
    }
}

test "offline mail: an observed refusal waits for its covering sync" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            if (case.engine != .sqlite) return;
            inline for ([_]Kind{ .configure, .message }) |kind| {
                inline for ([_]bool{ false, true }) |replay| try refusalCase(case, kind, replay, .held);
            }
        }
    }.run);
}

test "offline mail: an observed refusal is durable on every engine" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            inline for ([_]Kind{ .configure, .message }) |kind| {
                inline for ([_]bool{ false, true }) |replay| try refusalCase(case, kind, replay, .plain);
            }
        }
    }.run);
}

test "offline mail: an observed refusal reports a failed covering sync as an infrastructure failure" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            if (case.engine != .sqlite) return;
            inline for ([_]Kind{ .configure, .message }) |kind| {
                inline for ([_]bool{ false, true }) |replay| try refusalCase(case, kind, replay, .failed);
            }
        }
    }.run);
}

fn ownerAnswers(case: *testing.Case, kind: Kind) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var creator: Creator = .{ .storage = &storage, .kind = kind, .key = "owner-child", .arena = .init(std.testing.allocator) };
    defer creator.deinit();
    creator.parent = try parentSession(&storage);
    try creator.prepare(&tmp);
    const deferral = storage.queue().groupForTesting();
    defer deferral.end();
    const waits = storage.queue().testing.locked_waits;
    creator.run();
    if (creator.err) |err| return err;
    try std.testing.expectEqual(waits, storage.queue().testing.locked_waits);
    if (kind == .start_agent) return;
    creator.reset();
    creator.run();
    if (creator.err) |err| return err;
    try std.testing.expect(creator.outcome.replayed);
    try std.testing.expectEqual(waits, storage.queue().testing.locked_waits);
}

test "offline mail: a grouped command never waits under the Store lock" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            inline for ([_]Kind{ .configure, .message, .start_agent }) |kind| try ownerAnswers(case, kind);
        }
    }.run);
}

const MailDrop = @TypeOf(@as(@import("../engine/Mysql.zig").State, undefined).testing_drop);
const commit_losses = [_]MailDrop{ .before_commit, .after_commit };

const Independent = struct {
    const files: @import("../domain/mail_capture.zig").Files = .{ .directories = directories, .capture = capture };

    fn directories(_: std.mem.Allocator, _: std.Io, _: []const u8) ![]const []const u8 {
        return &.{};
    }

    fn capture(_: std.mem.Allocator, _: std.Io, _: []const @import("../../skills.zig").Entry, unseen: []const []const u8) !?skills_domain.MessageCapture {
        try std.testing.expectEqual(0, unseen.len);
        return null;
    }

    const Unit = @import("../lane_unit.zig").Unit;
    units: [2]Unit = undefined,
    loops: [2]mail_round.MailLoop = undefined,
    wakes: [2]@import("../../DispatchWake.zig") = @splat(.{}),

    fn attach(self: *Independent, db: *Store) void {
        for (&self.units, db.lanes(), &self.wakes) |*unit, *lane, *wake| {
            unit.* = .{ .lane = lane };
            unit.attach(wake.sender());
        }
        for (&self.loops, db.lanes()) |*loop, *lane| {
            loop.init(db, lane, .{}, files);
        }
    }

    fn detach(self: *Independent) void {
        for (&self.units) |*unit| unit.stop();
        for (&self.loops) |*loop| std.debug.assert(mail_round.MailLoop.drain(loop));
        for (&self.units) |*unit| unit.detach();
    }

    fn drive(self: *Independent, index: usize) !bool {
        return driveHome(&self.loops[index], &self.units[index]);
    }

    fn driveHome(loop: *mail_round.MailLoop, unit: *Unit) !bool {
        const moved = try mail_round.MailLoop.advance(loop);
        if (!unit.receive(false)) return moved;
        while (!unit.idle()) {
            if (unit.work == .mail) {
                const hop_job = unit.work.mail;
                try std.testing.expect(!hop_job.loan.returned());
                if (hop_job.work == .receive) try std.testing.expect(unit.lane.homes(&hop_job.work.receive.t.input.keys[0].target));
            }
            if (!unit.advance()) unit.awaitForTesting();
        }
        return true;
    }

    fn loseCommit(self: *Independent, unit: *Unit, drop: MailDrop, sibling_session: []const u8) !void {
        const loan = &unit.work.mail.loan;
        const state = engineOf(unit.lane).mysql.state;
        state.testing_drop = drop;
        state.testing_hold_recovery = true;
        defer state.testing_hold_recovery = false;
        while (unit.phase != .reclaiming) {
            try std.testing.expect(!unit.advance());
            if (unit.phase != .reclaiming) unit.awaitForTesting();
        }
        try std.testing.expectEqual(.none, state.testing_drop);
        const sibling = &self.units[1 - unit.lane.index];
        var probe: store_core.LaneLoan = .{ .kind = .proof };
        try std.testing.expect(try sibling.lane.enqueue(&probe, sibling_session, .fixture));
        try std.testing.expect(sibling.receive(false));
        try std.testing.expect(probe.returned() and !loan.returned());
        try probe.result;
    }

    fn sweep(self: *Independent) !bool {
        const first = try self.drive(0);
        return try self.drive(1) or first;
    }

    fn run(self: *Independent, creator: anytype) !void {
        const thread = try std.Thread.spawn(.{}, @TypeOf(creator.*).run, .{creator});
        defer thread.join();
        while (!creator.done.load(.acquire)) {
            if (!try self.sweep()) std.Thread.yield() catch {};
        }
        if (creator.err) |err| return err;
        while (try self.sweep()) {}
    }
};

const Listing = struct {
    const lists = @import("../../session_list.zig");
    db: *Store,
    disconnected: bool,
    request: lists.ListSessions = .{},
    heads: usize = 0,
    rows: usize = 0,
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror!void = error.NoReply,

    fn run(self: *Listing) void {
        defer self.done.store(true, .release);
        const pages = std.testing.allocator.create(@import("../domain/session_list_read.zig").Scratch) catch |err| {
            self.result = err;
            return;
        };
        defer std.testing.allocator.destroy(pages);
        self.result = self.db.readSessionList(&self.request, self, pages);
    }
    pub fn head(self: *Listing) !void {
        self.heads += 1;
    }
    pub fn row(self: *Listing, value: *const lists.Row) !void {
        if (self.disconnected) return error.Disconnected;
        try std.testing.expectEqual(self.db.settledGeneration(), value.read_version.generation);
        self.rows += 1;
    }
    pub fn archivedRow(_: *Listing, _: *const lists.ArchivedRow) !void {
        return error.WrongWindow;
    }
    pub fn tail(_: *Listing, _: lists.Tail) !void {}
};

test "store.mysql cross home overlapping lists release markers before a visitor disconnects" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: Store = undefined;
    try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = 2 });
    defer db.close() catch unreachable;
    _ = try testing.configureTestSessionHomedOn(&db, 0, 2, "list-one");
    _ = try testing.configureTestSessionHomedOn(&db, 1, 2, "list-two");
    const total = try settledSessionCount(&db);
    var homes: Independent = .{};
    homes.attach(&db);
    defer homes.detach();
    var first: Listing = .{ .db = &db, .disconnected = true };
    var second: Listing = .{ .db = &db, .disconnected = false };
    const a = try std.Thread.spawn(.{}, Listing.run, .{&first});
    defer a.join();
    const b = try std.Thread.spawn(.{}, Listing.run, .{&second});
    defer b.join();
    while (!first.done.load(.acquire) or !second.done.load(.acquire)) if (!try homes.sweep()) {
        std.Thread.yield() catch {};
    };
    while (try homes.sweep()) {}
    try std.testing.expectError(error.Disconnected, first.result);
    try second.result;
    try std.testing.expectEqual(@min(total, Listing.lists.session_list_page_size), second.rows);
    for (&homes.units) |*unit| try std.testing.expect(!unit.lane.snapshotHeld());
    try std.testing.expect(!db.isFenced());
}

test "store.mysql overlapping lists without attached units wait for each other" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: Store = undefined;
    try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = 2 });
    defer db.close() catch unreachable;
    _ = try testing.configureTestSessionHomedOn(&db, 0, 2, "list-one");
    const total = try settledSessionCount(&db);
    for (0..50) |_| {
        var listings: [2]Listing = @splat(.{ .db = &db, .disconnected = false });
        {
            const other = try std.Thread.spawn(.{}, Listing.run, .{&listings[1]});
            defer other.join();
            Listing.run(&listings[0]);
        }
        for (&listings) |*listing| {
            try listing.result;
            try std.testing.expectEqual(@min(total, Listing.lists.session_list_page_size), listing.rows);
        }
        for (db.lanes()) |*lane| try std.testing.expect(lane.unit == null and !lane.snapshotHeld());
    }
}

test "store.mysql cross home list of a damaged row leaves that chat out and keeps the Store open" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    for ([_]bool{ false, true }) |archived| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var db: Store = undefined;
        try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = 2 });
        defer db.close() catch unreachable;
        const session = try testing.configureTestSessionHomedOn(&db, 0, 2, "list-damaged");
        try testing.submitTestMessage(&db, &tmp, "list-damaged-input", "list-damaged-message", session.slice(), "question");
        if (archived) {
            var archive: @import("../../protocol.zig").SessionArchiveCommand = .{ .archived = true };
            try archive.key.set("list-damaged-archive");
            try archive.session.set(session.slice());
            try std.testing.expect(db.archiveSession(&archive, .{}) == .accepted);
        }
        if (archived)
            try testing.handDelete(&db, "DELETE FROM command WHERE command_seq=(SELECT archive_seq FROM session WHERE session_ref=?1)", .{session.slice()})
        else
            try testing.handDelete(&db, "UPDATE session SET parent_ref='bad-id' WHERE session_ref=?1", .{session.slice()});
        var homes: Independent = .{};
        homes.attach(&db);
        defer homes.detach();
        var listing: Listing = .{ .db = &db, .disconnected = false };
        if (archived) listing.request = .{ .archive = .archived, .window = .{ .cursor = .head, .rows = 5 } };
        {
            const thread = try std.Thread.spawn(.{}, Listing.run, .{&listing});
            defer thread.join();
            while (!listing.done.load(.acquire)) for (&homes.units) |*unit| {
                if (!unit.receive(false)) {
                    std.Thread.yield() catch {};
                    continue;
                }
                while (!unit.idle()) if (!unit.advance()) unit.awaitForTesting();
            };
        }
        try listing.result;
        try std.testing.expectEqual(1, listing.heads);
        try std.testing.expectEqual(0, listing.rows);
        try std.testing.expect(!db.isFenced());
    }
}

pub fn drainPeerWithReceiver(receiver: *Independent.Unit, wake: @import("../../DispatchWake.zig").Sender) !void {
    const db = receiver.lane.host;
    var other: Independent.Unit = .{ .lane = &db.lanes()[1 - receiver.lane.index] };
    other.attach(wake);
    var sender_loop: mail_round.MailLoop = undefined;
    sender_loop.init(db, other.lane, .{}, Independent.files);
    var receiver_loop: mail_round.MailLoop = undefined;
    receiver_loop.init(db, receiver.lane, .{}, Independent.files);
    defer {
        other.stop();
        std.debug.assert(sender_loop.drain());
        std.debug.assert(receiver_loop.drain());
        other.detach();
    }
    while (true) {
        const moved = try Independent.driveHome(&sender_loop, &other);
        if (!try Independent.driveHome(&receiver_loop, receiver) and !moved) break;
    }
}

test "store.mysql cross home child creation returns after reverse proof and replays one birth" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: Store = undefined;
    try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = 2 });
    defer db.close() catch unreachable;
    const parent = try parentSession(&db);
    var homes: Independent = .{};
    homes.attach(&db);
    var created: u64 = 0;
    {
        defer homes.detach();
        for (0..testing.homeDraws(2)) |i| {
            var key: [32]u8 = undefined;
            const cmd = try childCommand(try std.fmt.bufPrint(&key, "cross-child-{d}", .{i}), parent.slice());
            var first: Ref = .{};
            for ([_]bool{ false, true }) |replay| {
                var reply: @import("../domain/configuration.zig").ConfigureReply = undefined;
                var birth = configureBirth(&db, &cmd, &reply);
                try std.testing.expect(try birth.enqueue(&db));
                while (try homes.sweep()) {}
                try std.testing.expect(birth.loan.returned());
                try birth.loan.result;
                try std.testing.expectEqual(replay, reply.accepted.replayed);
                if (replay) try std.testing.expect(first.eql(reply.accepted.session.slice())) else first = reply.accepted.session;
            }
            created += 1;
            if (db.bindToRef(first.slice()) != db.bindToRef(parent.slice())) break;
        } else return error.NoRemoteChild;
    }
    try std.testing.expectEqual(created + 1, try settledSessionCount(&db));
    try expectUndelivered(&db, 0);
}

test "store.mysql cross home peer post precedes receipt and repeated discovery delivers once" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    try peerReceipt(.none);
}

test "store.mysql cross home mail receipt recovers commit loss while its sibling progresses" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    for (commit_losses) |drop| try peerReceipt(drop);
}

fn peerReceipt(drop: MailDrop) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: Store = undefined;
    try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = 2 });
    defer db.close() catch unreachable;
    const one = try peerOnHome(&db, 0, 2, "peer-one");
    const two = try testing.configureTestSessionHomedOn(&db, 1, 2, "peer-two");
    const other = try testing.configureTestSessionHomedOn(&db, 1, 2, "other-peer");
    const binding = try fixtures.proposeMessageAgent(&db, &tmp, one.slice(), two.slice(), "hello");
    var job: mail_round.Hop = .{ .work = .{ .send = .{ .t = .{ .input = .{ .binding = binding, .target = two.slice(), .birth = try db.targetBirth(two.slice()), .message = "hello" } } } } };
    var homes: Independent = .{};
    homes.attach(&db);
    {
        defer homes.detach();
        const posting = db.bindToRef(one.slice());
        const receiving = db.bindToRef(two.slice());
        const target = two.slice()[0..6].*;
        try std.testing.expect(try posting.enqueue(&job.loan, one.slice(), .fixture));
        try posting.orderRecovery(binding.session);
        try std.testing.expect(!posting.recoveryTurn(binding.session));
        while (try homes.drive(1)) {}
        try std.testing.expect(!job.loan.returned());
        try std.testing.expect(try homes.drive(0));
        try std.testing.expect(job.loan.returned());
        try job.loan.result;
        try std.testing.expect((try job.work.send.run.answer) == .queued);
        try std.testing.expect(posting.recoveryTurn(binding.session));
        while (try homes.drive(1)) {}
        try std.testing.expect(homes.loops[1].waiting and homes.loops[1].hop.loan.kind == .proof);
        try receiving.orderRecovery(target);
        while (try homes.sweep()) {}
        try std.testing.expect(receiving.recoveryTurn(target));
        posting.recovered(binding.session);
        try std.testing.expect(homes.loops[1].hop.work == .prepare and !homes.loops[1].hop.loan.returned());

        var probe: store_core.LaneLoan = .{ .kind = .proof };
        try std.testing.expect(try receiving.enqueue(&probe, other.slice(), .fixture));
        try std.testing.expect(try homes.drive(1));
        try std.testing.expect(probe.returned() and !homes.loops[1].hop.loan.returned());
        receiving.recovered(target);
        if (drop != .none) {
            const unit = &homes.units[1];
            try std.testing.expect(unit.receive(false));
            try homes.loseCommit(unit, drop, one.slice());
            while (!unit.idle()) if (!unit.advance()) {
                unit.awaitForTesting();
            };
            const receipt = &homes.loops[1].hop;
            try std.testing.expect(receipt.loan.returned() and receipt.work == .receive);
            try receipt.loan.result;
            try std.testing.expect((try receipt.work.receive.run.answer)[0] == .delivered);
        }
        while (try homes.sweep()) {}
        db.peerCommitted();
        while (try homes.sweep()) {}
    }
    try std.testing.expectEqual(1, try count(&db, "SELECT count(*) FROM admission WHERE source_kind=2", .{}));
    try std.testing.expectEqual(1, try count(&db, "SELECT count(*) FROM action_operation WHERE peer_outbox_id IS NOT NULL AND resolution_code='succeeded'", .{}));
    try expectUndelivered(&db, 0);
}

test "store.mysql cross home child result wakes its parent while another home is parked" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    for ([_]u8{ 1, 0 }) |source| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var db: Store = undefined;
        try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = 2 });
        defer db.close() catch unreachable;
        const parent = try peerOnHome(&db, 1, 2, "wake-parent");
        const child = try testing.configureTestSessionHomedOn(&db, source, 2, "wake-child");
        try testing.attach(&db, parent.slice(), child.slice());
        try testing.answerTestTurn(&db, &tmp, child.slice(), "answer-task", &.{.{ .encoded = "answer", .decoded = "answer" }});
        var homes: Independent = .{};
        homes.attach(&db);
        {
            defer homes.detach();
            while (try homes.drive(1)) {}
            if (source == 0) {
                try std.testing.expect(homes.loops[1].waiting and homes.loops[1].hop.loan.kind == .proof);
                while (try homes.sweep()) {}
            }
        }
        try std.testing.expectEqual(1, try count(&db, "SELECT count(*) FROM admission WHERE session_ref=?1", .{parent.slice()}));
        try expectUndelivered(&db, 0);
    }
}

test "store.mysql cross home relay reaches its leaf once after losing receipt notification" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: Store = undefined;
    try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = 2 });
    defer db.close() catch unreachable;
    const root = try testing.configureTestSessionHomedOn(&db, 0, 2, "root");
    const relay = try testing.configureTestSessionHomedOn(&db, 1, 2, "relay");
    const leaf = try testing.configureTestSessionHomedOn(&db, 0, 2, "leaf");
    try testing.attach(&db, root.slice(), relay.slice());
    try testing.attach(&db, relay.slice(), leaf.slice());
    const stop = try fixtures.completeSessionStop("relay-stop", root.slice());
    try std.testing.expect(db.stopSession(&stop, .{}) == .accepted);
    var homes: Independent = .{};
    homes.attach(&db);
    {
        defer homes.detach();
        while (try homes.sweep()) {
            if (homes.loops[1].waiting and homes.loops[1].hop.loan.kind == .mail and homes.loops[1].hop.work == .receive and homes.loops[1].hop.loan.returned()) break;
        } else return error.NoReceipt;
    }
    try std.testing.expectEqual(1, try count(&db, "SELECT count(*) FROM command WHERE session_ref=?1 AND parent_caused=1", .{relay.slice()}));
    homes.attach(&db);
    {
        defer homes.detach();
        while (try homes.sweep()) {}
    }
    for ([_][]const u8{ relay.slice(), leaf.slice() }) |target| try std.testing.expectEqual(1, try count(&db, "SELECT count(*) FROM command WHERE session_ref=?1 AND parent_caused=1", .{target}));
    try expectUndelivered(&db, 0);
}

test "store.mysql cross home guarded peer delivery refuses a replaced birth or failed capture" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    const Failure = struct {
        fn bind(_: std.mem.Allocator, _: std.Io, _: []const @import("../../skills.zig").Entry, _: []const []const u8) !?skills_domain.MessageCapture {
            return .{ .failed = .{ .skill = .{ .code = .skill_file_unavailable, .bytes = "capture unavailable" } } };
        }
    };
    for ([_]bool{ true, false }) |replace| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var db: Store = undefined;
        try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = 2 });
        defer db.close() catch unreachable;
        const one = try fixtures.configurePeerSender(&db, "peer-one");
        const two = try testing.configureTestSessionHomedOn(&db, 1 - db.bindToRef(one.slice()).index, 2, "peer-two");
        const binding = try fixtures.proposeMessageAgent(&db, &tmp, one.slice(), two.slice(), "hello");
        try std.testing.expect((try db.postAgentMessage(binding, two.slice(), "hello", .{})) == .queued);
        if (replace) try testing.exec(&db, "UPDATE session SET birth_id=birth_id+100 WHERE session_ref=?1", .{two.slice()});
        var homes: Independent = .{};
        homes.attach(&db);
        {
            defer homes.detach();
            if (!replace) homes.loops[db.bindToRef(two.slice()).index].files.capture = Failure.bind;
            while (try homes.sweep()) {}
        }
        try std.testing.expectEqual(0, try count(&db, "SELECT count(*) FROM admission WHERE session_ref=?1", .{two.slice()}));
        try std.testing.expectEqual(1, try count(&db, "SELECT count(*) FROM action_operation WHERE peer_outbox_id IS NOT NULL AND resolution_code='failed'", .{}));
        try expectUndelivered(&db, 0);
    }
}

test "store.mysql cross home start_agent releases the parent only after the reverse receipt" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    const commands = @import("../domain/command.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: Store = undefined;
    try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = 2 });
    defer db.close() catch unreachable;
    var creator: Creator = .{ .storage = &db, .kind = .start_agent, .key = "start-child", .arena = .init(std.testing.allocator) };
    defer creator.deinit();
    creator.parent = try parentSession(&db);
    try creator.prepare(&tmp);
    var key: [128]u8 = undefined;
    var buffer: [@import("../../tool_record.zig").HostToolSet.max_refusal_message_bytes]u8 = undefined;
    var birth: mail_round.Birth = .{
        .request = .{ .io = db.io, .parent = creator.binding.session, .key = commands.startAgentKey(&key, creator.binding.action_id), .source = .attached_agent, .digest = commands.startAgentDigest(&content_string.digest(Creator.task)) },
        .faults = .{},
        .command = .{ .agent = .{ .io = db.io, .served = db.servedSet(), .tools = db.hostTools(), .binding = creator.binding, .caller = creator.parent.slice(), .task = Creator.task, .attached = Creator.attached, .configuration = creator.start_spec, .committed = .{ .context = &creator, .call = Creator.onChild }, .initial_skills = null, .captured = null, .choice = null, .result_buffer = &buffer } },
    };
    var homes: Independent = .{};
    homes.attach(&db);
    {
        defer homes.detach();
        try std.testing.expect(try birth.enqueue(&db));
        var reverse = false;
        while (try homes.sweep()) {
            if (creator.outcome.session.len != 0 and !birth.loan.returned()) reverse = true;
        }
        try std.testing.expect(reverse and birth.loan.returned());
        try birth.loan.result;
        try std.testing.expect(birth.agent.? == .started);
    }
    try std.testing.expectEqual(1, try count(&db, "SELECT count(*) FROM admission WHERE session_ref=?1", .{creator.outcome.session.slice()}));
    try expectUndelivered(&db, 0);
}

test "store.mysql cross home discovery reads one bounded page per pass and stays idle" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: Store = undefined;
    try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = 2 });
    defer db.close() catch unreachable;
    const alphabet = @import("../../session_id.zig").alphabet;
    var letters: [ready.credit + 1]mail.Letter = undefined;
    var n: usize = 0;
    for (0..alphabet.len * alphabet.len) |i| {
        var remote = vacant;
        remote.ref[4] = alphabet[i / alphabet.len];
        remote.ref[5] = alphabet[i % alphabet.len];
        if (db.homeOf(&remote.ref) != 1) continue;
        letters[n] = owed(.{ .from = sender, .to = remote });
        n += 1;
        if (n == letters.len) break;
    }
    try std.testing.expectEqual(letters.len, n);
    const writer = db.bindTo(&sender.ref);
    _ = try post(writer, letters[0..ready.credit]);
    _ = try post(writer, letters[ready.credit..]);
    var homes: Independent = .{};
    homes.attach(&db);
    defer homes.detach();
    const loop = &homes.loops[0];
    var pages: usize = 0;
    var rows: usize = 0;
    var held: usize = 0;
    while (try homes.drive(0)) {
        if (!loop.waiting) continue;
        try std.testing.expect(loop.hop.loan.returned());
        try loop.hop.loan.result;
        switch (loop.hop.work) {
            .pairs => |*job| {
                const page = try job.run.answer;
                try std.testing.expect(page.len <= ready.credit);
                pages += 1;
                rows += page.len;
            },
            .held => held += 1,
            else => return error.ForeignDelivery,
        }
    }
    try std.testing.expectEqual(2, pages);
    try std.testing.expectEqual(letters.len, rows);
    try std.testing.expectEqual(1, held);
    for (0..100) |_| try std.testing.expect(!try homes.drive(0));
}

const birth_driver = @import("../mail_pump.zig");
const birth_commands = @import("../domain/command.zig");

fn configureBirth(db: *Store, cmd: *const wire_request.ConfigureCommand, reply: *command_reply.ConfigureReply) mail_round.Birth {
    return birth_driver.clientBirth(db, birth_commands.Configure, .{ .io = db.io, .served = db.servedSet(), .tools = db.hostTools(), .command = cmd, .preset = null, .initial_skills = null, .reload_capture = null, .allocator = std.testing.allocator, .committed = null, .reply = reply, .receipt = null }, .{}).?;
}

fn driveCreation(db: *Store, cmd: *const wire_request.ConfigureCommand, independent: bool) !command_reply.ConfigureReply {
    if (!independent) return db.configure(cmd, .{});
    var reply: command_reply.ConfigureReply = undefined;
    var birth = configureBirth(db, cmd, &reply);
    var homes: Independent = .{};
    homes.attach(db);
    defer homes.detach();
    try std.testing.expect(try birth.enqueue(db));
    while (try homes.sweep()) {}
    try std.testing.expect(birth.loan.returned());
    try birth.loan.result;
    return reply;
}

test "store.mysql cross home creation protocol replays, rejects and resumes a saved post through either driver" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    for ([_]bool{ false, true }) |independent| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var db: Store = undefined;
        try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = 2 });
        var opened = true;
        defer if (opened) db.close() catch unreachable;
        const parent = try parentSession(&db);
        const cmd = try childCommand("new-child", parent.slice());
        const first = try driveCreation(&db, &cmd, independent);
        const again = try driveCreation(&db, &cmd, independent);
        try std.testing.expect(!first.accepted.replayed and again.accepted.replayed);
        try std.testing.expect(first.accepted.session.eql(again.accepted.session.slice()));
        var rejected = try childCommand("rejected-child", parent.slice());
        rejected.reload_skills = true;
        for ([_]bool{ false, true }) |replay| {
            const answer = try driveCreation(&db, &rejected, independent);
            try std.testing.expect(answer == .rejected);
            try std.testing.expectEqual(replay, answer.rejected.replayed);
        }
        const interrupted = try childCommand("interrupted-child", parent.slice());
        var reply: command_reply.ConfigureReply = undefined;
        var birth = configureBirth(&db, &interrupted, &reply);
        var homes: Independent = .{};
        homes.attach(&db);
        {
            defer homes.detach();
            try std.testing.expect(try birth.enqueue(&db));
            try std.testing.expect(try homes.drive(db.homeOf(&birth.request.parent)));
            try std.testing.expect(!birth.loan.returned());
        }
        try std.testing.expectError(error.StoreFenced, birth.loan.result);
        try expectUndelivered(&db, 1);
        try db.close();
        opened = false;
        try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = if (independent) 2 else 1 });
        opened = true;
        const resumed = try driveCreation(&db, &interrupted, independent);
        try std.testing.expect(resumed == .accepted and resumed.accepted.replayed);
        try std.testing.expectEqual(3, try settledSessionCount(&db));
        try expectUndelivered(&db, 0);
    }
}

test "store.mysql cross home retrying child creation answers with the original child when the parent has missing state" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    for ([_]Kind{ .configure, .message }) |kind| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var db: Store = undefined;
        try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = 2 });
        var opened = true;
        defer if (opened) db.close() catch unreachable;
        const healthy = try testing.configureTestSession(&db, "healthy");
        var creator: Creator = .{ .storage = &db, .kind = kind, .key = "lost-answer", .parent = try parentSession(&db), .arena = .init(std.testing.allocator) };
        defer creator.deinit();
        try creator.prepare(&tmp);
        var configured: command_reply.ConfigureReply = undefined;
        var messaged: command_reply.MessageReply = undefined;
        var birth = if (kind == .configure) configureBirth(&db, &creator.configure_cmd, &configured) else birth_driver.clientBirth(&db, birth_commands.SubmitMessage, .{ .io = db.io, .served = db.servedSet(), .tools = db.hostTools(), .command = &creator.message_cmd, .committed = null, .initial_skills = null, .captured = null, .reply = &messaged, .receipt = null }, .{}).?;
        var homes: Independent = .{};
        homes.attach(&db);
        {
            defer homes.detach();
            try std.testing.expect(try birth.enqueue(&db));
            var index: usize = 0;
            while (try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='reply'", .{}) == 0) : (index += 1)
                _ = try homes.drive(index % 2);
            try std.testing.expect(!birth.loan.returned());
        }
        try std.testing.expectError(error.StoreFenced, birth.loan.result);
        try std.testing.expectEqual(1, try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='reply'", .{}));
        try testing.handDelete(&db, "DELETE FROM session_state WHERE session_ref=?1", .{creator.parent.slice()});
        try db.close();
        opened = false;
        try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = 2 });
        opened = true;
        var first: Ref = .{};
        for (0..2) |_| {
            if (kind == .configure) {
                const reply = try db.configure(&creator.configure_cmd, .{});
                try std.testing.expect(reply == .accepted and reply.accepted.replayed);
                if (first.len == 0) first = reply.accepted.session;
                try std.testing.expectEqualStrings(first.slice(), reply.accepted.session.slice());
            } else {
                const reply = db.submitMessageWithModel(&creator.message_cmd, null, .{});
                try std.testing.expect(reply == .accepted and reply.accepted.replayed);
                if (first.len == 0) first = reply.accepted.session;
                try std.testing.expectEqualStrings(first.slice(), reply.accepted.session.slice());
            }
        }
        try std.testing.expectEqual(3, try settledSessionCount(&db));
        try testing.drainPeerMail(&db);
        try expectUndelivered(&db, 0);
        try testing.submitTestMessage(&db, &tmp, "healthy-input", "healthy-message", healthy.slice(), "still works");
        try std.testing.expect((try db.dispatchWork(false, .fromFree(1, true))).message);
        try std.testing.expect(!db.isFenced());
    }
}

test "store.mysql cross home creation holds the key against Stop from selection through configure or Message reservation" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    for ([_]Kind{ .configure, .message }) |kind| try creationClaim(kind, .none);
}

test "store.mysql cross home child creation retains its key through commit loss and releases it after recovery" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    for ([_]Kind{ .configure, .message }) |kind| {
        for (commit_losses) |drop| try creationClaim(kind, drop);
    }
}

test "independent mail lanes drop mail to a deleted recipient, leave out a damaged one and deliver to the others" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    inline for (.{
        .{ "DELETE FROM session_state WHERE session_ref=?1", 0 },
        .{ "DELETE FROM session WHERE session_ref=?1", 0 },
        .{ "UPDATE session_mail SET target_ref='bad-id' WHERE target_ref=?1", 1 },
    }) |expected| {
        const damage, const undelivered_mail = expected;
        errdefer std.debug.print("damage: {s}\n", .{damage});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var db: Store = undefined;
        try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = 2 });
        defer db.close() catch unreachable;
        const from = try peerOnHome(&db, 0, 2, "sender");
        const damaged = try testing.configureTestSessionHomedOn(&db, 1, 2, "damaged");
        const healthy = try testing.configureTestSessionHomedOn(&db, 1, 2, "healthy");
        const first = try fixtures.proposeMessageAgentCalls(&db, &tmp, from.slice(), &.{
            .{ .id = damaged.slice(), .text = "one" },
            .{ .id = healthy.slice(), .text = "two" },
        });
        try std.testing.expect(try db.sendAgentMessage(first, damaged.slice(), .{}) == .queued);
        _ = try sendNext(&db);
        try testing.handDelete(&db, damage, .{damaged.slice()});
        var homes: Independent = .{};
        homes.attach(&db);
        {
            defer homes.detach();
            var sweeps: usize = 0;
            while (try homes.sweep()) : (sweeps += 1) try std.testing.expect(sweeps < 1000);
        }
        try std.testing.expect(!db.isFenced());
        try std.testing.expectEqual(1, try testing.queryU64(&db, "SELECT count(*) FROM admission WHERE session_ref=?1 AND turn_id IS NULL", .{healthy.slice()}));
        try std.testing.expectEqual(undelivered_mail, try count(&db, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='message'", .{}));
    }
}

fn creationClaim(kind: Kind, drop: MailDrop) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: Store = undefined;
    try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = 2 });
    defer db.close() catch unreachable;
    const parent = try parentSession(&db);
    const owner = db.bindToRef(parent.slice());
    const other = try testing.configureTestSessionHomedOn(&db, 1 - owner.index, 2, "stop-on-other");
    var creator: Creator = .{ .storage = &db, .kind = kind, .key = "one-claim", .parent = parent, .arena = .init(std.testing.allocator) };
    defer creator.deinit();
    try creator.prepare(&tmp);
    var configure: command_reply.ConfigureReply = undefined;
    var message: command_reply.MessageReply = undefined;
    var birth = if (kind == .configure) configureBirth(&db, &creator.configure_cmd, &configure) else birth_driver.clientBirth(&db, birth_commands.SubmitMessage, .{ .io = db.io, .served = db.servedSet(), .tools = db.hostTools(), .command = &creator.message_cmd, .committed = null, .initial_skills = null, .captured = null, .reply = &message, .receipt = null }, .{}).?;
    const stop = try fixtures.completeSessionStop(creator.key, other.slice());
    var scratch: birth_commands.CancellationBatch = undefined;
    var contender: store_core.Mutation(birth_commands.StopSession) = .{ .input = .ofStop(&stop, &scratch), .faults = .{} };
    var homes: Independent = .{};
    homes.attach(&db);
    {
        defer homes.detach();
        try std.testing.expect(try birth.enqueue(&db));
        const loop = &homes.loops[owner.index];
        const unit = &homes.units[owner.index];
        try std.testing.expect(try mail_round.MailLoop.advance(loop));
        try std.testing.expect(unit.receive(false));
        while (loop.hop.work == .select) {
            try std.testing.expect(!unit.advance());
            if (loop.hop.work == .select) unit.awaitForTesting();
        }
        if (drop != .none) try homes.loseCommit(unit, drop, other.slice());
        const competing = db.bindToRef(other.slice());
        try std.testing.expect(try competing.enqueue(&contender.loan, other.slice(), .fixture));
        const started = homes.units[competing.index].receive(false);
        while (!unit.idle()) if (!unit.advance()) {
            unit.awaitForTesting();
        };
        try std.testing.expect(!started);
        try std.testing.expect(loop.hop.loan.returned());
        try loop.hop.loan.result;
        while (try homes.sweep()) {}
        try std.testing.expect(birth.loan.returned() and contender.loan.returned());
        try birth.loan.result;
        try contender.loan.result;
        try std.testing.expect(contender.reply == .conflict);
        try std.testing.expect(if (kind == .configure) configure == .accepted else message == .accepted);
        try std.testing.expect(!(if (kind == .configure) configure.accepted.replayed else message.accepted.replayed));
    }
    try std.testing.expectEqual(1, try count(&db, "SELECT count(*) FROM command WHERE command_key=?1", .{creator.key}));
    try std.testing.expectEqual(0, try count(&db, "SELECT count(*) FROM birth_reservation WHERE request_id IS NOT NULL", .{}));
    try expectUndelivered(&db, 0);
}

const Announced = struct {
    child: Ref = .{},
    calls: usize = 0,

    fn callback(self: *Announced) Store.MessageCommitted {
        return .{ .context = self, .call = record };
    }

    fn record(context: *anyopaque, admission: Store.MessageAdmission) void {
        const self: *Announced = @ptrCast(@alignCast(context));
        self.child.set(admission.session) catch unreachable;
        self.calls += 1;
    }
};

test "store.mysql cross home child creation is announced once at its installation proof before sender cleanup" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: Store = undefined;
    try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = 2 });
    defer db.close() catch unreachable;
    const parent = try parentSession(&db);
    const owner = db.bindToRef(parent.slice());
    var homes: Independent = .{};
    homes.attach(&db);
    defer homes.detach();
    for (0..testing.homeDraws(2)) |i| {
        var key: [32]u8 = undefined;
        var creator: Creator = .{ .storage = &db, .kind = .message, .key = try std.fmt.bufPrint(&key, "announced-child-{d}", .{i}), .parent = parent, .arena = .init(std.testing.allocator) };
        defer creator.deinit();
        try creator.prepare(&tmp);
        var child: Ref = .{};
        var announced: Announced = .{};
        for ([_]bool{ false, true }) |replay| {
            var answer: command_reply.MessageReply = undefined;
            var birth = birth_driver.clientBirth(&db, birth_commands.SubmitMessage, .{ .io = db.io, .served = db.servedSet(), .tools = db.hostTools(), .command = &creator.message_cmd, .committed = announced.callback(), .initial_skills = null, .captured = null, .reply = &answer, .receipt = null }, .{}).?;
            try std.testing.expect(try birth.enqueue(&db));
            if (!replay) {
                const loop = &homes.loops[owner.index];
                while (try homes.sweep()) {
                    if (!loop.waiting or !loop.hop.loan.returned() or loop.hop.work != .receive) continue;
                    try loop.hop.loan.result;
                    try std.testing.expect(!birth.loan.returned());
                    try child.set(&loop.key.?.target);
                    try std.testing.expectEqual(1, announced.calls);
                    try std.testing.expect(child.eql(announced.child.slice()));
                    break;
                } else return error.NoInstallation;
            }
            while (try homes.sweep()) {}
            try std.testing.expect(birth.loan.returned());
            try birth.loan.result;
            try std.testing.expectEqual(replay, answer.accepted.replayed);
            try std.testing.expect(child.eql(answer.accepted.session.slice()));
            try std.testing.expectEqual(1, announced.calls);
            if (db.bindToRef(child.slice()) == owner) break;
        }
        if (db.bindToRef(child.slice()) != owner) return;
    }
    return error.NoRemoteChild;
}

const Observer = struct {
    db: *Store,
    key: []const u8,
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,
    reply: store_core.Observed = undefined,

    fn run(self: *Observer) void {
        defer self.done.store(true, .release);
        self.db.observeCommand(self.key, null, &self.reply) catch |err| {
            self.err = err;
        };
    }
};

test "store.mysql cross home observation discovers the child by key and reads at its home" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var db: Store = undefined;
    try testing.openMysql(&db, &tmp, std.testing.io, .{ .lanes = 2 });
    defer db.close() catch unreachable;
    const parent = try parentSession(&db);
    var homes: Independent = .{};
    homes.attach(&db);
    defer homes.detach();
    var missing: Observer = .{ .db = &db, .key = "absent" };
    try homes.run(&missing);
    try std.testing.expect(missing.reply.full.observation.status == .absent);
    for ([_]Kind{ .configure, .message }) |kind| {
        var creator: Creator = .{ .storage = &db, .kind = kind, .key = @tagName(kind), .parent = parent, .arena = .init(std.testing.allocator) };
        defer creator.deinit();
        try creator.prepare(&tmp);
        try homes.run(&creator);
        var reader: Observer = .{ .db = &db, .key = creator.key };
        try homes.run(&reader);
        const full = &reader.reply.full;
        try std.testing.expect(full.observation.status == .accepted);
        try std.testing.expect(full.observation.target.eql(creator.outcome.session.slice()));
        try std.testing.expectEqualSlices(u8, creator.outcome.session.slice(), &full.token.?.session);
        if (kind == .message) try std.testing.expect(full.observation.kind.message.?.queue.?.state == .queued);
    }
}
