const std = @import("std");
const testing = @import("../testing.zig");
const store = @import("../Store.zig");
const actions = @import("../domain/action.zig");
const creation = @import("../domain/creation.zig");
const skills = @import("../domain/skills.zig");
const wire = @import("../../content_custody.zig");
const commands = @import("../domain/command.zig");
const fixtures = @import("../tests.zig");
const bounded = @import("../../bounded.zig");
const Ref = bounded.Bounded(@import("../../session_id.zig").bytes);

fn issueBirth(storage: *store.Store) !u64 {
    const Issue = struct {
        pub const Guards = error{};
        seq: u64 = 0,

        pub fn step(self: *@This(), r: anytype, _: u32) !fixtures.TestingAsk {
            r.resetDeclarations();
            self.seq = try r.identity(.birth_id);
            return .commit;
        }
    };
    const entry = try store.enterFixture(storage.testingLane(), .none);
    defer entry.release();
    var issue: Issue = .{};
    try fixtures.TestingScript(Issue).run(&entry, &issue);
    return issue.seq;
}

fn expectOnlyChange(storage: *store.Store, since: u64, session: []const u8) !void {
    const ring = storage.lockChanges();
    defer storage.unlockChanges();
    var changed = ring.walk(since).entries;
    try std.testing.expectEqualStrings(session, &changed.next().?.session);
    try std.testing.expect(changed.next() == null);
}

const task = "inspect the build";
const initial: skills.Initial = .{ .ready = .{ .encoded = "catalog metadata", .instruction = "catalog instruction" } };
const bound: skills.MessageCapture = .{ .bound = .{
    .skills = &.{ .{ .name = "review", .bytes = "review notes" }, .{ .name = "build", .bytes = "build notes" } },
    .agents_md = &.{
        .{ .directory = "/work", .text = "first" },
        .{ .directory = "/work/lib", .text = "first" },
        .{ .directory = "/work", .text = "first" },
        .{ .directory = "/work", .text = "other" },
        .{ .directory = "/work", .text = "first" },
        .{ .directory = "/work", .text = "first" },
    },
} };

