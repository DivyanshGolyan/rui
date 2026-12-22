const std = @import("std");
const core = @import("Store.zig");
const Store = core.Store;
const Lane = core.Lane;
const transition = @import("transition.zig");
const ready = @import("mail_ready.zig");
const protocol = @import("session_mail.zig");
const mail = @import("domain/mail.zig");
const commands = @import("domain/command.zig");
const mail_seat = @import("mail_seat.zig");
const mail_round = @import("mail_round.zig");
const claims = @import("domain/birth_claim.zig");
const Capture = @import("domain/skills.zig").MessageCapture;
const Reader = @import("domain/reads.zig").EdgeReadAccess;
const Id = @import("../change_ring.zig").Id;
const alloc = std.heap.c_allocator;
const Binder = Store.Binder;

pub const driver: @FieldType(Store, "mail") = .{
    .configure = Producer(commands.Configure).submit,
    .submit_message = submitMessage,
    .start_agent = Producer(commands.StartAgent).submit,
    .poll = poll,
    .finish_parked = mail_round.finishParked,
};

fn poll(db: *Store, bind: ?Binder, prepared: ?*const Capture, faults: core.Faults) !bool {
    const seat = &db.mailState().seat;
    return mail_seat.serve(seat, db.io, null, pollBody, .{ db, bind, prepared, faults, prepared == null and mail_seat.ownedHere(seat) });
}

fn announce(context: *anyopaque) void {
    const db: *Store = @ptrCast(@alignCast(context));
    db.peerCommitted();
}

fn pollBody(db: *Store, bind: ?Binder, prepared: ?*const Capture, faults: core.Faults, park: bool) !bool {
    const self = db.mailState();
    const ran = mail_seat.runQueued(&self.seat, db.io);
    if (mail_round.parkedRound(self)) |round| return (try mail_round.advance(db, round, park)) or ran;
    const idle = self.cursor == null and self.held == null;
    const pairs = self.pairs.pending();
    const waiting = self.results_waiting or pairs.blocked;
    const start = idle and (self.notice_pending.swap(false, .acquire) or (waiting and self.generation != db.commitGeneration()));
    if (!start and idle and !pairs.queued) return ran;
    var round: mail_round.Round = .{ .start = start, .discovers = start or !idle, .bind = bind, .prepared = prepared, .faults = faults };
    return (try mail_round.advance(db, &round, park)) or ran;
}

fn soleKeys(pass: *const ready.Pass) []const ready.Key {
    if (pass.count != 1) return &.{};
    for (&pass.by_lane) |*cohort| if (cohort.len != 0) return cohort.slice();
    return &.{};
}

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

fn submitMessage(db: *Store, dispatch: Store.MessageDispatch, input: commands.SubmitMessage.Input, faults: core.Faults) !void {
    return Producer(commands.SubmitMessage).submitDispatched(db, input, faults, dispatch);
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
            return submitDispatched(db, input, faults, .direct);
        }

        fn submitDispatched(db: *Store, input: T.Input, faults: core.Faults, dispatch: Store.MessageDispatch) !T.Result {
            var buffer: [128]u8 = undefined;
            const submission = submissionFor(T, input, &buffer);
            const lane = try destination(db, input, submission);
            if (T != commands.StartAgent and db.lanes().len > 1 and submission == null) {
                var client: core.Mutation(T) = .{ .input = forHost(db, input), .faults = faults };
                if (try lane.post(&client.loan, input.command.session.slice(), dispatch)) return;
            }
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
                var work: mail_round.Work = .{ .create = .{ .projection = if (T != commands.StartAgent) input.receipt else null } };
                try mail_round.deliverWaiting(db, &work, keys, .{});
                const sent = std.meta.eql(key, forward);
                if (work.headBlocked() or (work.count == 0 and (!sent or fresh))) return error.CorruptStore;
                if (sent and (work.count == 0 or work.headMatches(address.id))) {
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
    _ = try db.queue().run(mail_round.discoverMailHeld, db.bind(), .{null});
    try meter.stop(.discoverMail);
    meter.start();
    _ = try mail_round.discoverResults(db, null);
    try meter.stop(.discoverResults);
    meter.start();
    _ = try db.queue().run(mail_round.heldBindingHeld, db.bindTo(&pair.to.ref), .{ pair.to, arena.allocator() });
    try meter.stop(.heldBinding);
    meter.start();
    try std.testing.expectEqual(.empty, try db.queue().write(mail_round.drainResultHeld, db.bindTo(&pair.to.ref), .{ pair.to, null, core.Faults{} }));
    try meter.stop(.drainResult);
    meter.start();
    try db.queue().run(mail_round.mailPreflightHeld, db.bindTo(&keys[0].target), .{ &keys, scratch, &preview, &bindings, arena.allocator() });
    try meter.stop(.mailPreflight);
    meter.start();
    const results = try mail_round.receiveWrite(db, @TypeOf(hook.*), &keys, hook, .{});
    try db.settle();
    const result = results[0].delivered;
    try meter.stop(.receiveMail);
    meter.start();
    try db.queue().write(mail_round.forgetMailHeld, db.bindTo(&result.token.address.pair.from.ref), .{&[_]mail.DeliveryToken{result.token}});
    try meter.stop(.forgetMail);
}
