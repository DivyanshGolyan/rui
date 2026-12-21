const std = @import("std");
const builtin = @import("builtin");
const core = @import("Store.zig");
const Store = core.Store;
const Lane = core.Lane;
const transition = @import("transition.zig");
const ready = @import("mail_ready.zig");
const protocol = @import("session_mail.zig");
const mail = @import("domain/mail.zig");
const tree = @import("domain/tree_mail.zig");
const creation = @import("domain/creation_mail.zig");
const commands = @import("domain/command.zig");
const mail_seat = @import("mail_seat.zig");
const codec = @import("domain/frozen_creation.zig");
const content = @import("domain/content.zig");
const Capture = @import("domain/skills.zig").MessageCapture;
const Reader = @import("domain/reads.zig").EdgeReadAccess;
const Id = @import("../change_ring.zig").Id;
const alloc = std.heap.c_allocator;
const Binder = Store.Binder;

pub var testing_fail_alloc: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

pub const Stage = enum { idle, discover, select, deliver, forget, finish };

pub const Round = struct {
    start: bool,
    discovers: bool,
    bind: ?Binder,
    prepared: ?*const Capture,
    faults: core.Faults,
    stage: Stage = .idle,
    proving: bool = false,
    drained: bool = false,
    budget: usize = ready.credit,
    set: core.TicketSet = undefined,
    pass: ready.Pass = .{},
    expected: [ready.credit]?protocol.Address = @splat(null),
    work: Work = .{},
};

pub const Work = struct {
    outcomes: [ready.credit]ready.Outcome = @splat(.empty),
    served: [ready.credit]bool = @splat(false),
    tokens: [ready.credit]mail.DeliveryToken = undefined,
    count: usize = 0,
    create: creation.Hook = .{},

    fn record(self: *Work, slot: usize, result: mail.Settlement) void {
        self.served[slot] = true;
        self.outcomes[slot] = switch (result) {
            .empty => .empty,
            .blocked => .blocked,
            .changed => .retry,
            .delivered => |done| blk: {
                self.tokens[self.count] = done.token;
                self.count += 1;
                break :blk .cleaned;
            },
        };
    }

    pub const Reads = struct {
        arena: std.heap.ArenaAllocator,
        preview: [ready.credit]?mail.Preview = @splat(null),
        binding: [ready.credit]?Store.MailBinding = @splat(null),

        pub fn open() Reads {
            return .{ .arena = std.heap.ArenaAllocator.init(alloc) };
        }

        pub fn deinit(self: *Reads) void {
            self.arena.deinit();
        }

        pub fn addresses(self: *const Reads) [ready.credit]?protocol.Address {
            var out: [ready.credit]?protocol.Address = @splat(null);
            for (self.preview, &out) |maybe, *slot| slot.* = if (maybe) |head| head.address else null;
            return out;
        }

        pub const Proof = struct {
            expected: [ready.credit]?protocol.Address,
            set: core.TicketSet,
        };

        /// Takes the head proof for a completed read: the heads are read first,
        /// then the ticket that makes them durable. The only head-proof ticket.
        pub fn prove(self: *const Reads, db: *Store) !Proof {
            return .{ .expected = self.addresses(), .set = try db.durableTicket() };
        }
    };

    pub fn read(db: *Store, keys: []const ready.Key, base: usize, reads: *Reads) !bool {
        const scratch = try reads.arena.allocator().create(mail.Scratch);
        const preview = reads.preview[base..][0..keys.len];
        try db.queue().run(mailPreflightHeld, db.bindTo(&keys[0].target), .{ keys, scratch, preview, reads.binding[base..][0..keys.len], reads.arena.allocator() });
        for (preview) |maybe| if (maybe != null) return true;
        return false;
    }

    pub fn apply(self: *Work, db: *Store, keys: []const ready.Key, expected: []const ?protocol.Address, reads: *Reads, base: usize, bind: ?Binder, prepared: ?*const Capture, faults: core.Faults) !bool {
        var wrote = false;
        var edges: ready.Cohort = .{};
        var edge_expected: [ready.credit]protocol.Address = undefined;
        var slots: [ready.credit]usize = undefined;
        for (keys, expected, 0..) |key, maybe_want, i| {
            const slot = base + i;
            const want = maybe_want orelse continue;
            const head = reads.preview[slot] orelse {
                self.record(slot, .changed);
                continue;
            };
            if (!head.address.eql(want)) {
                self.record(slot, .changed);
                continue;
            }
            const one = keys[i..][0..1];
            const one_want = [_]protocol.Address{want};
            if (head.kind == .owed or (head.kind == .reply and head.value == .small and head.value.small == .gone)) {
                slots[edges.len] = slot;
                edge_expected[edges.len] = want;
                edges.keys[edges.len] = key;
                edges.len += 1;
            } else if (head.kind == .create or (head.kind == .reply and head.value == .small and head.value.small == .bytes and !commands.MessageDelivery.isReply(head.value.small.bytes))) {
                self.record(slot, (try receiveWrite(db, creation.Hook, one, &one_want, &self.create, faults))[0]);
                wrote = true;
            } else {
                const captured = if (bind != null and reads.binding[slot] != null) try bind.?(reads.arena.allocator(), db, &key.target, reads.binding[slot].?) else null;
                var hook: tree.Hook = .{ .served = db.servedSet(), .captured = if (captured) |*value| value else prepared };
                self.record(slot, (try receiveWrite(db, tree.Hook, one, &one_want, &hook, faults))[0]);
                wrote = true;
            }
        }
        if (edges.len != 0) {
            var hook: tree.Hook = .{};
            const results = try receiveWrite(db, tree.Hook, edges.slice(), edge_expected[0..edges.len], &hook, faults);
            for (slots[0..edges.len], 0..) |slot, index| self.record(slot, results[index]);
            wrote = true;
        }
        return wrote;
    }

    pub fn forget(self: *Work, db: *Store) !void {
        if (self.count == 0) return;
        try forgetWrite(db, self.tokens[0..self.count]);
    }

    pub fn headBlocked(self: *const Work) bool {
        return self.outcomes[0] == .blocked;
    }

    pub fn headMatches(self: *const Work, id: u64) bool {
        return self.count != 0 and self.tokens[0].address.id == id;
    }
};