const Agent = struct {
    parent: Ref,
    binding: actions.ActionAttemptBinding,

    fn propose(storage: *store.Store, tmp: *std.testing.TmpDir, pair: bool) !Agent {
        var path: [@import("../../protocol.zig").max_workspace_bytes]u8 = undefined;
        var create = try testing.completeConfiguration("parent", "", try testing.canonicalCwd(std.testing.io, &path), "model-a");
        create.configuration.tools = try .of(&.{"start_agent"});
        const parent = (try storage.configure(&create, .{})).accepted.session;
        try testing.submitTestMessage(storage, tmp, "input", "input", parent.slice(), "start the agent");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        const calls = [_]fixtures.TestingCall{
            .{ .item_id = "item", .name = "start_agent", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            .{ .item_id = "other", .name = "start_agent", .encoded_call_id = "local", .decoded_call_id = "local", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        };
        try fixtures.settleCallsForTesting(storage, tmp, model, "call", calls[0..if (pair) @as(usize, 2) else 1]);
        return .{ .parent = try .from(parent.slice()), .binding = (try storage.nextCoreWork(.fromFree(1, true))).?.action.binding };
    }

    fn expectResult(self: *const Agent, storage: *store.Store, child: ?[]const u8, claim: ?u64) !void {
        const id = self.binding.action_id;
        const code: []const u8 = if (child == null) "failed" else "succeeded";
        const result = try testing.queryU64(storage, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1 AND resolution_code=?2 AND coalesce(peer_outbox_id,0)=?3 AND attempt_ordinal=0", .{ id, code, claim orelse 0 });
        var buffer: [64]u8 = undefined;
        const expected = if (child) |ref| try std.fmt.bufPrint(&buffer, "Started {s}.", .{ref}) else "Agent creation aborted.";
        try fixtures.expectContent(storage, try fixtures.testingContentReference(storage, result), expected);
        if (child) |ref| {
            try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND outcome_text='Started ' AND outcome_link_at=8 AND outcome_link_session=?2 AND outcome_completion=?3", .{ id, ref, @as(u64, @backingInt(@import("../../tool_presentation.zig").Completion.sent)) }));
        } else try std.testing.expectEqual(1, try testing.queryU64(storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND outcome_text IS NULL AND outcome_link_session IS NULL AND outcome_completion IS NULL", .{id}));
    }
};

fn published(storage: *store.Store) !u64 {
    return testing.queryU64(storage, "SELECT last_seq FROM session_publication WHERE slot=1", .{});
}

test "creation publishes a delayed birth after the faster root and above the list's first page" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store.Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try Ref.from((try testing.configureTestSession(&storage, "parent")).slice());
            var spec = try fixtures.testingAgentSpec(&.{}, "ask");
            spec.parent.state = .value;
            try spec.parent.value.set(parent.slice());
            const command: wire.ConfigureCommand = .{ .configuration = spec, .key = try .from("delayed") };
            const input: Submission = .{ .parent = parent, .source = .configure, .key = command.key.slice(), .digest = command.semanticDigest() };
            var reply: client_reply.ConfigureReply = undefined;
            const posted = try input.send(&storage, commands.Configure, .{ .io = storage.io, .served = storage.servedSet(), .tools = storage.hostTools(), .command = &command, .preset = null, .initial_skills = null, .reload_capture = null, .allocator = std.testing.allocator, .committed = null, .reply = &reply, .receipt = null });
            const birth = posted.pair.to.id;
            try std.testing.expectEqual(1, try published(&storage));
            const width = @import("../../protocol.zig").session_list_page_size;
            var first: [width][6]u8 = undefined;
            first[0] = posted.pair.from.ref;
            for (first[1..], 1..) |*ref, index| {
                var buffer: [32]u8 = undefined;
                const key = try std.fmt.bufPrint(&buffer, "page-{d}", .{index});
                ref.* = (try testing.configureTestSession(&storage, key)).slice()[0..6].*;
            }
            const fast = try testing.configureTestSession(&storage, "fast");
            const page = try fixtures.TestingListing.read(&storage, &tmp, .{});
            var newest_first: [width][6]u8 = undefined;
            newest_first[0] = fast.slice()[0..6].*;
            for (newest_first[1..], 0..) |*ref, index| ref.* = first[width - 1 - index];
            try page.expectReferences(&newest_first);
            const cursor = page.next.?;
            try std.testing.expectEqual(2, cursor.before);
            try std.testing.expectEqual(width + 1, try published(&storage));
            const since = storage.recordedGeneration();
            var driver: Driver = .{ .storage = &storage };
            defer driver.deinit();
            var hook: creation_mail.Hook = .{};
            try std.testing.expectEqual(1, try driver.discover());
            try std.testing.expectEqual(1, try driver.deliver(&hook, true, .{}));
            try expectOnlyChange(&storage, since, &posted.pair.to.ref);
            try std.testing.expectEqual(1, try driver.deliver(&hook, false, .{}));
            const end = try published(&storage);
            try std.testing.expectEqual(width + 2, end);
            const tail = try fixtures.TestingListing.read(&storage, &tmp, cursor);
            try tail.expectReferences(&.{first[0]});
            const later = try fixtures.TestingListing.read(&storage, &tmp, .{ .since = page.since });
            var changed = [_][6]u8{ posted.pair.from.ref, posted.pair.to.ref };
            std.mem.sort([6]u8, &changed, {}, fixtures.testingIdLess);
            try later.expectReferences(&changed);
            const fresh = try fixtures.TestingListing.read(&storage, &tmp, .{});
            const rest = try fixtures.TestingListing.read(&storage, &tmp, fresh.next.?);
            try std.testing.expectEqualSlices(u8, &posted.pair.to.ref, &fresh.references[0]);
            try std.testing.expectEqualSlices(u8, fast.slice(), &fresh.references[1]);
            try rest.expectReferences(&.{ first[1], first[0] });
            try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session s WHERE s.session_ref=?4 AND s.birth_id=?1 AND s.created_seq=?2 AND s.parent_birth=?3 AND NOT EXISTS(SELECT 1 FROM session_origin o WHERE o.birth_id=s.birth_id)", .{ birth, end, posted.pair.from.id, @as([]const u8, &posted.pair.to.ref) }));
            try std.testing.expectEqual(end, try testing.queryU64(&storage, "SELECT count(DISTINCT birth_id) FROM session", .{}));
            try std.testing.expectEqual(end, try testing.queryU64(&storage, "SELECT birth_id_mark FROM store_lane WHERE lane=0", .{}));
        }
    }.run);
}

test "creation publication counts a range once and rejects exhaustion" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store.Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            try testing.exec(&storage, "UPDATE session_publication SET last_seq=9223372036854775804", .{});
            try allocate(&storage, 3);
            try std.testing.expectEqual(std.math.maxInt(i64), try published(&storage));
            try std.testing.expectError(error.CorruptStore, allocate(&storage, 1));
        }

        fn allocate(storage: *store.Store, count: u64) !void {
            const Batch = struct {
                pub const Guards = error{};
                count: u64,
                publication: @import("../domain/configuration.zig").Publication = undefined,

                pub fn step(self: *@This(), r: anytype, ran: u32) !fixtures.TestingAsk {
                    if (ran == 0) {
                        try self.publication.allocate(r, self.count);
                        return .round;
                    }
                    for (0..3) |ordinal| try std.testing.expectEqual(9223372036854775805 + @as(u64, ordinal), (try self.publication.at(ordinal)).value);
                    try std.testing.expectError(error.CorruptStore, self.publication.at(3));
                    return .commit;
                }
            };
            const entry = try store.enterFixture(storage.testingLane(), .none);
            defer entry.release();
            var batch: Batch = .{ .count = count };
            try fixtures.TestingScript(Batch).run(&entry, &batch);
        }
    }.run);
}

