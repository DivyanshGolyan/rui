const std = @import("std");
const EntryPoint = @import("entry_point.zig").EntryPoint;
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
const content = @import("domain/content.zig");
const capture = @import("domain/mail_capture.zig");
const Capture = @import("domain/skills.zig").MessageCapture;
const Reader = @import("domain/reads.zig").EdgeReadAccess;
const Id = @import("../change_ring.zig").Id;
const Ref = @import("../bounded.zig").Bounded(@import("../session_id.zig").bytes);
const alloc = std.heap.c_allocator;
const initUnfilled = @import("../heap_unfilled.zig").initUnfilled;
const Binder = Store.Binder;

pub var testing_fail_alloc: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

pub const Stage = enum { idle, discover, deliver, forget, finish };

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
    work: Work = .{},
};

const Route = enum { edge, child, peer };
fn classify(head: anytype) Route {
    if (head.kind == .owed or (head.kind == .reply and head.value == .small and head.value.small == .gone)) return .edge;
    if (head.kind == .create or (head.kind == .reply and head.value == .small and head.value.small == .bytes and !commands.MessageDelivery.isReply(head.value.small.bytes))) return .child;
    return .peer;
}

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
            .delivered => |done| blk: {
                self.tokens[self.count] = done.token;
                self.count += 1;
                break :blk .cleaned;
            },
        };
    }

    fn leaveOut(self: *Work, db: *Store, key: ready.Key, slot: usize) !void {
        try db.mailState().left.add(key);
        self.served[slot] = true;
        self.outcomes[slot] = .damaged;
    }

    fn write(self: *Work, db: *Store, comptime Hook: type, keys: []const ready.Key, slots: []const usize, hook: *Hook, faults: core.Faults) !void {
        const initial = hook.*;
        if (receiveWrite(db, Hook, keys, hook, faults)) |results| {
            for (slots, results[0..slots.len]) |slot, settled| self.record(slot, settled);
            return;
        } else |err| if (err != error.SessionDamaged) return err;
        if (keys.len == 1) return self.leaveOut(db, keys[0], slots[0]);
        for (keys, slots) |*one, slot| {
            hook.* = initial;
            if (receiveWrite(db, Hook, one[0..1], hook, faults)) |results| {
                self.record(slot, results[0]);
            } else |err| {
                if (err != error.SessionDamaged) return err;
                try self.leaveOut(db, one.*, slot);
            }
        }
    }

    pub fn receive(self: *Work, db: *Store, keys: []const ready.Key, base: usize, bind: ?Binder, prepared: ?*const Capture, faults: core.Faults) !bool {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var preview: [ready.credit]?mail.Preview = @splat(null);
        var bindings: [ready.credit]?Store.MailBinding = @splat(null);
        var routes: [ready.credit]?Route = @splat(null);
        const scratch = try arena.allocator().create(mail.Scratch);
        if (db.queue().run(mailPreflightHeld, db.bindTo(&keys[0].target), .{ keys, scratch, preview[0..keys.len], bindings[0..keys.len], arena.allocator() })) |_| {
            for (preview[0..keys.len], routes[0..keys.len]) |head, *route| route.* = if (head) |value| classify(value) else null;
        } else |err| {
            if (err != error.SessionDamaged) return err;
            for (0..keys.len) |i| {
                preview[i] = null;
                bindings[i] = null;
                if (keys.len == 1) {
                    try self.leaveOut(db, keys[0], base);
                    continue;
                }
                if (db.queue().run(mailPreflightHeld, db.bindTo(&keys[i].target), .{ keys[i..][0..1], scratch, preview[i..][0..1], bindings[i..][0..1], arena.allocator() })) |_| {
                    if (preview[i]) |value| routes[i] = classify(value);
                } else |single| {
                    if (single != error.SessionDamaged) return single;
                    try self.leaveOut(db, keys[i], base + i);
                }
            }
        }
        var wrote = false;
        var edges: ready.Cohort = .{};
        var slots: [ready.credit]usize = undefined;
        for (keys, 0..) |key, i| {
            const slot = base + i;
            const route = routes[i] orelse continue;
            const one = keys[i..][0..1];
            switch (route) {
                .edge => {
                    slots[edges.len] = slot;
                    edges.keys[edges.len] = key;
                    edges.len += 1;
                },
                .child => {
                    try self.write(db, creation.Hook, one, &.{slot}, &self.create, faults);
                    wrote = true;
                },
                .peer => {
                    const captured = if (bind != null and bindings[i] != null) bind.?(arena.allocator(), db, &key.target, bindings[i].?) catch |err| {
                        if (err != error.SessionDamaged) return err;
                        try self.leaveOut(db, key, slot);
                        continue;
                    } else null;
                    var hook: tree.Hook = .{ .served = db.servedSet(), .captured = if (captured) |*value| value else prepared };
                    try self.write(db, tree.Hook, one, &.{slot}, &hook, faults);
                    wrote = true;
                },
            }
        }
        if (edges.len != 0) {
            var hook: tree.Hook = .{};
            try self.write(db, tree.Hook, edges.slice(), slots[0..edges.len], &hook, faults);
            wrote = true;
        }
        return wrote;
    }

    pub fn delivered(self: *const Work) !@FieldType(Birth.Event, "delivered") {
        if (self.outcomes[0] == .blocked) return error.CorruptStore;
        if (self.outcomes[0] == .damaged) return error.SessionDamaged;
        return .{ .token = if (self.count == 0) null else self.tokens[0], .result = self.create.result };
    }

    pub fn forget(self: *Work, db: *Store) !void {
        if (self.count == 0) return;
        try forgetWrite(db, self.tokens[0..self.count]);
    }
};