pub fn advance(db: *Store, round: *Round, park: bool) !bool {
    return step(db, round, park) catch |err| {
        if (err == error.StoreFenced and db.redoPending() and db.queue().defers()) return false;
        return err;
    };
}

fn step(db: *Store, round: *Round, park: bool) !bool {
    errdefer abandon(db, round);
    while (true) {
        if (round.proving) {
            switch (db.ticketSetState(&round.set)) {
                .durable => round.proving = false,
                .lost, .redone => return restart(db, round),
                .pending => {
                    if (park and parkRound(db, round)) return false;
                    try wait(db);
                    continue;
                },
            }
        }
        switch (round.stage) {
            .idle => try enterStage(db, round, if (round.discovers) .discover else .select, db.commitGeneration() != db.settledGeneration()),
            .discover => try discover(db, round),
            .select => try select(db, round),
            .deliver => try deliver(db, round),
            .forget => try forget(db, round),
            .finish => return finish(db, round),
        }
    }
}

fn enterStage(db: *Store, round: *Round, next: Stage, prove: bool) !void {
    if (prove) {
        round.set = try db.durableTicket();
        round.proving = true;
    }
    round.stage = next;
}

fn discover(db: *Store, round: *Round) !void {
    const self = db.mailState();
    const generation = db.settledGeneration();
    if (round.start or self.cursor != null) {
        const page = try db.queue().run(discoverMailHeld, db.bind(), .{self.cursor});
        for (page.keys[0..page.len]) |key| try self.pairs.notice(alloc, key);
        self.cursor = page.after;
    }
    if (round.start or self.held != null) {
        if (round.start) self.results_waiting = false;
        const page = try discoverResults(db, self.held);
        const count = @min(page.len, ready.credit / 2);
        round.budget -= count;
        for (page.targets[0..count]) |target| {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const binding = if (round.bind != null) try db.queue().run(heldBindingHeld, db.bindTo(&target.ref), .{ target, arena.allocator() }) else null;
            const captured = if (binding) |value| try round.bind.?(arena.allocator(), db, &target.ref, value) else null;
            const result = try db.queue().write(drainResultHeld, db.bindTo(&target.ref), .{ target, if (captured) |*value| value else round.prepared, round.faults });
            if (result == .admitted) round.drained = true else self.results_waiting = true;
        }
        self.held = if (count < page.len) page.targets[count - 1].ref else page.after;
    }
    if (round.start) self.generation = generation;
    try enterStage(db, round, .select, false);
}