const birth_claim = @import("../domain/birth_claim.zig");
const creation_mail = @import("../domain/creation_mail.zig");
const transition = @import("../transition.zig");
const Driver = @import("mail.zig").Driver;
const client_reply = @import("../../command_reply.zig");

const Submission = struct {
    parent: Ref,
    source: creation.Source,
    key: []const u8,
    digest: [32]u8,

    fn select(input: Submission, entry: *const store.Entry, io: std.Io) !birth_claim.Selection {
        var selecting: birth_claim.Select = .{ .input = .{ .io = io, .parent = input.parent.bytes, .key = input.key, .source = input.source, .digest = input.digest } };
        return transition.run(entry, birth_claim.Select, &selecting, .{});
    }

    fn retry(input: Submission, storage: *store.Store) !birth_claim.Selection {
        const entry = try store.enterFixture(storage.testingLane(), .none);
        defer entry.release();
        return input.select(&entry, storage.io);
    }

    fn send(input: Submission, storage: *store.Store, comptime T: type, value: T.Input) !@import("../session_mail.zig").Address {
        const Address = @import("../session_mail.zig").Address;
        const Job = struct {
            plan: ?commands.CreatePlan = null,

            fn commit(lane: *store.Lane, job: *@This(), submission: Submission, original: T.Input) !Address {
                const entry = try store.enterFixture(lane, .none);
                defer entry.release();
                if (job.plan == null) job.plan = .{ .selected = (try submission.select(&entry, lane.host.io)).fresh };
                var t: T = .{ .input = original };
                defer if (@hasDecl(T, "deinit")) t.deinit();
                t.input.plan = &job.plan.?;
                _ = try entry.finishTransaction(T.Ordinary, .{}, transition.run(&entry, T, &t, .{}));
                return job.plan.?.posted orelse error.ExpectedPost;
            }
        };
        var job: Job = .{};
        return storage.queue().write(Job.commit, storage.testingLane(), .{ &job, input, value });
    }
};

