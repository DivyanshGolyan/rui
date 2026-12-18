const std = @import("std");
const core = @import("Store.zig");
const Store = core.Store;
const transition = @import("transition.zig");
const ready = @import("mail_ready.zig");
const protocol = @import("session_mail.zig");
const mail = @import("domain/mail.zig");
const tree = @import("domain/tree_mail.zig");
const creation = @import("domain/creation_mail.zig");
const commands = @import("domain/command.zig");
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
    const self = db.mailState();
    self.mutex.lockUncancelable(db.io);
    defer self.mutex.unlock(db.io);
    const start = self.cursor == null and self.held == null;
    const generation = db.mailGeneration();
    const discover = !start or self.generation != generation;
    if (db.isFenced()) return error.StoreFenced;
    if (!discover and !self.pairs.hasQueued() and !db.redoPending()) return false;
    if (db.commitGeneration() != db.settledGeneration()) try db.settle();
    var remaining: usize = ready.credit;
    var more = false;
    if (discover) {
        const pages = try db.queue().run(discoverPagesHeld, .{ db, self.cursor, self.held });
        var next_cursor: ?ready.Key = null;
        var next_held: ?Id = null;
        if (pages.pairs) |page| {
            for (page.keys[0..page.len]) |key| try self.pairs.notice(alloc, key);
            next_cursor = page.after;
        }
        if (pages.results) |page| {
            const count = @min(page.len, ready.credit / 2);
            remaining -= count;
            for (page.targets[0..count]) |target| {
                var arena = std.heap.ArenaAllocator.init(alloc);
                defer arena.deinit();
                const reference = if (bind != null) try db.queue().run(heldReferenceHeld, .{ db, target, arena.allocator() }) else null;
                const captured = if (reference) |ref| try bind.?(arena.allocator(), db, &target.ref, ref) else null;
                const result = try db.queue().write(drainResultHeld, .{ db, target, if (captured) |*value| value else prepared, faults });
                if (result == .admitted) more = true;
            }
            if (more) try db.settle();
            next_held = if (count < page.len) page.targets[count - 1].ref else page.after;
        }
        self.cursor = next_cursor;
        self.held = next_held;
        if (start) self.generation = generation;
    }
    const pass = self.pairs.takeUpTo(remaining);
    const keys = pass.lane(0);
    if (keys.len != 0) {
        errdefer for (keys) |key| self.pairs.finish(key, .retry);
        var work: Work = .{ .captured = prepared };
        try work.deliver(db, keys, bind, faults);
        for (keys, work.outcomes[0..keys.len]) |key, outcome| self.pairs.finish(key, outcome);
        more = true;
    }
    return more or self.cursor != null or self.held != null or self.generation != db.mailGeneration();
}

pub const DiscoverPages = struct {
    pub const rounds = transition.rounds(.{ .page = .{.always} });
    pub const round_budget = 1;
    pub const commit: transition.Commit = .none;
    pub const begin: ?rounds.At = null;
    pub const Ordinary = error{};
    pub const Input = struct { cursor: ?ready.Key, held: ?Id };
    pub const Result = struct { pairs: ?mail.Discover.Result, results: ?tree.DiscoverHeld.Result };

    input: Input,
    pairs: mail.Discover = .{},
    results: tree.DiscoverHeld = .{},

    pub fn step(self: *DiscoverPages, r: *transition.Round(DiscoverPages), ran: ?rounds.At) !transition.Next(DiscoverPages) {
        const first = self.input.cursor == null and self.input.held == null;
        const read_pairs = first or self.input.cursor != null;
        const read_results = first or self.input.held != null;
        if (ran == null) {
            if (read_pairs) self.pairs.queue(r, self.input.cursor);
            if (read_results) try self.results.queue(r, self.input.held);
            return .{ .round = .page };
        }
        return .{ .done = .{
            .pairs = if (read_pairs) try self.pairs.finish() else null,
            .results = if (read_results) try self.results.finish() else null,
        } };
    }
};

fn discoverPagesHeld(self: *Store, cursor: ?ready.Key, held: ?Id) !DiscoverPages.Result {
    return transition.apply(self, DiscoverPages, .{ .cursor = cursor, .held = held }, .{});
}

fn drainResultHeld(self: *Store, target: protocol.Birth, captured: ?*const Capture, faults: core.Faults) !tree.Drain.Result {
    const result = try transition.apply(self, tree.Drain, .{ .target = target, .captured = captured }, faults);
    if (result == .blocked) self.shard().blockMail(target.ref);
    return result;
}