fn select(db: *Store, round: *Round) !void {
    const self = db.mailState();
    round.pass = self.pairs.takeUpTo(round.budget);
    var reads = Work.Reads.open();
    defer reads.deinit();
    if (!try readLanes(db, &round.pass, &reads)) return enterStage(db, round, .finish, round.drained);
    const proof = try reads.prove(db);
    round.expected = proof.expected;
    round.set = proof.set;
    round.proving = true;
    round.stage = .deliver;
    if (db.ticketSetState(&round.set) != .durable) return;
    round.proving = false;
    try applyPass(db, round, &reads, &round.expected);
}

fn readLanes(db: *Store, pass: *const ready.Pass, reads: *Work.Reads) !bool {
    var base: usize = 0;
    var found = false;
    for (0..db.lanes().len) |lane| {
        const keys = pass.lane(lane);
        if (keys.len == 0) continue;
        found = (try Work.read(db, keys, base, reads)) or found;
        base += keys.len;
    }
    return found;
}

fn deliver(db: *Store, round: *Round) !void {
    var reads = Work.Reads.open();
    defer reads.deinit();
    _ = try readLanes(db, &round.pass, &reads);
    try applyPass(db, round, &reads, &round.expected);
}

fn applyPass(db: *Store, round: *Round, reads: *Work.Reads, expected: []const ?protocol.Address) !void {
    var base: usize = 0;
    var wrote = false;
    for (0..db.lanes().len) |lane| {
        const keys = round.pass.lane(lane);
        if (keys.len == 0) continue;
        wrote = (try round.work.apply(db, keys, expected[base..][0..keys.len], reads, base, round.bind, round.prepared, round.faults)) or wrote;
        base += keys.len;
    }
    if (!wrote) return enterStage(db, round, .finish, false);
    try enterStage(db, round, if (round.work.count != 0) .forget else .finish, true);
}

fn forget(db: *Store, round: *Round) !void {
    try round.work.forget(db);
    try enterStage(db, round, .finish, true);
}

fn received(round: *const Round) bool {
    return switch (round.stage) {
        .forget => !round.proving,
        .finish => !round.proving or round.work.count != 0,
        .idle, .discover, .select, .deliver => false,
    };
}

fn finish(db: *Store, round: *Round) bool {
    const self = db.mailState();
    const more = round.drained or round.pass.count != 0 or self.cursor != null or self.held != null or self.notice_pending.load(.acquire);
    finishPass(db, round, true, false);
    release(db, round);
    return more;
}

fn finishPass(db: *Store, round: *Round, receipt: bool, failed: bool) void {
    const pairs = &db.mailState().pairs;
    var base: usize = 0;
    for (0..db.lanes().len) |lane| {
        const keys = round.pass.lane(lane);
        for (keys, base..) |key, slot| {
            const durable = receipt and (!failed or round.work.served[slot]);
            pairs.finish(key, if (durable) round.work.outcomes[slot] else .retry);
        }
        base += keys.len;
    }
    round.pass = .{};
}