test "creation mail K=1 installs and settles each source, loses tokens and arbitrates retries" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for (std.enums.values(creation.Source)) |source| try mailCreation(case, source, .create);
        }
    }.run);
}

test "creation mail abort wins the create watermark and retains both names" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]creation.Source{ .configure, .attached_agent, .standalone_agent }) |source| try mailCreation(case, source, .abort);
        }
    }.run);
}

test "creation mail F refuses a changed claim and cleans up a replaced caller without resolving it" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            try mailCreation(case, .attached_agent, .wrong_claim);
            try mailCreation(case, .standalone_agent, .gone);
        }
    }.run);
}

test "creation mail Stop follows P and a lost C token before F, including abort and gone" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            try mailCreation(case, .attached_agent, .stop);
            try mailCreation(case, .attached_agent, .abort_stop);
        }
    }.run);
}

fn mailCreation(case: *testing.Case, source: creation.Source, scenario: enum { create, abort, wrong_claim, gone, stop, abort_stop }) !void {
    const abort = scenario == .abort or scenario == .abort_stop;
    const stopped = scenario == .stop or scenario == .abort_stop;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store.Store = undefined;
    try testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const agent = if (source.agent()) try Agent.propose(&storage, &tmp, false) else null;
    const parent = if (agent) |a| a.parent else try Ref.from((try testing.configureTestSession(&storage, "parent")).slice());
    var spec = try fixtures.testingAgentSpec(&.{}, "ask");
    spec.parent.state = .value;
    try spec.parent.value.set(parent.slice());
    const configure: wire.ConfigureCommand = .{ .configuration = spec, .key = try .from("config\x00key") };
    const message: wire.MessageCommand = .{ .configuration = spec, .key = try .from("message\x00key") };
    var used: std.atomic.Value(u64) = .init(0);
    var capture: @import("../../InputCapture.zig") = undefined;
    var saving: @import("../domain/content_parts.zig").Saving = undefined;
    if (source == .message) saving = try .init(.{ .captured = try testing.captureTestParts(&tmp, &capture, &used, &.{ .{ .bytes = "first" }, .{ .bytes = "second" } }) });
    defer if (source == .message) capture.close();
    var key: [128]u8 = undefined;
    const submission: Submission = .{
        .source = source,
        .parent = parent,
        .key = if (agent) |a| commands.startAgentKey(&key, a.binding.action_id) else if (source == .message) message.key.slice() else configure.key.slice(),
        .digest = switch (source) {
            .message => message.semanticDigestForInput(saving.reference),
            .configure => configure.semanticDigest(),
            else => commands.startAgentDigest(&@import("../../content_string.zig").digest(task)),
        },
    };
    var config_reply: client_reply.ConfigureReply = undefined;
    var message_reply: client_reply.MessageReply = undefined;
    var receipt: client_reply.CreationConfiguration = undefined;
    var result_buffer: [@import("../../tool_record.zig").HostToolSet.max_refusal_message_bytes]u8 = undefined;
    const posted = switch (source) {
        .configure => try submission.send(&storage, commands.Configure, .{ .io = storage.io, .served = storage.servedSet(), .tools = storage.hostTools(), .command = &configure, .preset = null, .initial_skills = &initial, .reload_capture = null, .allocator = std.testing.allocator, .committed = null, .reply = &config_reply, .receipt = &receipt }),
        .message => try submission.send(&storage, commands.SubmitMessage, .{ .io = storage.io, .served = storage.servedSet(), .tools = storage.hostTools(), .command = &message, .initial_skills = &initial, .captured = &bound, .committed = null, .parts_saving = &saving, .reply = &message_reply, .receipt = &receipt }),
        else => try submission.send(&storage, commands.StartAgent, .{ .io = storage.io, .served = storage.servedSet(), .tools = storage.hostTools(), .caller = parent.slice(), .task = task, .attached = source == .attached_agent, .configuration = &spec, .binding = agent.?.binding, .initial_skills = &initial, .captured = &bound, .committed = null, .choice = .{ .model = "model-a", .connection = "codex" }, .result_buffer = &result_buffer }),
    };
    const child: []const u8 = &posted.pair.to.ref;
    const count = testing.queryU64;
    try std.testing.expectEqualDeep(posted, (try submission.retry(&storage)).join);
    var conflict = submission;
    conflict.digest[0] ^= 1;
    try std.testing.expect(try conflict.retry(&storage) == .conflict);
    if (source == .configure or source == .message) {
        const competing = try fixtures.completeSessionStop(submission.key, parent.slice());
        try std.testing.expect(storage.stopSession(&competing, .{}) == .conflict);
    }
    try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session WHERE session_ref=?1", .{child}));
    try std.testing.expectEqual(@as(u64, @intFromBool(source != .standalone_agent)), try count(&storage, "SELECT count(*) FROM session_child WHERE sender_ref=?1 AND sender_birth=?2 AND child_ref=?3 AND child_birth=?4 AND since IS NULL AND retired=0", .{ parent.slice(), posted.pair.from.id, child, posted.pair.to.id }));
    var driver: Driver = .{ .storage = &storage };
    defer driver.deinit();
    var hook: creation_mail.Hook = .{ .projection = &receipt, .abort = abort };
    if (stopped) {
        const request = try fixtures.completeSessionStop("stop-after-P", parent.slice());
        try std.testing.expectEqual(.pending, storage.stopSession(&request, .{}).accepted.completion);
        try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='stop' AND outbox_id>?1 AND target_birth=?2", .{ posted.id, posted.pair.to.id }));
    }
    try std.testing.expectEqual(1, try driver.discover());
    try std.testing.expectEqual(1, try driver.deliver(&hook, true, .{}));
    try std.testing.expectEqualDeep(posted, (try submission.retry(&storage)).join);
    try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='reply'", .{}));
    hook.abort = !abort;
    try std.testing.expectEqual(1, try driver.deliver(&hook, false, .{}));
    if (stopped) {
        var tree: @import("../domain/tree_mail.zig").Hook = .{};
        try std.testing.expectEqual(@as(u64, @intFromBool(!abort)), try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='owed' AND sender_birth=?1", .{posted.pair.to.id}));
        try std.testing.expectEqual(1, try driver.deliver(&tree, true, .{}));
        try std.testing.expectEqual(1, try driver.deliver(&tree, false, .{}));
        try std.testing.expectEqual(@as(u64, @intFromBool(!abort)), try count(&storage, "SELECT count(*) FROM command WHERE session_ref=?1 AND parent_caused=1 AND admission_cutoff>0", .{child}));
        try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code IS NULL AND peer_outbox_id=?1", .{posted.id}));
        var reverse: Driver = .{ .storage = &storage };
        defer reverse.deinit();
        try std.testing.expectEqual(1, try reverse.discover());
        try std.testing.expectEqual(1, try reverse.deliver(&hook, false, .{}));
        try std.testing.expectEqual(1, try reverse.deliver(&tree, false, .{}));
        if (!abort) {
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_child e JOIN admission m ON m.session_ref=e.child_ref WHERE e.since=m.admitted_at", .{}));
            try std.testing.expectEqual(1, try reverse.deliver(&tree, false, .{}));
        }
        try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_child WHERE since IS NOT NULL", .{}));
        try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
        try std.testing.expectEqual(@as(u64, @intFromBool(abort)), try count(&storage, "SELECT count(*) FROM session_child WHERE retired=1 AND child_birth=?1", .{posted.pair.to.id}));
        return;
    }
    try std.testing.expectEqual(1, try driver.discover());
    try std.testing.expectEqual(@as(u64, @intFromBool(!abort)), try count(&storage, "SELECT count(*) FROM session WHERE session_ref=?1 AND birth_id=?2 AND created_seq=2", .{ child, posted.pair.to.id }));
    try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_received WHERE through_id=?1", .{posted.id}));
    if (scenario == .wrong_claim) {
        try testing.exec(&storage, "UPDATE action_operation SET peer_outbox_id=peer_outbox_id+1", .{});
        try std.testing.expectError(error.SessionDamaged, driver.deliver(&hook, false, .{}));
        try std.testing.expect(!storage.isFenced() and hook.result == null);
        return;
    }
    if (scenario == .gone) {
        try fixtures.replaceSessionBirth(&storage, parent.slice());
        _ = try driver.deliver(&hook, false, .{});
        try std.testing.expect(hook.result == null);
        try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM birth_reservation WHERE request_id IS NOT NULL OR NOT EXISTS(SELECT 1 FROM command c WHERE c.command_key=birth_reservation.command_key)", .{}));
        try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code IS NULL AND peer_outbox_id=?1", .{posted.id}));
        return;
    }
    if (source == .message) try testing.failReadsOf(&storage, "session_revision");
    _ = try driver.deliver(&hook, true, .{});
    const result = hook.result orelse return error.MissingAnswer;
    _ = try driver.deliver(&hook, false, .{});
    try std.testing.expect(hook.result == null);
    if (source == .message) try testing.restoreReadsOf(&storage, "session_revision");
    if (!abort and (source == .message or source == .attached_agent)) {
        try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='owed'", .{}));
        var tree: @import("../domain/tree_mail.zig").Hook = .{};
        try std.testing.expectEqual(1, try driver.deliver(&tree, false, .{}));
        try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_child e JOIN admission m ON m.session_ref=e.child_ref WHERE e.since=m.admitted_at", .{}));
    }
    try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
    try std.testing.expectEqual(2, try count(&storage, "SELECT count(*) FROM session_received", .{}));
    try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM birth_reservation WHERE request_id IS NULL", .{}));
    try std.testing.expectEqual(@as(u64, @intFromBool(!abort and source != .standalone_agent)), try count(&storage, "SELECT count(*) FROM session_child WHERE child_ref=?1 AND retired=0", .{child}));
    try std.testing.expectEqual(if (abort) birth_claim.Selection.aborted else birth_claim.Selection.existing_command, std.meta.activeTag(try submission.retry(&storage)));
    if (agent) |a| {
        try std.testing.expectEqual(if (abort) commands.AgentStart.failed else commands.AgentStart.started, result.agent);
        try a.expectResult(&storage, if (abort) null else child, posted.id);
        if (!abort) try std.testing.expectEqualStrings("codex", (try storage.modelConnectionChoice(parent.slice(), "model-a")).?.slice());
    } else if (abort) try std.testing.expect(result == .aborted) else if (source == .configure) {
        try std.testing.expectEqualStrings(child, result.configure.session.slice());
        try std.testing.expect(result.configure.created and result.configure.revision == 1 and !result.configure.replayed);
        try std.testing.expect(result.configure.configuration.?.workspace.len == 0);
    } else {
        try std.testing.expectEqualStrings(child, result.message.session.slice());
        try std.testing.expectEqualDeep(saving.reference.identity(), result.message.content.identity());
        try std.testing.expect(!result.message.replayed and result.message.content == .parts);
        try std.testing.expectEqual(result.message.admission_id, try count(&storage, "SELECT admission_id FROM admission WHERE session_ref=?1", .{child}));
    }
}

test "a creation whose frame cannot be read is left out, and another chat's mail is delivered" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store.Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try Ref.from((try testing.configureTestSession(&storage, "parent")).slice());
            const healthy = try testing.configureTestSession(&storage, "healthy");
            const from = try fixtures.configurePeerSender(&storage, "sender");
            var spec = try fixtures.testingAgentSpec(&.{}, "ask");
            spec.parent.state = .value;
            try spec.parent.value.set(parent.slice());
            const command: wire.ConfigureCommand = .{ .configuration = spec, .key = try .from("too-large") };
            const input: Submission = .{ .parent = parent, .source = .configure, .key = command.key.slice(), .digest = command.semanticDigest() };
            var reply: client_reply.ConfigureReply = undefined;
            _ = try input.send(&storage, commands.Configure, .{ .io = storage.io, .served = storage.servedSet(), .tools = storage.hostTools(), .command = &command, .preset = null, .initial_skills = null, .reload_capture = null, .allocator = std.testing.allocator, .committed = null, .reply = &reply, .receipt = null });
            const first = try fixtures.proposeMessageAgentCalls(&storage, &tmp, from.slice(), &.{.{ .id = healthy.slice(), .text = "one" }});
            try std.testing.expect(try storage.sendAgentMessage(first, healthy.slice(), .{}) == .queued);
            const frame = try testing.queryU64(&storage, "SELECT content_id FROM session_mail WHERE kind='create'", .{});
            try testing.handDelete(&storage, "UPDATE content SET byte_length=1048576 WHERE content_id=?1", .{frame});
            try testing.drainPeerMail(&storage);
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectEqual(1, (try storage.inspectSessionForTesting(healthy.slice())).pending_messages);
        }
    }.run);
}

