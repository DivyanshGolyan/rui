const std = @import("std");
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
const claims = @import("domain/birth_claim.zig");
const codec = @import("domain/frozen_creation.zig");
const content = @import("domain/content.zig");
const Capture = @import("domain/skills.zig").MessageCapture;
const Reader = @import("domain/reads.zig").EdgeReadAccess;
const Id = @import("../change_ring.zig").Id;
const alloc = std.heap.c_allocator;
const Binder = Store.Binder;

pub const driver: @FieldType(Store, "mail") = .{
    .configure = Producer(commands.Configure).submit,
    .submit_message = Producer(commands.SubmitMessage).submit,
    .start_agent = Producer(commands.StartAgent).submit,
    .poll = poll,
};

fn poll(db: *Store, bind: ?Binder, prepared: ?*const Capture, faults: core.Faults) !bool {
    return mail_seat.serve(&db.mailState().seat, db.io, null, pollBody, .{ db, bind, prepared, faults });
}

fn announce(context: *anyopaque) void {
    const db: *Store = @ptrCast(@alignCast(context));
    db.peerCommitted();
}

fn pollBody(db: *Store, bind: ?Binder, prepared: ?*const Capture, faults: core.Faults) !bool {
    const self = db.mailState();
    const ran = mail_seat.runQueued(&self.seat, db.io);
    const idle = self.cursor == null and self.held == null;
    const pairs = self.pairs.pending();
    const waiting = self.results_waiting or pairs.blocked;
    const start = idle and (self.notice_pending.swap(false, .acquire) or (waiting and self.generation != db.commitGeneration()));
    if (!start and idle and !pairs.queued) return ran;
    errdefer if (start) self.notice_pending.store(true, .release);
    if (db.commitGeneration() != db.settledGeneration()) try db.settle();
    var remaining: usize = ready.credit;
    var more = false;
    const generation = db.settledGeneration();
    if (start or !idle) {
        if (start or self.cursor != null) {
            const page = try db.queue().run(discoverMailHeld, db.bind(), .{self.cursor});
            for (page.keys[0..page.len]) |key| try self.pairs.notice(alloc, key);
            self.cursor = page.after;
        }
        if (start or self.held != null) {
            if (start) self.results_waiting = false;
            const page = try discoverResults(db, self.held);
            const count = @min(page.len, ready.credit / 2);
            remaining -= count;
            for (page.targets[0..count]) |target| {
                var arena = std.heap.ArenaAllocator.init(alloc);
                defer arena.deinit();
                const binding = if (bind != null) try db.queue().run(heldBindingHeld, db.bindTo(&target.ref), .{ target, arena.allocator() }) else null;
                const captured = if (binding) |value| try bind.?(arena.allocator(), db, &target.ref, value) else null;
                const result = try db.queue().write(drainResultHeld, db.bindTo(&target.ref), .{ target, if (captured) |*value| value else prepared, faults });
                if (result == .admitted) more = true else self.results_waiting = true;
            }
            if (more) try db.settle();
            self.held = if (count < page.len) page.targets[count - 1].ref else page.after;
        }
        if (start) self.generation = generation;
        if (self.cursor != null or self.held != null or self.notice_pending.load(.acquire)) more = true;
    }
    const pass = self.pairs.takeUpTo(remaining);
    if (try deliverPass(db, &self.pairs, &pass, bind, prepared, faults)) more = true;
    return more or ran;
}

fn deliverPass(db: *Store, pairs: *ready.Ready, pass: *const ready.Pass, bind: ?Binder, prepared: ?*const Capture, faults: core.Faults) !bool {
    var next: usize = 0;
    errdefer for (pass.by_lane[next..]) |*cohort| for (cohort.slice()) |key| pairs.finish(key, .retry);
    var delivered = false;
    for (0..db.lanes().len) |lane| {
        next = lane + 1;
        const keys = pass.lane(lane);
        if (keys.len == 0) continue;
        try deliverSlice(db, pairs, keys, bind, prepared, faults);
        delivered = true;
    }
    return delivered;
}

fn deliverSlice(db: *Store, pairs: *ready.Ready, keys: []const ready.Key, bind: ?Binder, prepared: ?*const Capture, faults: core.Faults) !void {
    var work: Work = .{ .captured = prepared };
    work.deliver(db, keys, bind, faults) catch |err| {
        for (keys, 0..) |key, i| pairs.finish(key, if (work.served[i]) work.outcomes[i] else .retry);
        return err;
    };
    for (keys, work.outcomes[0..keys.len]) |key, outcome| pairs.finish(key, outcome);
}