fn abandon(db: *Store, round: *Round) void {
    finishPass(db, round, received(round), true);
    if (round.start) db.mailState().notice_pending.store(true, .release);
    release(db, round);
}

fn restart(db: *Store, round: *Round) bool {
    const self = db.mailState();
    finishPass(db, round, false, true);
    self.cursor = null;
    self.held = null;
    self.notice_pending.store(true, .release);
    release(db, round);
    return true;
}

fn wait(db: *Store) !void {
    mail_seat.noteWait(&db.mailState().seat);
    try db.settle();
}

fn parkRound(db: *Store, round: *Round) bool {
    const self = db.mailState();
    if (parkedRound(self) == round) return true;
    const heap = allocRound() catch return false;
    heap.* = round.*;
    self.parked = heap;
    return true;
}

fn allocRound() error{OutOfMemory}!*Round {
    if (comptime builtin.is_test) {
        if (testing_fail_alloc) return error.OutOfMemory;
    }
    return alloc.create(Round);
}

fn release(db: *Store, round: *Round) void {
    const self = db.mailState();
    if (parkedRound(self) != round) return;
    self.parked = null;
    alloc.destroy(round);
}

pub fn deliverWaiting(db: *Store, work: *Work, keys: []const ready.Key, faults: core.Faults) !void {
    var first = Work.Reads.open();
    defer first.deinit();
    _ = try Work.read(db, keys, 0, &first);
    const proof = try first.prove(db);
    var second = Work.Reads.open();
    defer second.deinit();
    var reads = &first;
    if (db.ticketSetState(&proof.set) != .durable) {
        try wait(db);
        _ = try Work.read(db, keys, 0, &second);
        reads = &second;
    }
    if (try work.apply(db, keys, proof.expected[0..keys.len], reads, 0, null, null, faults)) try wait(db);
    if (work.count != 0) {
        try work.forget(db);
        try wait(db);
    }
}

pub fn parkedRound(self: *core.MailState) ?*Round {
    const raw = self.parked orelse return null;
    return @ptrCast(@alignCast(raw));
}

pub fn finishParked(db: *Store) !void {
    const round = parkedRound(db.mailState()) orelse return;
    _ = try advance(db, round, false);
}

pub fn discoverMailHeld(lane: *Lane, cursor: ?ready.Key) !mail.Discover.Result {
    const empty = if (cursor == null) lane.emptyMail() else null;
    if (empty) |indexes| if (indexes.contains(.pairs)) return .{};
    const page = try transition.apply(lane, mail.Discover, cursor, .{});
    if (empty) |indexes| if (page.len == 0) indexes.insert(.pairs);
    return page;
}

fn discoverResultsHeld(lane: *Lane, cursor: ?Id) !tree.DiscoverHeld.Result {
    const empty = if (cursor == null) lane.emptyMail() else null;
    if (empty) |indexes| if (indexes.contains(.results)) return .{ .len = 0 };
    const page = try transition.apply(lane, tree.DiscoverHeld, cursor, .{});
    if (empty) |indexes| if (page.len == 0) indexes.insert(.results);
    return page;
}

pub fn discoverResults(self: *Store, cursor: ?Id) !tree.DiscoverHeld.Result {
    return self.queue().run(discoverResultsHeld, self.bind(), .{cursor});
}

pub fn drainResultHeld(lane: *Lane, target: protocol.Birth, captured: ?*const Capture, faults: core.Faults) !tree.Drain.Result {
    return transition.apply(lane, tree.Drain, .{ .target = target, .captured = captured }, faults);
}

pub fn heldBindingHeld(lane: *Lane, target: protocol.Birth, arena: std.mem.Allocator) !?Store.MailBinding {
    const entry = try core.enter(lane, .none);
    defer entry.release();
    var a: Reader = .open(&entry);
    defer a.deinit();
    var row: tree.held_head.Result = null;
    a.read(tree.held_head, .{ .target = &target.ref, .birth = target.id }, &row);
    try entry.finish(error{}, a.run());
    const found = row orelse return null;
    const field = (try content.Field.maybe(found, "c")) orelse return error.CorruptStore;
    if (field != .present) return error.CorruptStore;
    return entry.finish(error{}, resultBinding(&a, field.present, arena));
}