pub fn advance(db: *Store, round: *Round, park: bool) !bool {
    return step(db, round, park) catch |err| {
        if (err == error.StoreFenced and db.redoPending() and db.queue().groupedForTesting()) return false;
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
            .idle => try enterStage(db, round, if (round.discovers) .discover else .deliver, db.commitGeneration() != db.settledGeneration()),
            .discover => try discover(db, round),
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

fn noteDrain(state: *core.MailState, result: tree.Drain.Result) bool {
    if (result == .blocked) state.results_waiting = true;
    return result == .admitted;
}

fn discover(db: *Store, round: *Round) !void {
    const self = db.mailState();
    const generation = db.settledGeneration();
    if (round.start or self.cursor != null) {
        const page = try db.queue().run(discoverMailHeld, db.bind(), .{self.cursor});
        for (page.keys[0..page.len]) |key| {
            if (!self.left.keys.contains(key)) try self.pairs.notice(alloc, key);
        }
        self.cursor = page.after;
    }
    if (round.start or self.held != null) {
        if (round.start) self.results_waiting = false;
        const page = try discoverResults(db, self.held);
        const count = @min(page.len, ready.credit / 2);
        round.budget -= count;
        for (page.targets[0..count]) |target| {
            if (self.left.keys.contains(ready.Key.results(target.ref))) continue;
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            if (drainTarget(db, round, target, arena.allocator())) |result| {
                if (noteDrain(self, result)) round.drained = true;
            } else |err| {
                if (err != error.SessionDamaged) return err;
                try self.left.add(.results(target.ref));
            }
        }
        self.held = if (count < page.len) .{ .bytes = page.targets[count - 1].ref, .len = page.targets[count - 1].ref.len } else page.after;
    }
    if (round.start) self.generation = generation;
    try enterStage(db, round, .deliver, round.drained);
}

fn drainTarget(db: *Store, round: *Round, target: protocol.Birth, arena: std.mem.Allocator) !tree.Drain.Result {
    const binding = if (round.bind != null) try db.queue().run(heldBindingHeld, db.bindTo(&target.ref), .{ target, arena }) else null;
    const captured = if (binding) |value| try round.bind.?(arena, db, &target.ref, value) else null;
    return db.queue().write(drainResultHeld, db.bindTo(&target.ref), .{ target, if (captured) |*value| value else round.prepared, round.faults });
}

fn deliver(db: *Store, round: *Round) !void {
    const self = db.mailState();
    round.pass = self.pairs.takeUpTo(round.budget);
    var base: usize = 0;
    var wrote = false;
    for (0..db.lanes().len) |lane| {
        const keys = round.pass.lane(lane);
        if (keys.len == 0) continue;
        wrote = (try round.work.receive(db, keys, base, round.bind, round.prepared, round.faults)) or wrote;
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
        .idle, .discover, .deliver => false,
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
    if (@import("builtin").is_test) db.mailState().testing.waits += 1;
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
    if (try work.receive(db, keys, 0, null, null, faults)) try wait(db);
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

pub fn discoverMailHeld(lane: *Lane, cursor: ?mail.Cursor) !mail.Discover.Result {
    const empty = if (cursor == null) lane.emptyMail() else null;
    if (empty) |indexes| if (indexes.contains(.pairs)) return .{};
    const page = try transition.apply(lane, .discoverMail, mail.Discover, cursor, .{});
    if (empty) |indexes| if (page.len == 0 and page.after == null) indexes.insert(.pairs);
    return page;
}

fn discoverResultsHeld(lane: *Lane, cursor: ?Ref) !tree.DiscoverHeld.Result {
    const empty = if (cursor == null) lane.emptyMail() else null;
    if (empty) |indexes| if (indexes.contains(.results)) return .{ .len = 0 };
    const page = try transition.apply(lane, .discoverResults, tree.DiscoverHeld, cursor, .{});
    if (empty) |indexes| if (page.len == 0 and page.after == null) indexes.insert(.results);
    return page;
}

pub fn discoverResults(self: *Store, cursor: ?Ref) !tree.DiscoverHeld.Result {
    return self.queue().run(discoverResultsHeld, self.bind(), .{cursor});
}

pub fn drainResultHeld(lane: *Lane, target: protocol.Birth, captured: ?*const Capture, faults: core.Faults) !tree.Drain.Result {
    return transition.apply(lane, .drainResult, tree.Drain, .{ .target = target, .captured = captured }, faults);
}

pub fn heldBindingHeld(lane: *Lane, target: protocol.Birth, arena: std.mem.Allocator) !?Store.MailBinding {
    const entry = try core.enter(lane, .heldBinding, .none);
    defer entry.release();
    var a: Reader = .open(&entry);
    defer a.deinit();
    return entry.finishRequest(error{OutOfMemory}, .{}, "held mail binding", heldBinding(&a, target, arena));
}

fn heldBinding(a: *Reader, target: protocol.Birth, arena: std.mem.Allocator) !?Store.MailBinding {
    var row: tree.held_head.Result = null;
    a.read(tree.held_head, .{ .target = &target.ref, .birth = target.id }, &row);
    try a.run();
    const found = row orelse return null;
    const field = (try content.Field.maybe(found, "c")) orelse return error.CorruptStore;
    if (field != .present) return error.CorruptStore;
    return resultBinding(a, field.present, arena);
}

fn resultBinding(a: *Reader, handle: content.Field.Present, arena: std.mem.Allocator) !?Store.MailBinding {
    const bytes = try arena.alloc(u8, try capture.resultLength(handle));
    try a.readRaw(handle.content_id, 0, bytes);
    const payload = try capture.result(arena, handle, bytes);
    if (!payload.wakes) return null;
    const answer = payload.answer orelse return .workspace_only;
    var saved: content.Import = .{ .length = answer.length, .digest = answer.digest, .private = false };
    content.lookupAnyLane(a, &saved);
    try a.run();
    return if (saved.found != null) .{ .stored = answer } else .workspace_only;
}

pub fn mailPreflightHeld(lane: *Lane, keys: []const ready.Key, scratch: *mail.Scratch, out: []?mail.Preview, bindings: []?Store.MailBinding, arena: std.mem.Allocator) !void {
    const entry = try core.enter(lane, .mailPreflight, .none);
    defer entry.release();
    var a: Reader = .open(&entry);
    defer a.deinit();
    return entry.finishRequest(error{OutOfMemory}, .{}, "mail preflight", preflight(&a, keys, scratch, out, bindings, arena));
}

fn preflight(a: *Reader, keys: []const ready.Key, scratch: *mail.Scratch, out: []?mail.Preview, bindings: []?Store.MailBinding, arena: std.mem.Allocator) !void {
    try mail.preview(a, keys, scratch, out);
    for (out, bindings) |maybe, *binding| {
        const item = maybe orelse continue;
        if (!item.fresh) continue;
        switch (item.kind) {
            .message => {
                const request = try capture.message(arena, item);
                binding.* = .{ .stored = .{ .length = request.length, .digest = request.digest } };
            },
            .ending, .input => {
                if (item.value != .retained) return error.CorruptStore;
                binding.* = try resultBinding(a, item.value.retained, arena);
            },
            else => {},
        }
    }
}

pub fn receiveWrite(db: *Store, comptime Hook: type, keys: []const ready.Key, hook: *Hook, faults: core.Faults) !mail.Results {
    const Receive = mail.Receive(Hook);
    const Job = struct {
        fn receiveMailHeld(lane: *Lane, input: Receive.Input, initial: Hook, inject: core.Faults) !mail.Results {
            input.hook.* = initial;
            return transition.apply(lane, .receiveMail, Receive, input, inject);
        }
    };
    var scratch: mail.Scratch = undefined;
    return db.queue().write(Job.receiveMailHeld, db.bindTo(&keys[0].target), .{ Receive.Input{ .keys = keys, .hook = hook, .scratch = &scratch }, hook.*, faults });
}

pub fn forgetMailHeld(lane: *Lane, tokens: []const mail.DeliveryToken) !void {
    return transition.apply(lane, .forgetMail, mail.Forget, tokens, .{});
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

const Delivery = struct {
    child: creation.Hook = .{},
    served: *const @import("../provider_route.zig").Served,
    peer: tree.Hook = undefined,
    creating: bool = false,

    pub fn cleanupGone(_: *Delivery, kind: protocol.Kind) bool {
        return kind == .message or kind == .reply;
    }

    pub fn decide(self: *Delivery, envelope: mail.Envelope) !mail.Effect {
        self.creating = classify(envelope) == .child;
        if (self.creating) return self.child.decide(envelope);
        if (envelope.gone and !self.peer.cleanupGone(envelope.kind)) return .{ .apply = null };
        return self.peer.decide(envelope);
    }

    pub fn stage(self: *Delivery, r: anytype, batch: mail.Batch, ran: ?mail.Stage) !mail.Stage {
        if (self.creating) return self.child.stage(r, batch, ran);
        const item = &batch.items()[0];
        if (item.gone and !self.peer.cleanupGone(item.kind)) return .done;
        return self.peer.stage(r, batch, ran);
    }

    pub fn announced(self: *const Delivery, envelope: *const mail.Envelope) ?core.Announcement {
        return self.child.announced(envelope);
    }

    pub fn committed(self: *Delivery, count: usize) void {
        if (self.creating) self.child.committed(count) else self.peer.committed(count);
    }
};

fn MailJob(comptime T: type) type {
    return struct {
        t: T,
        run: transition.Run(T) = undefined,
    };
}

pub const Hop = struct {
    const Step = union(enum) {
        prepare: MailJob(capture.Prepare),
        pairs: MailJob(mail.DiscoverHome),
        held: MailJob(tree.DiscoverHeld),
        drain: MailJob(tree.Drain),
        receive: MailJob(mail.Receive(Delivery)),
        forget: MailJob(mail.Forget),
        select: MailJob(@import("domain/birth_claim.zig").Select),
        configure: MailJob(commands.Configure),
        message: MailJob(commands.SubmitMessage),
        agent: MailJob(commands.StartAgent),
        send: MailJob(commands.SendAgentMessage),
    };

    faults: core.Faults = .{},
    loan: core.LaneLoan = .{ .kind = .mail },
    delivery: ?*Delivery = null,
    birth: ?*Birth = null,
    failed: ?anyerror = null,
    work: Step,

    fn begin(hop: *Hop, comptime kind: std.meta.Tag(Step), input: @FieldType(@FieldType(@FieldType(Step, @tagName(kind)), "t"), "input")) void {
        hop.work = @unionInit(Step, @tagName(kind), .{ .t = .{ .input = input } });
    }

    fn commandKey(loan: *const core.LaneLoan) []const u8 {
        const hop: *const Hop = @alignCast(@fieldParentPtr("loan", loan));
        return hop.birth.?.request.key;
    }

    pub fn send(lane: *Lane, input: commands.SendAgentMessage.Input, faults: core.Faults) !?commands.SendResult {
        var hop = sending(input, faults);
        const sender = hop.sendingSession();
        if (!try lane.post(&hop.loan, &sender, .direct)) return null;
        return try hop.work.send.run.answer;
    }

    pub fn sending(input: commands.SendAgentMessage.Input, faults: core.Faults) Hop {
        return .{ .faults = faults, .work = .{ .send = .{ .t = .{ .input = input } } } };
    }

    fn sendingSession(hop: *const Hop) @TypeOf(hop.work.send.t.owner().session) {
        return hop.work.send.t.owner().session;
    }

    pub fn dispatch(hop: *Hop, db: *Store, wake: core.LaneLoan.Wake) !*const core.LaneLoan {
        const session = hop.sendingSession();
        return db.bindTo(&session).lend(&hop.loan, &session, wake);
    }

    pub fn continueLoan(hop: *Hop) bool {
        if (hop.work == .select) {
            const birth = hop.birth.?;
            birth.step(.{ .selected = hop.work.select.run.answer catch return false }) catch |err| {
                hop.failed = err;
                return false;
            };
            if (birth.state != .reservation) return false;
            hop.faults = birth.faults;
            switch (birth.command) {
                inline else => |*input, kind| hop.begin(@field(std.meta.Tag(Step), @tagName(kind)), input.*),
            }
            return true;
        }
        if (hop.work != .prepare) return false;
        const job = &hop.work.prepare;
        job.run.answer catch return false;
        const p = job.t.input;
        const bound = if (p.captured) |*value| value else null;
        switch (p.source) {
            .pair => |pair| {
                const hook = hop.delivery.?;
                hook.peer = .{ .served = hook.served, .captured = bound };
                hop.begin(.receive, .{ .keys = pair.key[0..1], .hook = hook, .scratch = pair.scratch });
            },
            .held => |target| hop.begin(.drain, .{ .target = target, .captured = bound }),
        }
        return true;
    }

    pub fn restart(hop: *Hop) void {
        switch (hop.work) {
            .prepare => |*job| {
                const p = job.t.input;
                const session = p.reading.session;
                p.deinit();
                p.* = .{ .io = p.io, .files = p.files, .source = p.source };
                p.start(session);
            },
            .receive => |*job| {
                const hook = job.t.input.hook;
                hook.* = .{
                    .served = hook.served,
                    .child = .{ .installation = hook.child.installation, .projection = hook.child.projection },
                    .peer = .{ .served = hook.served, .captured = hook.peer.captured },
                };
            },
            else => {},
        }
        switch (hop.work) {
            inline else => |*job| job.t = .{ .input = job.t.input },
        }
    }

    pub fn point(hop: *const Hop) EntryPoint {
        return switch (hop.work) {
            .prepare => .prepareMail,
            .pairs => .discoverMail,
            .held => .discoverResults,
            .drain => .drainResult,
            .receive => .receiveMail,
            .forget => .forgetMail,
            .select => .selectBirth,
            .configure => .configure,
            .message => .submitMessageWithModel,
            .agent => .startAgent,
            .send => .sendAgentMessage,
        };
    }

    pub fn writes(hop: *const Hop) bool {
        return switch (hop.work) {
            inline else => |*job| @TypeOf(job.t).commit != .none,
        };
    }

    pub fn finish(hop: *Hop, lane: *Lane, lost: bool) void {
        if (hop.failed) |err| return lane.finishLoan(&hop.loan, err);
        switch (hop.work) {
            inline else => |*job| {
                _ = job.run.provenAnswer(lost) catch |err| return lane.finishLoan(&hop.loan, err);
                lane.finishLoan(&hop.loan, {});
            },
        }
    }
};

const claims = @import("domain/birth_claim.zig");

pub const Birth = struct {
    node: std.DoublyLinkedList.Node = .{},
    loan: core.LaneLoan = .{ .kind = .mail },
    request: claims.Select.Input,
    command: union(enum) { configure: commands.Configure.Input, message: commands.SubmitMessage.Input, agent: commands.StartAgent.Input },
    agent: ?commands.AgentStart = null,
    faults: core.Faults,
    plan: ?commands.CreatePlan = null,
    state: State = .selection,
    const Leg = struct { address: protocol.Address, fresh: bool };
    const State = union(enum) { selection, reservation, forward: Leg, reverse: Leg, completed };
    pub const Event = union(enum) { selected: claims.Selection, reserved: ?commands.AgentStart, delivered: struct { token: ?mail.DeliveryToken, result: ?commands.CreationResult } };

    pub fn step(b: *Birth, event: Event) !void {
        b.state = switch (event) {
            .selected => |selection| switch (selection) {
                .existing_command => .reservation,
                .conflict, .aborted => rejected: {
                    switch (b.command) {
                        .agent => return error.StaleActionAttemptBinding,
                        inline else => |input| input.reply.* = .conflict,
                    }
                    break :rejected .completed;
                },
                .join => |address| .{ .forward = .{ .address = address, .fresh = false } },
                .fresh => |choice| reserve: {
                    b.plan = .{ .selected = choice, .offer = choice.offer };
                    switch (b.command) {
                        inline else => |*input| input.plan = &b.plan.?,
                    }
                    break :reserve .reservation;
                },
            },
            .reserved => |agent| ready_to_send: {
                std.debug.assert(b.state == .reservation);
                if (b.plan) |plan| if (plan.posted) |address| break :ready_to_send .{ .forward = .{ .address = address, .fresh = true } };
                b.agent = agent;
                break :ready_to_send .completed;
            },
            .delivered => |delivery| switch (b.state) {
                .forward => |leg| sent: {
                    if (delivery.token) |sent| {
                        if (!std.meta.eql(sent.address, leg.address)) return;
                    } else if (leg.fresh) return error.CorruptStore;
                    break :sent .{ .reverse = leg };
                },
                .reverse => |leg| received: {
                    if (delivery.token == null) return error.CorruptStore;
                    const result = delivery.result orelse return;
                    switch (b.command) {
                        .agent => b.agent = if (result == .agent) result.agent else return error.CorruptStore,
                        inline .configure, .message => |input, kind| {
                            if (!std.mem.eql(u8, @tagName(result), @tagName(kind))) return error.CorruptStore;
                            input.reply.* = .{ .accepted = @field(result, @tagName(kind)) };
                            input.reply.accepted.replayed = !leg.fresh;
                        },
                    }
                    break :received .completed;
                },
                else => unreachable,
            },
        };
    }

    pub fn next(b: *const Birth) ?ready.Key {
        return switch (b.state) {
            .forward => |leg| ready.Key.of(leg.address.pair),
            .reverse => |leg| ready.Key.of(leg.address.pair.reversed()),
            .completed => null,
            else => unreachable,
        };
    }

    pub fn hook(b: *const Birth) creation.Hook {
        const fresh = b.state == .forward and b.state.forward.fresh;
        return .{
            .projection = switch (b.command) {
                .agent => null,
                inline else => |input| input.receipt,
            },
            .installation = if (fresh) .{
                .id = b.state.forward.address.id,
                .callback = switch (b.command) {
                    .configure => |input| if (input.committed) |cb| .{ .creation = cb } else .none,
                    inline .agent, .message => |input, kind| if (input.committed) |cb| .{ .message = .{ .callback = cb, .from_peer = kind == .agent } } else .none,
                },
            } else null,
        };
    }

    pub fn enqueue(b: *Birth, db: *Store) !bool {
        return db.bindTo(&b.request.parent).queueBirth(&b.node);
    }

    pub fn dispatch(b: *Birth, db: *Store, wake: core.LaneLoan.Wake) !*const core.LaneLoan {
        b.loan = .{ .kind = .mail, .wake = wake, .leaves_process = false };
        if (!try b.enqueue(db)) return error.MultiLaneDispatchUnavailable;
        return &b.loan;
    }

    pub fn submit(b: *Birth, db: *Store) !bool {
        for (db.lanes()) |*lane| if (lane.ownsCurrentThread()) return error.RecursiveLaneRequest;
        if (!try b.enqueue(db)) return false;
        try b.loan.wait(db.io);
        return true;
    }

    fn finish(b: *Birth, db: *Store, result: anyerror!void) void {
        db.bindTo(&b.request.parent).answerLoan(&b.loan, result);
    }
};

pub const MailLoop = struct {
    birth: ?*Birth = null,
    db: *Store,
    faults: core.Faults,
    waiting: bool = false,
    hop: Hop = undefined,
    key: ?ready.Key = null,
    hook: Delivery = undefined,
    scratch: mail.Scratch = undefined,
    token: mail.DeliveryToken = undefined,
    results: tree.DiscoverHeld.Result = .{ .len = 0 },
    next: usize = 0,
    scanning: bool = false,
    prefer_mail: bool = false,
    files: capture.Files,
    preparation: ?capture.Input = null,

    home: *Lane,
    page: mail.DiscoverHome.Result = .{},
    pair: usize = 0,
    generation: ?u64 = null,
    blocked: bool = false,
    left: @import("mail_left_out.zig") = .{},

    pub fn init(loop: *MailLoop, db: *Store, home: *Lane, faults: core.Faults, files: capture.Files) void {
        initUnfilled(loop, .{ .db = db, .home = home, .faults = faults, .files = files }, &.{ "hop", "hook", "scratch", "token" });
    }

    fn startBirth(loop: *MailLoop) !bool {
        const node = loop.home.nextBirth() orelse return false;
        const birth: *Birth = @fieldParentPtr("node", node);
        loop.birth = birth;
        loop.prefer_mail = true;
        const parent = &birth.request.parent;
        return loop.post(loop.home, parent, .select, birth.request);
    }

    fn endBirth(loop: *MailLoop, result: anyerror!void) bool {
        const b = loop.birth.?;
        loop.birth = null;
        loop.key = null;
        b.finish(loop.db, result);
        return true;
    }

    fn continueBirth(loop: *MailLoop) !bool {
        loop.key = loop.birth.?.next() orelse return loop.endBirth({});
        return loop.receive();
    }

    fn afterDelivery(loop: *MailLoop, token: ?mail.DeliveryToken) !bool {
        const b = loop.birth orelse {
            loop.finishKey(if (token != null) .cleaned else .empty);
            return true;
        };
        try b.step(.{ .delivered = .{ .token = token, .result = loop.hook.child.result } });
        return loop.continueBirth();
    }

    fn prove(loop: *MailLoop) !bool {
        const db = loop.db;
        const sender = &loop.key.?.sender;
        loop.hop = .{ .loan = .{ .kind = .proof, .wake = .{ .context = loop.home, .notify = Lane.notifyMail } }, .work = undefined };
        return loop.enqueue(db.bindTo(sender), sender);
    }

    fn post(loop: *MailLoop, lane: *Lane, session: []const u8, comptime kind: std.meta.Tag(Hop.Step), input: anytype) !bool {
        const birth = if (kind == .select) loop.birth else null;
        initUnfilled(&loop.hop, .{
            .birth = birth,
            .loan = core.LaneLoan{ .kind = .mail, .command_key = if (birth != null and birth.?.command != .agent) Hop.commandKey else null, .wake = .{ .context = loop.home, .notify = Lane.notifyMail } },
            .faults = if (kind == .prepare and loop.birth == null) loop.faults else core.Faults{},
            .delivery = if (kind == .prepare) &loop.hook else null,
        }, &.{"work"});
        loop.hop.begin(kind, input);
        return loop.enqueue(lane, session);
    }

    fn enqueue(loop: *MailLoop, lane: *Lane, session: []const u8) !bool {
        if (!try lane.enqueue(&loop.hop.loan, session, .internal)) return error.StoreFenced;
        loop.waiting = true;
        return true;
    }

    fn receive(loop: *MailLoop) !bool {
        const db = loop.db;
        const key = &loop.key.?;
        loop.hook = .{ .child = if (loop.birth) |birth| birth.hook() else .{}, .served = db.servedSet() };
        return loop.prepare(&key.target, .{ .pair = .{ .key = key, .scratch = &loop.scratch } });
    }

    fn prepare(loop: *MailLoop, session: *const Id, source: @FieldType(capture.Input, "source")) !bool {
        std.debug.assert(loop.preparation == null);
        loop.preparation = .{ .io = loop.db.io, .files = loop.files, .source = source };
        const p = &loop.preparation.?;
        p.start(session);
        return loop.post(loop.db.bindTo(session), session, .prepare, p);
    }

    fn releaseInput(loop: *MailLoop) void {
        if (loop.preparation) |*p| p.deinit();
        loop.preparation = null;
    }

    fn finishKey(loop: *MailLoop, outcome: ready.Outcome) void {
        switch (outcome) {
            .blocked => loop.blocked = true,
            .cleaned => loop.home.noticeMail(),
            else => {},
        }
        loop.key = null;
    }

    fn complete(loop: *MailLoop) !bool {
        return loop.settleHop() catch |err| {
            if (err != error.SessionDamaged) return err;
            if (loop.birth != null) return loop.endBirth(err);
            if (loop.key) |key| {
                try loop.left.add(key);
                loop.finishKey(.damaged);
            } else {
                try loop.left.add(.results(loop.results.targets[loop.next].ref));
                loop.next += 1;
            }
            return true;
        };
    }

    fn settleHop(loop: *MailLoop) !bool {
        const db = loop.db;
        const hop = &loop.hop;
        loop.waiting = false;
        loop.releaseInput();
        hop.loan.result catch |err| {
            if (loop.birth != null) return loop.endBirth(err);
            return err;
        };
        if (hop.loan.kind == .proof) return loop.receive();
        switch (hop.work) {
            .select => return loop.continueBirth(),
            .configure, .message, .agent => {
                try loop.birth.?.step(.{ .reserved = if (hop.work == .agent) try hop.work.agent.run.answer else null });
                return loop.continueBirth();
            },
            .pairs => |*job| {
                loop.page = try job.run.answer;
                loop.pair = 0;
            },
            .held => |*job| {
                loop.results = try job.run.answer;
                loop.next = 0;
                loop.scanning = false;
            },
            .drain => |*job| {
                const result = try job.run.answer;
                if (result == .blocked) loop.finishKey(.blocked);
                if (result == .admitted) db.peerCommitted();
                loop.next += 1;
            },
            .receive => |*job| switch ((try job.run.answer)[0]) {
                .empty => return loop.afterDelivery(null),
                .blocked => if (loop.birth != null) return error.CorruptStore else loop.finishKey(.blocked),
                .delivered => |done| {
                    loop.token = done.token;
                    const sender = &loop.token.address.pair.from.ref;
                    return loop.post(db.bindTo(sender), sender, .forget, (&loop.token)[0..1]);
                },
            },
            .forget => return loop.afterDelivery(loop.token),
            else => unreachable,
        }
        return true;
    }

    pub fn advance(loop: *MailLoop) !bool {
        const db = loop.db;
        if (loop.waiting) {
            if (!loop.hop.loan.returned()) return false;
            return loop.complete();
        }
        if (!loop.prefer_mail and try loop.startBirth()) return true;
        loop.prefer_mail = false;
        while (loop.next < loop.results.len) {
            const target = &loop.results.targets[loop.next];
            if (loop.home.homes(&target.ref) and !loop.left.keys.contains(ready.Key.results(target.ref))) return loop.prepare(&target.ref, .{ .held = target.* });
            loop.next += 1;
        }
        if (loop.results.after) |after| return loop.post(loop.home, "", .held, after);
        while (loop.pair < loop.page.len) {
            const i = loop.pair;
            loop.pair += 1;
            const key = loop.page.keys[i];
            if (loop.left.keys.contains(key) or !loop.home.homes(if (loop.page.creating[i]) &key.sender else &key.target)) continue;
            loop.key = key;
            return loop.prove();
        }
        if (loop.scanning and loop.page.after == null) return loop.post(loop.home, "", .held, null);
        if (!loop.scanning) {
            const generation = db.commitGeneration();
            if (!loop.home.takeMailNotice() and !(loop.blocked and loop.generation != generation)) return loop.startBirth();
            loop.generation = generation;
            loop.blocked = false;
            loop.scanning = true;
        }
        return loop.post(loop.home, "", .pairs, loop.page.after);
    }

    pub fn drain(loop: *MailLoop) bool {
        while (loop.home.nextBirth()) |node| {
            const birth: *Birth = @fieldParentPtr("node", node);
            birth.finish(loop.db, error.StoreFenced);
        }
        if (loop.waiting and !loop.hop.loan.returned()) return false;
        loop.releaseInput();
        if (loop.birth != null) _ = loop.endBirth(error.StoreFenced);
        if (loop.key != null) loop.finishKey(.retry);
        loop.left.deinit();
        loop.left = .{};
        return true;
    }
};