fn soleKeys(pass: *const ready.Pass) []const ready.Key {
    if (pass.count != 1) return &.{};
    for (&pass.by_lane) |*cohort| if (cohort.len != 0) return cohort.slice();
    return &.{};
}

fn discoverMailHeld(lane: *Lane, cursor: ?ready.Key) !mail.Discover.Result {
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

fn drainResultHeld(lane: *Lane, target: protocol.Birth, captured: ?*const Capture, faults: core.Faults) !tree.Drain.Result {
    return transition.apply(lane, tree.Drain, .{ .target = target, .captured = captured }, faults);
}

fn heldBindingHeld(lane: *Lane, target: protocol.Birth, arena: std.mem.Allocator) !?Store.MailBinding {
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

fn mailPreflightHeld(lane: *Lane, keys: []const ready.Key, scratch: *mail.Scratch, out: []?mail.Preview, bindings: []?Store.MailBinding, arena: std.mem.Allocator) !void {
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

fn receive(db: *Store, comptime Hook: type, keys: []const ready.Key, hook: *Hook, faults: core.Faults) !mail.Results {
    const Receive = mail.Receive(Hook);
    const Job = struct {
        fn receiveMailHeld(lane: *Lane, input: Receive.Input, initial: Hook, inject: core.Faults) !mail.Results {
            input.hook.* = initial;
            return transition.apply(lane, Receive, input, inject);
        }
    };
    var scratch: mail.Scratch = undefined;
    const results = try db.queue().write(Job.receiveMailHeld, db.bindTo(&keys[0].target), .{ Receive.Input{ .keys = keys, .hook = hook, .scratch = &scratch }, hook.*, faults });
    try db.settle();
    return results;
}

fn forgetMailHeld(lane: *Lane, tokens: []const mail.DeliveryToken) !void {
    return transition.apply(lane, mail.Forget, tokens, .{});
}

fn forgetDelivered(db: *Store, tokens: []const mail.DeliveryToken) !void {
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
    try db.settle();
}

const Work = struct {
    captured: ?*const Capture = null,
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

    fn deliver(self: *Work, db: *Store, keys: []const ready.Key, bind: ?Binder, faults: core.Faults) !void {
        try self.receiveKeys(db, keys, bind, faults);
        if (self.count != 0) try forgetDelivered(db, self.tokens[0..self.count]);
    }

    fn receiveKeys(self: *Work, db: *Store, keys: []const ready.Key, bind: ?Binder, faults: core.Faults) !void {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var preview: [ready.credit]?mail.Preview = @splat(null);
        var bindings: [ready.credit]?Store.MailBinding = @splat(null);
        const scratch = try arena.allocator().create(mail.Scratch);
        try db.queue().run(mailPreflightHeld, db.bindTo(&keys[0].target), .{ keys, scratch, preview[0..keys.len], bindings[0..keys.len], arena.allocator() });
        var edges: ready.Cohort = .{};
        var slots: [ready.credit]usize = undefined;
        for (keys, 0..) |key, i| {
            const head = preview[i] orelse continue;
            const one = keys[i..][0..1];
            if (head.kind == .owed or (head.kind == .reply and head.value == .small and head.value.small == .gone)) {
                slots[edges.len] = i;
                edges.keys[edges.len] = key;
                edges.len += 1;
            } else if (head.kind == .create or (head.kind == .reply and head.value == .small and head.value.small == .bytes and !commands.MessageDelivery.isReply(head.value.small.bytes))) {
                self.record(i, (try receive(db, creation.Hook, one, &self.create, faults))[0]);
            } else {
                const captured = if (bind != null and bindings[i] != null) try bind.?(arena.allocator(), db, &key.target, bindings[i].?) else null;
                var hook: tree.Hook = .{ .served = db.servedSet(), .captured = if (captured) |*value| value else self.captured };
                self.record(i, (try receive(db, tree.Hook, one, &hook, faults))[0]);
            }
        }
        if (edges.len != 0) {
            var hook: tree.Hook = .{};
            const results = try receive(db, tree.Hook, edges.slice(), &hook, faults);
            for (slots[0..edges.len], 0..) |slot, index| self.record(slot, results[index]);
        }
    }
};

const Submission = struct {
    parent: Id,
    source: @import("domain/creation.zig").Source,
    key: []const u8,
    digest: [32]u8,

    fn selectBirthHeld(lane: *Lane, input: Submission) !claims.Selection {
        const self = lane.host;
        const entry = try core.enter(lane, .none);
        defer entry.release();
        var a: Reader = .open(&entry);
        defer a.deinit();
        return entry.finish(error{}, claims.select(&a, self.io, input.parent, input.key, input.source, input.digest));
    }
};

fn submissionFor(comptime T: type, input: T.Input, buffer: []u8) ?Submission {
    if (T == commands.StartAgent) return .{
        .parent = input.caller[0..6].*,
        .source = if (input.attached) .attached_agent else .standalone_agent,
        .key = commands.startAgentKey(buffer, input.binding.action_id),
        .digest = commands.startAgentDigest(&@import("../content_string.zig").digest(input.task)),
    };
    const command = input.command;
    if (command.session.len != 0) return null;
    const configuration = if (T == commands.Configure) &command.configuration else &(command.configuration orelse return null);
    const parent = configuration.parent;
    if (parent.state != .value or !@import("../session_id.zig").valid(parent.value.slice())) return null;
    return .{
        .parent = parent.value.slice()[0..6].*,
        .source = if (T == commands.Configure) .configure else .message,
        .key = command.key.slice(),
        .digest = if (T == commands.SubmitMessage and input.parts_saving != null) command.semanticDigestForInput(input.parts_saving.?.reference) else command.semanticDigest(),
    };
}

fn forHost(db: *Store, original: anytype) @TypeOf(original) {
    var value = original;
    value.served = db.servedSet();
    value.tools = db.hostTools();
    return value;
}

fn configureHeld(lane: *Lane, input: commands.Configure.Input, faults: core.Faults) !commands.Configure.Result {
    return transition.apply(lane, commands.Configure, forHost(lane.host, input), faults);
}

fn submitMessageWithModelHeld(lane: *Lane, input: commands.SubmitMessage.Input, faults: core.Faults) !commands.SubmitMessage.Result {
    return transition.apply(lane, commands.SubmitMessage, forHost(lane.host, input), faults);
}

fn startAgentHeld(lane: *Lane, input: commands.StartAgent.Input, faults: core.Faults) !commands.StartAgent.Result {
    return transition.apply(lane, commands.StartAgent, forHost(lane.host, input), faults);
}

fn Producer(comptime T: type) type {
    return struct {
        const job = if (T == commands.Configure) configureHeld else if (T == commands.SubmitMessage) submitMessageWithModelHeld else startAgentHeld;
        const Outcome = union(enum) { immediate: T.Result, joined: protocol.Address, posted: protocol.Address };

        fn reserve(lane: *Lane, pending: Submission, input: T.Input, plan: *?commands.CreatePlan, faults: core.Faults) !Outcome {
            if (plan.* == null) {
                switch (try Submission.selectBirthHeld(lane, pending)) {
                    .existing_command => return .{ .immediate = try job(lane, input, faults) },
                    .conflict, .aborted => {
                        if (T == commands.StartAgent) return error.StaleActionAttemptBinding;
                        input.reply.* = .conflict;
                        return .{ .immediate = {} };
                    },
                    .join => |address| return .{ .joined = address },
                    .fresh => |choice| plan.* = .{ .selected = choice, .offer = choice.offer },
                }
            }
            var value = input;
            value.plan = &plan.*.?;
            const immediate = try job(lane, value, faults);
            return if (plan.*.?.posted) |address| .{ .posted = address } else .{ .immediate = immediate };
        }

        fn destination(db: *Store, input: T.Input, pending: ?Submission) !*Lane {
            if (T == commands.StartAgent) return db.bindTo(&input.binding.session);
            if (pending) |value| return db.bindTo(&value.parent);
            const command = input.command;
            if (command.session.len != 0) return db.bindToRef(command.session.slice());
            const configuration = if (T == commands.Configure) &command.configuration else &(command.configuration orelse return db.bind());
            if (configuration.parent.state == .value or command.key.len == 0) return db.bind();
            return db.bindRoot(command.key.slice());
        }

        fn submit(db: *Store, input: T.Input, faults: core.Faults) !T.Result {
            var buffer: [128]u8 = undefined;
            const submission = submissionFor(T, input, &buffer);
            const lane = try destination(db, input, submission);
            const pending = submission orelse return db.queue().write(job, lane, .{ input, faults });
            const seat = &db.mailState().seat;
            const observed = !db.queue().defers();
            return mail_seat.serve(seat, db.io, .{ .context = db, .run = announce }, drive, .{ db, lane, pending, input, faults, observed });
        }

        fn drive(db: *Store, lane: *Lane, pending: Submission, input: T.Input, faults: core.Faults, observed: bool) !T.Result {
            var plan: ?commands.CreatePlan = null;
            const outcome = try db.queue().write(reserve, lane, .{ pending, input, &plan, faults });
            const fresh = outcome == .posted;
            const address = switch (outcome) {
                .immediate => |answer| {
                    if (observed) try db.settle();
                    return answer;
                },
                .joined, .posted => |address| address,
            };
            try db.settle();
            var directed: ready.Ready = .init(@intCast(db.lanes().len));
            defer directed.deinit(alloc);
            const forward = ready.Key.of(address.pair);
            const reverse = ready.Key.of(address.pair.reversed());
            try directed.notice(alloc, forward);
            while (true) {
                const pass = directed.poll();
                const keys = soleKeys(&pass);
                if (keys.len != 1) return error.CorruptStore;
                const key = keys[0];
                var work: Work = .{ .create = .{ .projection = if (T != commands.StartAgent) input.receipt else null } };
                try work.deliver(db, keys, null, .{});
                const sent = std.meta.eql(key, forward);
                if (work.outcomes[0] == .blocked or (work.count == 0 and (!sent or fresh))) return error.CorruptStore;
                if (sent and (work.count == 0 or work.tokens[0].address.id == address.id)) {
                    if (fresh) if (input.committed) |callback| {
                        if (T == commands.Configure) callback.call(callback.context, &key.target) else callback.call(callback.context, .{ .session = &key.target, .admission_id = work.create.admission orelse return error.CorruptStore, .from_peer = T == commands.StartAgent });
                    };
                    directed.finish(key, .empty);
                    try directed.notice(alloc, reverse);
                    continue;
                }
                directed.finish(key, .cleaned);
                const result = work.create.result orelse continue;
                if (T == commands.StartAgent) return result.agent;
                if (T == commands.Configure) {
                    input.reply.* = .{ .accepted = result.configure };
                } else input.reply.* = .{ .accepted = result.message };
                input.reply.accepted.replayed = !fresh;
                return;
            }
        }
    };
}

pub fn measureForTesting(db: *Store, meter: anytype, pair: protocol.Pair, hook: anytype) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const keys = [_]ready.Key{ready.Key.of(pair)};
    const scratch = try arena.allocator().create(mail.Scratch);
    var preview: [1]?mail.Preview = .{null};
    var bindings: [1]?Store.MailBinding = .{null};
    meter.start();
    _ = try db.queue().run(Submission.selectBirthHeld, db.bindTo(&pair.to.ref), .{Submission{ .parent = pair.to.ref, .source = .configure, .key = "new", .digest = @splat(0) }});
    try meter.stop(.selectBirth);
    meter.start();
    _ = try db.queue().run(discoverMailHeld, db.bind(), .{null});
    try meter.stop(.discoverMail);
    meter.start();
    _ = try discoverResults(db, null);
    try meter.stop(.discoverResults);
    meter.start();
    _ = try db.queue().run(heldBindingHeld, db.bindTo(&pair.to.ref), .{ pair.to, arena.allocator() });
    try meter.stop(.heldBinding);
    meter.start();
    try std.testing.expectEqual(.empty, try db.queue().write(drainResultHeld, db.bindTo(&pair.to.ref), .{ pair.to, null, core.Faults{} }));
    try meter.stop(.drainResult);
    meter.start();
    try db.queue().run(mailPreflightHeld, db.bindTo(&keys[0].target), .{ &keys, scratch, &preview, &bindings, arena.allocator() });
    try meter.stop(.mailPreflight);
    meter.start();
    const result = (try receive(db, @TypeOf(hook.*), &keys, hook, .{}))[0].delivered;
    try meter.stop(.receiveMail);
    meter.start();
    try db.queue().write(forgetMailHeld, db.bindTo(&result.token.address.pair.from.ref), .{&[_]mail.DeliveryToken{result.token}});
    try meter.stop(.forgetMail);
}