fn resultBinding(a: *Reader, handle: content.Field.Present, arena: std.mem.Allocator) !?Store.MailBinding {
    const meta = handle.metadata;
    if (!meta.private or meta.form != 0 or meta.byte_length == 0 or meta.byte_length > 2048) return error.CorruptStore;
    const bytes = try arena.alloc(u8, meta.byte_length);
    try a.readRaw(handle.content_id, 0, bytes);
    if (!std.mem.eql(u8, &@import("../content_string.zig").digest(bytes), &meta.digest)) return error.CorruptStore;
    const frame = try codec.decode(arena, bytes, commands.FrozenResult);
    const payload = try commands.endingPayload(&frame.facts);
    if (!payload.wakes) return null;
    const answer = payload.answer orelse return .workspace_only;
    var saved: content.Import = .{ .length = answer.length, .digest = answer.digest, .private = false };
    content.lookupAnyLane(a, &saved);
    try a.run();
    return if (saved.found != null) .{ .stored = answer } else .workspace_only;
}

pub fn mailPreflightHeld(lane: *Lane, keys: []const ready.Key, scratch: *mail.Scratch, out: []?mail.Preview, bindings: []?Store.MailBinding, arena: std.mem.Allocator) !void {
    const entry = try core.enter(lane, .none);
    defer entry.release();
    var a: Reader = .open(&entry);
    defer a.deinit();
    try entry.finish(error{}, mail.preview(&a, keys, scratch, out));
    for (out, bindings) |maybe, *binding| {
        const item = maybe orelse continue;
        if (!item.fresh) continue;
        switch (item.kind) {
            .message => {
                if (item.value != .small or item.value.small != .bytes) return error.CorruptStore;
                const request = try codec.decode(arena, item.value.small.bytes, commands.MessagePost);
                binding.* = .{ .stored = .{ .length = request.length, .digest = request.digest } };
            },
            .ending, .input => {
                if (item.value != .retained) return error.CorruptStore;
                binding.* = try entry.finish(error{}, resultBinding(&a, item.value.retained, arena));
            },
            else => {},
        }
    }
}

pub fn receiveWrite(db: *Store, comptime Hook: type, keys: []const ready.Key, expected: []const protocol.Address, hook: *Hook, faults: core.Faults) !mail.Results {
    const Receive = mail.Receive(Hook);
    const Job = struct {
        fn receiveMailHeld(lane: *Lane, input: Receive.Input, initial: Hook, inject: core.Faults) !mail.Results {
            input.hook.* = initial;
            return transition.apply(lane, Receive, input, inject);
        }
    };
    var scratch: mail.Scratch = undefined;
    return db.queue().write(Job.receiveMailHeld, db.bindTo(&keys[0].target), .{ Receive.Input{ .keys = keys, .expected = expected, .hook = hook, .scratch = &scratch }, hook.*, faults });
}

pub fn forgetMailHeld(lane: *Lane, tokens: []const mail.DeliveryToken) !void {
    return transition.apply(lane, mail.Forget, tokens, .{});
}

fn forgetWrite(db: *Store, tokens: []const mail.DeliveryToken) !void {
    var batch: [ready.credit]mail.DeliveryToken = undefined;
    var taken: [ready.credit]bool = @splat(false);
    for (tokens, 0..) |token, first| {
        if (taken[first]) continue;
        const lane = db.bindTo(&token.address.pair.from.ref);
        var len: usize = 0;
        for (tokens[first..], first..) |other, index| {
            if (taken[index] or db.bindTo(&other.address.pair.from.ref) != lane) continue;
            taken[index] = true;
            batch[len] = other;
            len += 1;
        }
        try db.queue().write(forgetMailHeld, lane, .{batch[0..len]});
    }
}