fn heldReferenceHeld(self: *Store, target: protocol.Birth, arena: std.mem.Allocator) !?content.ContentReference {
    const entry = try core.enter(self, .none);
    defer entry.release();
    var a: Reader = .open(&entry);
    defer a.deinit();
    var row: tree.held_head.Result = null;
    a.read(tree.held_head, .{ .target = &target.ref, .birth = target.id }, &row);
    try entry.finish(error{}, a.run());
    const found = row orelse return null;
    const field = (try content.Field.maybe(found, "c")) orelse return error.CorruptStore;
    if (field != .present) return error.CorruptStore;
    return entry.finish(error{}, resultReference(&a, field.present, arena));
}

fn resultReference(a: *Reader, handle: content.Field.Present, arena: std.mem.Allocator) !?content.ContentReference {
    const meta = handle.metadata;
    if (!meta.private or meta.form != 0 or meta.byte_length == 0 or meta.byte_length > 2048) return error.CorruptStore;
    const bytes = try arena.alloc(u8, meta.byte_length);
    try a.readRaw(handle.content_id, 0, bytes);
    if (!std.mem.eql(u8, &@import("../content_string.zig").digest(bytes), &meta.digest)) return error.CorruptStore;
    const frame = try codec.decode(arena, bytes, commands.FrozenResult);
    const answer = (try commands.endingPayload(&frame.facts)).answer orelse return null;
    var saved: content.Import = .{ .length = answer.length, .digest = answer.digest, .private = false };
    content.lookup(a, &saved);
    try a.run();
    return if (saved.found != null) answer else null;
}

fn mailPreflightHeld(self: *Store, keys: []const ready.Key, scratch: *mail.Scratch, out: []?mail.Preview, references: []?content.ContentReference, arena: std.mem.Allocator) !void {
    const entry = try core.enter(self, .none);
    defer entry.release();
    var a: Reader = .open(&entry);
    defer a.deinit();
    try entry.finish(error{}, mail.preview(&a, keys, scratch, out));
    for (out, references) |maybe, *reference| {
        const item = maybe orelse continue;
        if (!item.fresh) continue;
        switch (item.kind) {
            .message => {
                if (item.value != .small or item.value.small != .bytes) return error.CorruptStore;
                const request = try codec.decode(arena, item.value.small.bytes, commands.MessagePost);
                reference.* = .{ .length = request.length, .digest = request.digest };
            },
            .ending, .input => {
                if (item.value != .retained) return error.CorruptStore;
                reference.* = try entry.finish(error{}, resultReference(&a, item.value.retained, arena));
            },
            else => {},
        }
    }
}

fn receive(db: *Store, comptime Hook: type, keys: []const ready.Key, hook: *Hook, faults: core.Faults) !mail.Results {
    const Receive = mail.Receive(Hook);
    const Job = struct {
        fn receiveMailHeld(self: *Store, input: Receive.Input, initial: Hook, inject: core.Faults) !mail.Results {
            input.hook.* = initial;
            const results = try transition.apply(self, Receive, input, inject);
            for (input.keys, results[0..input.keys.len]) |key, result| switch (result) {
                .blocked => self.shard().blockMail(key.target),
                .empty, .delivered => {},
            };
            return results;
        }
    };
    var scratch: mail.Scratch = undefined;
    const results = try db.queue().write(Job.receiveMailHeld, .{ db, Receive.Input{ .keys = keys, .hook = hook, .scratch = &scratch }, hook.*, faults });
    try db.settle();
    return results;
}

fn forgetMailHeld(self: *Store, tokens: []const mail.DeliveryToken) !void {
    return transition.apply(self, mail.Forget, tokens, .{});
}

const Work = struct {
    captured: ?*const Capture = null,
    outcomes: [ready.credit]ready.Outcome = @splat(.empty),
    tokens: [ready.credit]mail.DeliveryToken = undefined,
    count: usize = 0,
    create: creation.Hook = .{},

    fn record(self: *Work, slot: usize, result: mail.Settlement) void {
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
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var preview: [ready.credit]?mail.Preview = @splat(null);
        var refs: [ready.credit]?content.ContentReference = @splat(null);
        const scratch = try arena.allocator().create(mail.Scratch);
        try db.queue().run(mailPreflightHeld, .{ db, keys, scratch, preview[0..keys.len], refs[0..keys.len], arena.allocator() });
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
                const captured = if (bind != null and refs[i] != null) try bind.?(arena.allocator(), db, &key.target, refs[i].?) else null;
                var hook: tree.Hook = .{ .captured = if (captured) |*value| value else self.captured };
                self.record(i, (try receive(db, tree.Hook, one, &hook, faults))[0]);
            }
        }
        if (edges.len != 0) {
            var hook: tree.Hook = .{};
            const results = try receive(db, tree.Hook, edges.slice(), &hook, faults);
            for (slots[0..edges.len], 0..) |slot, index| self.record(slot, results[index]);
        }
        if (self.count != 0) {
            try db.queue().write(forgetMailHeld, .{ db, self.tokens[0..self.count] });
            try db.settle();
        }
    }
};

