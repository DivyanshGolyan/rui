const std = @import("std");
const core = @import("Store.zig");
const Store = core.Store;
const Lane = core.Lane;
const transition = @import("transition.zig");
const commands = @import("domain/command.zig");
const mail_round = @import("mail_round.zig");
const Id = @import("../change_ring.zig").Id;

pub const driver: @FieldType(Store, "mail") = .{
    .configure = Producer(commands.Configure).submitDispatched,
    .submit_message = submitMessage,
    .send = mail_round.Hop.send,
    .start_agent = Producer(commands.StartAgent).submit,
};

const Submission = struct {
    parent: Id,
    source: @import("domain/creation.zig").Source,
    key: []const u8,
    digest: [32]u8,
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

fn makeBirth(db: *Store, comptime T: type, pending: Submission, input: T.Input, faults: core.Faults) mail_round.Birth {
    const grouped = @import("builtin").is_test and db.queue().groupedForTesting();
    return .{ .loan = .{ .kind = .mail, .leaves_process = !grouped }, .request = .{ .io = db.io, .parent = pending.parent, .key = pending.key, .digest = pending.digest, .source = pending.source }, .faults = faults, .command = if (T == commands.StartAgent) .{ .agent = forHost(db, input) } else if (T == commands.Configure) .{ .configure = forHost(db, input) } else .{ .message = forHost(db, input) } };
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
                if (try lane.offer(&client.loan, input.command.session.slice(), dispatch)) return;
            }
            const pending = submission orelse return db.queue().write(job, lane, .{ input, faults });
            var birth = makeBirth(db, T, pending, input, faults);
            const served = @import("builtin").is_test and dispatch == .direct and try @import("testing_live.zig").birth(std.testing.allocator, db, &birth);
            if (!served and !try birth.submit(db)) return error.MultiLaneDispatchUnavailable;
            if (T == commands.StartAgent) return birth.agent;
        }
    };
}
