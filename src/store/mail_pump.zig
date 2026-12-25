const std = @import("std");
const capture = @import("domain/mail_capture.zig");
const core = @import("Store.zig");
const Store = core.Store;
const Lane = core.Lane;
const transition = @import("transition.zig");
const ready = @import("mail_ready.zig");
const protocol = @import("session_mail.zig");
const mail = @import("domain/mail.zig");
const commands = @import("domain/command.zig");
const mail_round = @import("mail_round.zig");
const claims = @import("domain/birth_claim.zig");
const Capture = @import("domain/skills.zig").MessageCapture;
const Reader = @import("domain/reads.zig").EdgeReadAccess;
const Id = @import("../change_ring.zig").Id;
const Binder = Store.Binder;

pub const driver: @FieldType(Store, "mail") = .{
    .configure = Producer(commands.Configure).submitDispatched,
    .submit_message = submitMessage,
    .send = mail_round.Hop.send,
    .start_agent = Producer(commands.StartAgent).submit,
    .poll = poll,
    .finish_parked = finishParked,
};

fn finishParked(db: *Store) !void {
    const owner = &db.mailState().owner;
    owner.claim(db.io);
    defer owner.release(db.io);
    return mail_round.finishParked(db);
}

fn poll(db: *Store, bind: ?Binder, prepared: ?*const Capture, faults: core.Faults) !bool {
    const self = db.mailState();
    self.owner.claim(db.io);
    defer self.owner.release(db.io);
    const park = @import("builtin").is_test and prepared == null and self.testing.park;
    if (mail_round.parkedRound(self)) |round| return mail_round.advance(db, round, park);
    const idle = self.cursor == null and self.held == null;
    const pairs = self.pairs.pending();
    const waiting = self.results_waiting or pairs.blocked;
    const start = idle and (self.notice_pending.swap(false, .acquire) or (waiting and self.generation != db.commitGeneration()));
    if (!start and idle and !pairs.queued) return false;
    var round: mail_round.Round = .{ .start = start, .discovers = start or !idle, .bind = bind, .prepared = prepared, .faults = faults };
    return mail_round.advance(db, &round, park);
}

const Submission = struct {
    parent: Id,
    source: @import("domain/creation.zig").Source,
    key: []const u8,
    digest: [32]u8,

    fn selectBirthHeld(lane: *Lane, input: Submission) !claims.Selection {
        const self = lane.host;
        const entry = try core.enter(lane, .selectBirth, .none);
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
    return transition.apply(lane, .configure, commands.Configure, forHost(lane.host, input), faults);
}

fn submitMessage(db: *Store, dispatch: Store.MessageDispatch, input: commands.SubmitMessage.Input, faults: core.Faults) !void {
    return Producer(commands.SubmitMessage).submitDispatched(db, input, faults, dispatch);
}

fn submitMessageWithModelHeld(lane: *Lane, input: commands.SubmitMessage.Input, faults: core.Faults) !commands.SubmitMessage.Result {
    return transition.apply(lane, .submitMessageWithModel, commands.SubmitMessage, forHost(lane.host, input), faults);
}

fn startAgentHeld(lane: *Lane, input: commands.StartAgent.Input, faults: core.Faults) !commands.StartAgent.Result {
    return transition.apply(lane, .startAgent, commands.StartAgent, forHost(lane.host, input), faults);
}

fn makeBirth(db: *Store, comptime T: type, pending: Submission, input: T.Input, faults: core.Faults) mail_round.Birth {
    return .{ .request = .{ .io = db.io, .parent = pending.parent, .key = pending.key, .digest = pending.digest, .source = pending.source }, .faults = faults, .command = if (T == commands.StartAgent) .{ .agent = forHost(db, input) } else if (T == commands.Configure) .{ .configure = forHost(db, input) } else .{ .message = forHost(db, input) } };
}

pub fn agentBirth(db: *Store, input: commands.StartAgent.Input, buffer: []u8, faults: core.Faults) mail_round.Birth {
    return makeBirth(db, commands.StartAgent, submissionFor(commands.StartAgent, input, buffer).?, input, faults);
}

pub fn clientBirth(db: *Store, comptime T: type, input: T.Input, faults: core.Faults) ?mail_round.Birth {
    var buffer: [128]u8 = undefined;
    return makeBirth(db, T, submissionFor(T, input, &buffer) orelse return null, input, faults);
}

fn Producer(comptime T: type) type {
    return struct {
        const job = if (T == commands.Configure) configureHeld else if (T == commands.SubmitMessage) submitMessageWithModelHeld else startAgentHeld;
        fn reserve(lane: *Lane, pending: Submission, birth: *mail_round.Birth) !?commands.AgentStart {
            if (birth.state == .selection) try birth.step(.{ .selected = try Submission.selectBirthHeld(lane, pending) });
            if (birth.state != .reservation) return null;
            const input = if (T == commands.StartAgent) birth.command.agent else if (T == commands.Configure) birth.command.configure else birth.command.message;
            const result = try job(lane, input, birth.faults);
            return if (T == commands.StartAgent) result else null;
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
            if (T != commands.StartAgent and submission == null) {
                var client: core.Mutation(T) = .{ .input = forHost(db, input), .faults = faults };
                if (try lane.post(&client.loan, input.command.session.slice(), dispatch)) return;
            }
            const pending = submission orelse return db.queue().write(job, lane, .{ input, faults });
            var birth = makeBirth(db, T, pending, input, faults);
            if (!try birth.submit(db)) {
                if (dispatch == .host) return error.MultiLaneDispatchUnavailable;
                const owner = &db.mailState().owner;
                owner.claim(db.io);
                defer owner.release(db.io);
                try drive(db, lane, pending, &birth);
            }
            if (T == commands.StartAgent) return birth.agent;
        }

        fn drive(db: *Store, lane: *Lane, pending: Submission, birth: *mail_round.Birth) !void {
            const reserved = try db.queue().write(reserve, lane, .{ pending, birth });
            if (birth.state == .reservation) try birth.step(.{ .reserved = reserved });
            if (!db.queue().groupedForTesting() or birth.next() != null) try db.settle();
            while (birth.next()) |key| {
                var work: mail_round.Work = .{ .create = birth.hook() };
                try mail_round.deliverWaiting(db, &work, &.{key}, .{});
                try birth.step(.{ .delivered = try work.delivered() });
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
    var input: capture.Input = .{ .io = db.io, .files = undefined, .source = .{ .held = pair.to } };
    input.start(&pair.to.ref);
    defer input.deinit();
    var prepare: capture.Prepare = .{ .input = &input };
    var run: transition.Run(capture.Prepare) = undefined;
    meter.start();
    try std.testing.expect(run.beginUnit(db.bindTo(&pair.to.ref), .prepareMail, &prepare, .{}));
    while (!run.settled()) run.awaitAnswer();
    run.finishUnit();
    try run.answer;
    try meter.stop(.prepareMail);
    meter.start();
    const results = try mail_round.receiveWrite(db, @TypeOf(hook.*), &keys, hook, .{});
    try db.settle();
    const result = results[0].delivered;
    try meter.stop(.receiveMail);
    meter.start();
    try db.queue().write(mail_round.forgetMailHeld, db.bindTo(&result.token.address.pair.from.ref), .{&[_]mail.DeliveryToken{result.token}});
    try meter.stop(.forgetMail);
}