const Submission = struct {
    parent: Id,
    source: @import("domain/creation.zig").Source,
    key: []const u8,
    digest: [32]u8,

    fn selectBirthHeld(self: *Store, input: Submission) !claims.Selection {
        const entry = try core.enter(self, .none);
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

fn configureHeld(self: *Store, input: commands.Configure.Input, faults: core.Faults) !commands.Configure.Result {
    return transition.apply(self, commands.Configure, forHost(self, input), faults);
}

fn submitMessageWithModelHeld(self: *Store, input: commands.SubmitMessage.Input, faults: core.Faults) !commands.SubmitMessage.Result {
    return transition.apply(self, commands.SubmitMessage, forHost(self, input), faults);
}

fn startAgentHeld(self: *Store, input: commands.StartAgent.Input, faults: core.Faults) !commands.StartAgent.Result {
    return transition.apply(self, commands.StartAgent, forHost(self, input), faults);
}

fn Producer(comptime T: type) type {
    return struct {
        const job = if (T == commands.Configure) configureHeld else if (T == commands.SubmitMessage) submitMessageWithModelHeld else startAgentHeld;
        const Outcome = union(enum) { immediate: T.Result, joined: protocol.Address, posted: protocol.Address };

        fn reserve(db: *Store, pending: Submission, input: T.Input, plan: *?commands.CreatePlan, faults: core.Faults) !Outcome {
            if (plan.* == null) {
                switch (try Submission.selectBirthHeld(db, pending)) {
                    .existing_command => return .{ .immediate = try job(db, input, faults) },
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
            const immediate = try job(db, value, faults);
            return if (plan.*.?.posted) |address| .{ .posted = address } else .{ .immediate = immediate };
        }

        fn submit(db: *Store, input: T.Input, faults: core.Faults) !T.Result {
            const pump = db.mailState();
            var buffer: [128]u8 = undefined;
            const submission = if (db.usesSessionMail()) submissionFor(T, input, &buffer) else null;
            const pending = submission orelse return db.queue().write(job, .{ db, input, faults });
            pump.mutex.lockUncancelable(db.io);
            defer pump.mutex.unlock(db.io);
            var plan: ?commands.CreatePlan = null;
            const outcome = try db.queue().write(reserve, .{ db, pending, input, &plan, faults });
            const fresh = outcome == .posted;
            const address = switch (outcome) {
                .immediate => |answer| return answer,
                .joined, .posted => |address| address,
            };
            try db.settle();
            var directed: ready.Ready = .init(1);
            defer directed.deinit(alloc);
            const forward = ready.Key.of(address.pair);
            const reverse = ready.Key.of(address.pair.reversed());
            try directed.notice(alloc, forward);
            while (true) {
                const pass = directed.poll();
                const keys = pass.lane(0);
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
    var refs: [1]?content.ContentReference = .{null};
    meter.start();
    _ = try db.queue().run(Submission.selectBirthHeld, .{ db, Submission{ .parent = pair.to.ref, .source = .configure, .key = "new", .digest = @splat(0) } });
    try meter.stop(.selectBirth);
    meter.start();
    _ = try db.queue().run(discoverPagesHeld, .{ db, null, null });
    try meter.stop(.discoverPages);
    meter.start();
    _ = try db.queue().run(heldReferenceHeld, .{ db, pair.to, arena.allocator() });
    try meter.stop(.heldReference);
    meter.start();
    try std.testing.expectEqual(.empty, try db.queue().write(drainResultHeld, .{ db, pair.to, null, core.Faults{} }));
    try meter.stop(.drainResult);
    meter.start();
    try db.queue().run(mailPreflightHeld, .{ db, &keys, scratch, &preview, &refs, arena.allocator() });
    try meter.stop(.mailPreflight);
    meter.start();
    const result = (try receive(db, @TypeOf(hook.*), &keys, hook, .{}))[0].delivered;
    try meter.stop(.receiveMail);
    meter.start();
    try db.queue().write(forgetMailHeld, .{ db, &[_]mail.DeliveryToken{result.token} });
    try meter.stop(.forgetMail);
}