test "creation mail C rollback preserves the request and spends no publication" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store.Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            var opened = true;
            defer if (opened) storage.close() catch unreachable;
            const parent = try Ref.from((try testing.configureTestSession(&storage, "parent")).slice());
            var spec = try fixtures.testingAgentSpec(&.{}, "ask");
            spec.parent.state = .value;
            try spec.parent.value.set(parent.slice());
            const command: wire.ConfigureCommand = .{ .configuration = spec, .key = try .from("rollback") };
            const input: Submission = .{ .parent = parent, .source = .configure, .key = command.key.slice(), .digest = command.semanticDigest() };
            var reply: client_reply.ConfigureReply = undefined;
            _ = try issueBirth(&storage);
            const posted = try input.send(&storage, commands.Configure, .{ .io = storage.io, .served = storage.servedSet(), .tools = storage.hostTools(), .command = &command, .preset = null, .initial_skills = null, .reload_capture = null, .allocator = std.testing.allocator, .committed = null, .reply = &reply, .receipt = null });
            var driver: Driver = .{ .storage = &storage };
            defer driver.deinit();
            var hook: creation_mail.Hook = .{};
            try std.testing.expectEqual(1, try driver.discover());
            try std.testing.expectError(error.InjectedCommitFailure, driver.deliver(&hook, false, .{ .before_commit = true }));
            try storage.close();
            opened = false;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            opened = true;
            try std.testing.expectEqualDeep(posted, (try input.retry(&storage)).join);
            try std.testing.expectEqual(1, try published(&storage));
            try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
            try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM session_received", .{}));
            try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='reply'", .{}));
            const since = storage.recordedGeneration();
            try std.testing.expectEqual(1, try driver.deliver(&hook, false, .{}));
            try expectOnlyChange(&storage, since, &posted.pair.to.ref);
            try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session_child WHERE sender_ref=?1 AND sender_birth=?2 AND child_ref=?3 AND child_birth=?4 AND retired=0 AND since IS NULL", .{ parent.slice(), posted.pair.from.id, @as([]const u8, &posted.pair.to.ref), posted.pair.to.id }));
            try std.testing.expectEqual(2, try published(&storage));
            try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM session WHERE birth_id=?1 AND created_seq=2", .{posted.pair.to.id}));
        }
    }.run);
}
