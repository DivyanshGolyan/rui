const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const testing_live = @import("../testing_live.zig");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const action_domain = @import("../domain/action.zig");
const command_domain = @import("../domain/command.zig");
const content_domain = @import("../domain/content.zig");
const content_value = @import("../../content_value.zig");
const store_testing = @import("../testing.zig");
const AcceptedMessage = command_domain.AcceptedMessage;
const ActionExecutionInput = action_domain.ActionExecutionInput;
const ContentReader = content_domain.ContentReader;
const TestingPage = store_testing.TestingPage;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const completeMessage = store_testing.completeMessage;
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;
const TestingCommits = shared_fixtures.TestingCommits;
const settleTwoActionsForTesting = shared_fixtures.settleTwoActionsForTesting;
const testingBytesContent = shared_fixtures.testingBytesContent;
const testingListRow = shared_fixtures.testingListRow;

test "a creating Message with require_model creates nothing without a model" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const settings = try completeConfiguration("composer", "", workspace, "model-a");
            var message: wire_request.MessageCommand = .{ .configuration = settings.configuration, .require_model = true };
            try message.key.set("composer");
            message.text = try testingBytesContent(&tmp, "composer-message", "start here");
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;

            storage.servedSet().* = protocol.Served{};
            const refused = storage.submitMessageWithModel(&message, null, .{});
            try std.testing.expectEqual(protocol.MessageRejection.model_capability_unavailable, refused.rejected.code);
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
            storage.servedSet().* = protocol.servedBuiltIns(.endpoint);
            try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}).rejected.replayed);
            var unconditional = message;
            unconditional.require_model = false;
            try std.testing.expect(storage.submitMessageWithModel(&unconditional, null, .{}) == .conflict);

            var accepted = message;
            try accepted.key.set("composer-ready");
            const reply = storage.submitMessageWithModel(&accepted, null, .{});
            try std.testing.expect(reply == .accepted);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
        }
    }.run);
}

test "a Message to an existing Session with require_model is refused only while its provider is unserved" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try store_testing.configureTestSession(&storage, "existing-provider");
            const cases = [_]struct { served: bool, require_model: bool, key: []const u8, file: []const u8 }{
                .{ .served = true, .require_model = false, .key = "existing-served", .file = "existing-served" },
                .{ .served = true, .require_model = true, .key = "existing-served-required", .file = "existing-served-required" },
                .{ .served = false, .require_model = false, .key = "existing-unserved", .file = "existing-unserved" },
                .{ .served = false, .require_model = true, .key = "existing-unserved-required", .file = "existing-unserved-required" },
            };
            for (cases) |item| {
                storage.servedSet().* = (if (item.served) protocol.servedBuiltIns(.endpoint) else protocol.Served{});
                var message: wire_request.MessageCommand = .{ .require_model = item.require_model };
                try message.key.set(item.key);
                try message.session.set(session.slice());
                message.text = try testingBytesContent(&tmp, item.file, "hello again");
                defer message.removeTemporaryContent(std.testing.io) catch unreachable;
                const reply = storage.submitMessageWithModel(&message, null, .{});
                if (!item.served and item.require_model) {
                    try std.testing.expect(reply == .rejected);
                    try std.testing.expectEqual(protocol.MessageRejection.model_capability_unavailable, reply.rejected.code);
                } else {
                    try std.testing.expect(reply == .accepted);
                }
            }
            var changed_condition = wire_request.MessageCommand{ .require_model = true };
            try changed_condition.key.set("existing-served");
            try changed_condition.session.set(session.slice());
            changed_condition.text = try testingBytesContent(&tmp, "existing-changed", "hello again");
            defer changed_condition.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(storage.submitMessageWithModel(&changed_condition, null, .{}) == .conflict);

            var dropped_condition = wire_request.MessageCommand{};
            try dropped_condition.key.set("existing-served-required");
            try dropped_condition.session.set(session.slice());
            dropped_condition.text = try testingBytesContent(&tmp, "existing-dropped", "hello again");
            defer dropped_condition.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(storage.submitMessageWithModel(&dropped_condition, null, .{}) == .conflict);

            storage.servedSet().* = protocol.servedBuiltIns(.endpoint);
            var replay = wire_request.MessageCommand{ .require_model = true };
            try replay.key.set("existing-unserved-required");
            try replay.session.set(session.slice());
            replay.text = try testingBytesContent(&tmp, "existing-replay", "hello again");
            defer replay.removeTemporaryContent(std.testing.io) catch unreachable;
            const replayed = storage.submitMessageWithModel(&replay, null, .{});
            try std.testing.expect(replayed == .rejected);
            try std.testing.expectEqual(protocol.MessageRejection.model_capability_unavailable, replayed.rejected.code);
        }
    }.run);
}

const AdmissionRow = struct {
    name: []const u8,
    setup: enum { active, archived, archiving },
    served_first: bool,
    state: protocol.SessionArchiveState,
    served_replay: bool,
    refused: ?protocol.MessageRejection,
};

fn runningBashSession(storage: *Store, tmp: *std.testing.TmpDir, key: []const u8) !protocol.Bounded(protocol.max_session_bytes) {
    const session = try shared_fixtures.configureTestSessionWithMode(storage, key, "bypass");
    var message_key_buffer: [protocol.max_key_bytes]u8 = undefined;
    const message_key = try std.fmt.bufPrint(&message_key_buffer, "{s}-message", .{key});
    try submitTestMessage(storage, tmp, message_key, message_key, session.slice(), "run Bash");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const calls = [_]shared_fixtures.TestingCall{.{
        .item_id = "bash-item",
        .name = "bash",
        .encoded_call_id = "bash-call",
        .decoded_call_id = "bash-call",
        .encoded_arguments = "{\\\"description\\\":\\\"Run no-op command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}",
        .decoded_arguments = "{\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null}",
    }};
    try shared_fixtures.settleCallsForTesting(storage, tmp, model, key, &calls);
    _ = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?;
    return session;
}

test "a Message with require_model follows the Session's archive state and provider service" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const rows = [_]AdmissionRow{
                .{ .name = "archived", .setup = .archived, .served_first = false, .state = .archived, .served_replay = true, .refused = .model_capability_unavailable },
                .{ .name = "archiving", .setup = .archiving, .served_first = false, .state = .archiving, .served_replay = true, .refused = .session_archiving },
                .{ .name = "unserved", .setup = .active, .served_first = false, .state = .active, .served_replay = true, .refused = .model_capability_unavailable },
                .{ .name = "served", .setup = .active, .served_first = true, .state = .active, .served_replay = false, .refused = null },
            };
            inline for (rows) |row| {
                var session: protocol.Bounded(protocol.max_session_bytes) = undefined;
                switch (row.setup) {
                    .active => session = try store_testing.configureTestSession(&storage, row.name),
                    .archived => {
                        session = try store_testing.configureTestSession(&storage, row.name);
                        var archive: protocol.SessionArchiveCommand = .{ .archived = true };
                        try archive.key.set(row.name ++ "-archive");
                        try archive.session.set(session.slice());
                        try std.testing.expect(storage.archiveSession(&archive, .{}) == .accepted);
                    },
                    .archiving => {
                        session = try runningBashSession(&storage, &tmp, row.name);
                        var archive: protocol.SessionArchiveCommand = .{ .archived = true };
                        try archive.key.set(row.name ++ "-archive");
                        try archive.session.set(session.slice());
                        try std.testing.expect(storage.archiveSession(&archive, .{}) == .accepted);
                    },
                }
                var message: wire_request.MessageCommand = .{ .require_model = true };
                try message.key.set(row.name ++ "-msg");
                try message.session.set(session.slice());
                message.text = try testingBytesContent(&tmp, row.name ++ "-msg", "hello again");
                defer message.removeTemporaryContent(std.testing.io) catch unreachable;

                storage.servedSet().* = (if (row.served_first) protocol.servedBuiltIns(.endpoint) else protocol.Served{});
                const first = storage.submitMessageWithModel(&message, null, .{});
                if (row.refused) |code| {
                    try std.testing.expect(first == .rejected and !first.rejected.replayed);
                    try std.testing.expectEqual(code, first.rejected.code);
                } else {
                    try std.testing.expect(first == .accepted and !first.accepted.replayed);
                }
                const observation = try storage.inspectSessionForTesting(session.slice());
                try std.testing.expect(observation.found);
                try std.testing.expectEqual(row.state, observation.archive_state);

                storage.servedSet().* = (if (row.served_replay) protocol.servedBuiltIns(.endpoint) else protocol.Served{});
                const replay = storage.submitMessageWithModel(&message, null, .{});
                if (row.refused) |code| {
                    try std.testing.expect(replay == .rejected and replay.rejected.replayed);
                    try std.testing.expectEqual(code, replay.rejected.code);
                } else {
                    try std.testing.expect(replay == .accepted and replay.accepted.replayed);
                }
            }
        }
    }.run);
}

fn expectCreationReceipt(expected: @import("../../creation_receipt.zig").Configuration, actual: @import("../../creation_receipt.zig").Configuration) !void {
    try std.testing.expectEqualStrings(expected.connection.slice(), actual.connection.slice());
    try std.testing.expectEqualStrings(expected.model.slice(), actual.model.slice());
    try std.testing.expectEqualDeep(expected.reasoning_effort, actual.reasoning_effort);
    try std.testing.expectEqualStrings(expected.workspace.slice(), actual.workspace.slice());
    try std.testing.expectEqualStrings(expected.tools.slice(), actual.tools.slice());
    try std.testing.expectEqualStrings(expected.loaded_tools.slice(), actual.loaded_tools.slice());
    try std.testing.expectEqual(expected.permission_mode, actual.permission_mode);
    try std.testing.expectEqual(expected.compaction_trigger, actual.compaction_trigger);
}

test "initial Message atomically allocates its Session and replays its original admission" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const settings = try completeConfiguration("start", "", workspace, "model-a");
            var message: wire_request.MessageCommand = .{ .configuration = settings.configuration };
            try message.key.set("start");
            message.text = try testingBytesContent(&tmp, "initial-message", "assignment\x00雪\n\n");
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            const expected_input: content_value.Value = .{ .text = .{ .length = message.text.length, .digest = message.text.digest } };
            var first: AcceptedMessage = undefined;
            var first_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
            {
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const reply = storage.submitMessageWithModelInto(&message, null, &first_receipt, .{});
                try std.testing.expect(reply == .accepted);
                first = reply.accepted;
                try std.testing.expectEqualDeep(expected_input, first.content);
                try std.testing.expect(protocol.validSessionId(first.session.slice()));
                const observed = try store_testing.observeCommandForTesting(&storage, "start");
                try std.testing.expect(observed.target.eql(first.session.slice()));
                try std.testing.expectEqual(first.admission_id, observed.kind.message.?.queue.?.admission_id);
                try std.testing.expectEqualDeep(content_value.Available{ .value = expected_input }, observed.kind.message.?.content);
                try std.testing.expectError(error.ResultNotReady, storage.commandResult("start"));
                try std.testing.expectEqual(@as(u64, 1), (try storage.inspectSessionForTesting(first.session.slice())).pending_messages);
                var changed = message;
                changed.configuration.?.model.value = .{};
                try changed.configuration.?.model.value.set("model-b");
                try std.testing.expect(storage.submitMessageWithModel(&changed, null, .{}) == .conflict);
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
                var refused = message;
                try refused.key.set("invalid-initial-settings");
                refused.configuration.?.workspace.value = .{};
                const rejected = storage.submitMessageWithModel(&refused, null, .{});
                try std.testing.expect(rejected == .rejected);
                try std.testing.expectEqual(protocol.MessageRejection.invalid_workspace, rejected.rejected.code);
                try std.testing.expect(storage.submitMessageWithModel(&refused, null, .{}).rejected.replayed);
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
            }
            {
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                var replay_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
                const replay = storage.submitMessageWithModelInto(&message, null, &replay_receipt, .{}).accepted;
                try std.testing.expect(replay.replayed);
                try std.testing.expectEqual(first.admission_id, replay.admission_id);
                try std.testing.expectEqualDeep(expected_input, replay.content);
                try std.testing.expectEqualStrings(first.session.slice(), replay.session.slice());
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission", .{}));
                var failed = message;
                try failed.key.set("failed-start-commit");
                try std.testing.expect(storage.submitMessageWithModel(&failed, null, .{ .before_commit = true }) == .infrastructure_failure);
                try storage.close();
            }
            {
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                try std.testing.expectEqual(.absent, (try store_testing.observeCommandForTesting(&storage, "failed-start-commit")).status);
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission", .{}));
            }
        }
    }.run);
}

test "message rejections replay before current Session checks without retained input" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Entropy = struct {
                fn random(_: ?*anyopaque, bytes: []u8) std.Io.RandomSecureError!void {
                    @memset(bytes, 0);
                }
            };
            var vtable = std.testing.io.vtable.*;
            vtable.randomSecure = Entropy.random;
            var io = std.testing.io;
            io.vtable = &vtable;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, io);
            defer storage.close() catch unreachable;

            const text = "rejected input";
            const file = try tmp.dir.createFile(std.testing.io, "rejected-message", .{ .read = true });
            try file.writeStreamingAll(std.testing.io, text);
            try file.sync(std.testing.io);
            var message = try completeMessage("rejected-message", "000000", file, text);
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            const rejected = storage.submitMessageWithModel(&message, null, .{});
            try std.testing.expect(rejected == .rejected);
            try std.testing.expectEqual(protocol.MessageRejection.unknown_session, rejected.rejected.code);

            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var configuration = try completeConfiguration("configure-later", "", workspace, "model-a");
            const configured = try storage.configure(&configuration, .{});
            try std.testing.expect(configured == .accepted);
            try std.testing.expectEqualStrings(message.session.slice(), configured.accepted.session.slice());
            const replay = storage.submitMessageWithModel(&message, null, .{});
            try std.testing.expect(replay == .rejected);
            try std.testing.expect(replay.rejected.replayed);
            try std.testing.expectEqual(protocol.MessageRejection.unknown_session, replay.rejected.code);
            try std.testing.expectEqualSlices(u8, &protocol.contentDigest(text), &replay.rejected.content.digest);
            try std.testing.expectEqual(@as(u64, 0), (try storage.inspectSessionForTesting(configured.accepted.session.slice())).pending_messages);

            const observed = try store_testing.observeCommandForTesting(&storage, "rejected-message");
            try std.testing.expect(observed.status == .rejected);
            try std.testing.expect(observed.kind.message == null);
        }
    }.run);
}

test "a peer Message is recorded with the sender Session of the Action that delivered it" {
    try store_testing.forEachEngine(struct {
        fn run(store_case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(store_case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const sender_id = try configureTestSession(&storage, "configure-sender");
            const sender = sender_id.slice();
            _ = try configureTestSession(&storage, "configure-neighbour");
            const allocated_session_1 = try configureTestSession(&storage, "configure-receiver");
            var tools: wire_request.ConfigureCommand = .{};
            try tools.key.set("sender-tools");
            try tools.session.set(sender);
            tools.configuration.tools = try .of(&.{ "bash", "message_agent" });
            tools.configuration.permission_mode.state = .value;
            try tools.configuration.permission_mode.value.set("bypass");
            try std.testing.expect(try storage.configure(&tools, .{}) == .accepted);
            const action = try shared_fixtures.proposeMessageAgent(&storage, &tmp, sender, allocated_session_1.slice(), "look at this\nsecond line");
            try std.testing.expect(try store_testing.sendMessage(&storage, action, allocated_session_1.slice(), null));
            try std.testing.expectEqual(@as(u64, 1), (try storage.inspectSessionForTesting(allocated_session_1.slice())).pending_messages);

            var session: protocol.Bounded(protocol.max_session_bytes) = .{};
            try session.set(allocated_session_1.slice());
            const received = try store_core.activityPageForTesting(&storage, .{ .session = session });
            try std.testing.expectEqual(@as(usize, 1), received.count);
            const peer = received.items[0].value.received.origin.peer;
            try std.testing.expectEqualStrings(sender, peer.session.slice());
            {
                var listed = try testingListRow(&storage, &tmp, allocated_session_1.slice());
                defer listed.deinit();
                try std.testing.expectEqualStrings(sender, listed.get(&.{ "first_message", "sender", "session" }).string);
                try std.testing.expect(listed.get(&.{ "peers", "from_person_at" }) == .null);
            }

            try store_testing.exec(&storage, "UPDATE session SET label='Lead' WHERE session_ref=?1", .{sender});
            const named = try store_core.activityPageForTesting(&storage, .{ .session = session });
            try std.testing.expectEqualStrings("Lead", named.items[0].value.received.origin.peer.label.slice());
            var admitted = (try storage.admitNextModelAttempt(.{})).?;
            var view: TestingPage = undefined;
            view.open(&storage, try admitted.permit.consume());
            defer view.close();
            const entry = (try view.nextEntry(0)).?;
            try std.testing.expect(entry.kind == .user);
            try std.testing.expectEqualStrings(sender, entry.sender.?.slice());
        }
    }.run);
}

test "a Session may message itself: its own message_agent Action is admitted and delivers to it" {
    try store_testing.forEachEngine(struct {
        fn run(store_case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(store_case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const self_id = try configureTestSession(&storage, "configure-self-message");
            var tools: wire_request.ConfigureCommand = .{};
            try tools.key.set("self-message-tools");
            try tools.session.set(self_id.slice());
            tools.configuration.tools = try .of(&.{"message_agent"});
            tools.configuration.permission_mode.state = .value;
            try tools.configuration.permission_mode.value.set("bypass");
            try std.testing.expect(try storage.configure(&tools, .{}) == .accepted);
            const action = try shared_fixtures.proposeMessageAgent(&storage, &tmp, self_id.slice(), self_id.slice(), "note to self");
            try std.testing.expect(try store_testing.sendMessage(&storage, action, self_id.slice(), null));
            try std.testing.expectEqual(@as(u64, 1), (try storage.inspectSessionForTesting(self_id.slice())).pending_messages);
        }
    }.run);
}

test "refused creation and addressed sends keep their command identity and replay" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var configuration = try completeConfiguration("creation-refusal-session", "", workspace, "model-a");
            configuration.configuration.tools = try .of(&.{"bash"});
            const configured = try storage.configure(&configuration, .{});
            try std.testing.expect(configured == .accepted);
            const sender = configured.accepted.session;
            try submitTestMessage(&storage, &tmp, "creation-refusal-seed", "creation-refusal-seed", sender.slice(), "start another Session");
            const text = "work that must not be admitted";
            const file = try tmp.dir.createFile(std.testing.io, "creation-refusal-message", .{ .read = true });
            try file.writeStreamingAll(std.testing.io, text);
            try file.sync(std.testing.io);
            var message = try completeMessage("creation-refusal-message", "", file, text);
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            var creation = try completeConfiguration("unused-creation-key", "", workspace, "gpt-6.1-sol");
            creation.configuration.reasoning_effort.state = .value;
            try creation.configuration.reasoning_effort.value.set("none");
            message.configuration = creation.configuration;
            var commits: TestingCommits = .{};
            const refused = storage.submitMessageWithModel(&message, commits.callback(), .{});
            try std.testing.expect(refused == .rejected);
            try std.testing.expect(!refused.rejected.replayed);
            try std.testing.expectEqual(protocol.MessageRejection.unsupported_reasoning_effort, refused.rejected.code);
            const replay = storage.submitMessageWithModel(&message, commits.callback(), .{});
            try std.testing.expect(replay == .rejected);
            try std.testing.expect(replay.rejected.replayed);
            try std.testing.expectEqual(refused.rejected.code, replay.rejected.code);
            try std.testing.expectEqualSlices(u8, &refused.rejected.content.digest, &replay.rejected.content.digest);
            try std.testing.expectEqual(@as(usize, 0), commits.count);

            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key=?1 AND target='' AND kind=2 AND accepted=0 AND code='unsupported_reasoning_effort'", .{message.key.slice()}));
            const observed = try store_testing.observeCommandForTesting(&storage, message.key.slice());
            try std.testing.expect(observed.status == .rejected);
            try std.testing.expect(observed.kind.message == null);

            const malformed = [_][]const u8{ "", "short", "k7m2qi", "K7m2qx", "k7\x00mqx", "雪雪", "1234567" };
            const invalid_count = malformed.len + protocol.max_session_bytes + 1;
            const wide: [protocol.max_session_bytes]u8 = @splat('X');
            for (0..invalid_count) |index| {
                const attempted = if (index < malformed.len) malformed[index] else wide[0 .. index - malformed.len];
                var invalid = message;
                invalid.configuration = null;
                try invalid.session.set(attempted);
                var key: [40]u8 = undefined;
                try invalid.key.set(try std.fmt.bufPrint(&key, "refused-address-{d}", .{index}));
                const digest = invalid.semanticDigest();
                const answer = storage.submitMessageWithModel(&invalid, commits.callback(), .{});
                try std.testing.expect(answer == .rejected);
                try std.testing.expect(!answer.rejected.replayed);
                try std.testing.expectEqual(protocol.MessageRejection.invalid_session_reference, answer.rejected.code);
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key=?1 AND target=?2 AND input_digest=?3 AND kind=2 AND accepted=0 AND code='invalid_session_reference' AND created=0 AND revision=0", .{ invalid.key.slice(), attempted, store_testing.Blob{ .bytes = &digest } }));
            }
            try std.testing.expectEqual(@as(usize, 0), commits.count);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission", .{}));

            var unknown = message;
            unknown.configuration = null;
            try unknown.key.set("refused-canonical-unknown");
            try unknown.session.set("absent");
            const unknown_answer = storage.submitMessageWithModel(&unknown, commits.callback(), .{});
            try std.testing.expect(unknown_answer == .rejected);
            try std.testing.expectEqual(protocol.MessageRejection.unknown_session, unknown_answer.rejected.code);
            var accepted = message;
            try accepted.key.set("accepted-creation");
            try accepted.configuration.?.reasoning_effort.value.set("low");
            const admitted = storage.submitMessageWithModel(&accepted, commits.callback(), .{});
            try std.testing.expect(admitted == .accepted);
            try std.testing.expect(protocol.validSessionId(admitted.accepted.session.slice()));
            try std.testing.expect(!admitted.accepted.session.eql(sender.slice()));
            try std.testing.expectEqual(@as(usize, 1), commits.count);
            try std.testing.expect(!commits.calls[0].from_peer);
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision", .{}));
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission", .{}));

            var changed = message;
            try changed.configuration.?.reasoning_effort.value.set("low");
            try std.testing.expect(storage.submitMessageWithModel(&changed, commits.callback(), .{}) == .conflict);
            const original_digest = message.semanticDigest();
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key=?1 AND target='' AND input_digest=?2 AND kind=2 AND accepted=0 AND code='unsupported_reasoning_effort' AND created=0 AND revision=0", .{ message.key.slice(), store_testing.Blob{ .bytes = &original_digest } }));
            try std.testing.expectEqual(@as(usize, 1), commits.count);
        }
    }.run);
}

fn expectOfferedToolNames(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, names: []const []const u8) !void {
    const bytes = try shared_fixtures.testingSessionReport(storage, tmp, session, 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    const offered = parsed.value.object.get("session").?.object.get("tools").?.array.items;
    try std.testing.expectEqual(names.len, offered.len);
    for (names, offered) |name, tool| try std.testing.expectEqualStrings(name, tool.string);
}

test "a refused Message leaves the configuration its Session already had" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var configure = try completeConfiguration("configured-then-refused", "", workspace, "model-a");
            configure.configuration.tools = try .of(&.{"bash"});
            const configured = try storage.configure(&configure, .{});
            try std.testing.expect(configured == .accepted);
            const session = configured.accepted.session;
            const before = try storage.inspectSessionForTesting(session.slice());
            try expectOfferedToolNames(&storage, &tmp, session.slice(), &.{"bash"});

            storage.servedSet().* = protocol.Served{};
            const text = "refused after configure";
            const file = try tmp.dir.createFile(std.testing.io, "configured-then-refused-message", .{ .read = true });
            try file.writeStreamingAll(std.testing.io, text);
            try file.sync(std.testing.io);
            var message = try completeMessage("configured-then-refused-message", session.slice(), file, text);
            message.require_model = true;
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            const reply = storage.submitMessageWithModel(&message, null, .{});
            try std.testing.expect(reply == .rejected);
            try std.testing.expectEqual(protocol.MessageRejection.model_capability_unavailable, reply.rejected.code);

            const after = try storage.inspectSessionForTesting(session.slice());
            try std.testing.expectEqual(before.revision, after.revision);
            try std.testing.expectEqualStrings(before.model.slice(), after.model.slice());
            try std.testing.expectEqualStrings(before.permission_mode.slice(), after.permission_mode.slice());
            try std.testing.expectEqual(before.compaction_trigger, after.compaction_trigger);
            try std.testing.expectEqual(before.reasoning_effort, after.reasoning_effort);
            try std.testing.expectEqual(@as(u64, 0), after.pending_messages);
            try expectOfferedToolNames(&storage, &tmp, session.slice(), &.{"bash"});
        }
    }.run);
}

test "ADM-31 Message replay answers SessionDamaged without fencing when stored content disagrees with the accepted input" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const corruptions = [_]enum { form, private, digest }{ .form, .private, .digest };
            for (corruptions) |corruption| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "replay-content-config");
                var message: wire_request.MessageCommand = .{};
                try message.key.set("replay-content");
                try message.session.set(session.slice());
                message.text = try testingBytesContent(&tmp, "replay-content", "accepted input");
                defer message.removeTemporaryContent(std.testing.io) catch unreachable;
                try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}) == .accepted);
                try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}).accepted.replayed);

                const content_id = try store_testing.queryU64(&storage, "SELECT m.content_id FROM admission m WHERE m.command_key=?1", .{message.key.slice()});
                switch (corruption) {
                    .form => try store_testing.exec(&storage, "UPDATE content SET form=1 WHERE content_id=?1", .{content_id}),
                    .private => try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=?1", .{content_id}),
                    .digest => try store_testing.exec(&storage, "UPDATE content SET digest=?1 WHERE content_id=?2", .{
                        store_testing.Blob{ .bytes = &protocol.contentDigest("different input") },
                        content_id,
                    }),
                }
                try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}) == .session_damaged);
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "a Message replay whose input a database team deleted answers with the accepted input and keeps the Store open" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "replay-deleted-config");
            var message: wire_request.MessageCommand = .{};
            try message.key.set("replay-deleted");
            try message.session.set(session.slice());
            message.text = try testingBytesContent(&tmp, "replay-deleted", "accepted input #2371");
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}) == .accepted);

            const content_id = try store_testing.queryU64(&storage, "SELECT m.content_id FROM admission m WHERE m.command_key=?1", .{message.key.slice()});
            if (storage.kind() == .mysql) try store_testing.withoutForeignKeys(&storage, "UPDATE content SET head=NULL WHERE content_id=?1", .{content_id});
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{content_id});
            const replay = storage.submitMessageWithModel(&message, null, .{});
            try std.testing.expect(replay == .accepted);
            try std.testing.expect(replay.accepted.replayed);
            try std.testing.expectEqualSlices(u8, &protocol.contentDigest("accepted input #2371"), &replay.accepted.content.text.digest);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "an observed Message whose input and answer a database team deleted reads both as unavailable, and its result as deleted" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "observe-deleted-config");
            try submitTestMessage(&storage, &tmp, "observe-deleted", "observe-deleted", session.slice(), "deleted input #2371");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try store_testing.settleItemsForTesting(&storage, &tmp, model, &.{"{\"type\":\"message\",\"id\":\"answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"deleted answer #2371\"}]}"}, "deleted answer #2371");
            _ = try storage.commandResult("observe-deleted");

            const input = try store_testing.queryU64(&storage, "SELECT m.content_id FROM admission m WHERE m.command_key=?1", .{"observe-deleted"});
            const answer = try store_testing.queryU64(&storage, "SELECT outcome_content_id FROM turn WHERE turn_id=?1", .{model.turn_id});
            for ([_]u64{ input, answer }) |content_id| {
                if (storage.kind() == .mysql) try store_testing.withoutForeignKeys(&storage, "UPDATE content SET head=NULL WHERE content_id=?1", .{content_id});
                try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{content_id});
            }
            const observed = (try store_testing.observeCommandForTesting(&storage, "observe-deleted")).kind.message.?;
            try std.testing.expect(observed.content == .unavailable);
            try std.testing.expectEqual(null, observed.queue.?.state.completed.answer);
            try std.testing.expectError(error.ResultDeleted, storage.commandResult("observe-deleted"));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "ADM-32 accepted Message observation leaves manifest certification to the parts list" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "observe-damaged-parts-config");
            const key = "observe-damaged-parts";
            try store_testing.submitTestMessageParts(&storage, &tmp, key, session.slice(), &.{ .{ .bytes = "first" }, .{ .bytes = "second" } });
            const before = try store_testing.observeCommandForTesting(&storage, key);
            const content_id = try store_testing.queryU64(&storage, "SELECT m.content_id FROM admission m WHERE m.command_key=?1", .{key});
            try store_testing.exec(&storage, "DELETE FROM content_part WHERE content_id=?1 AND ordinal=1", .{content_id});

            const after = try store_testing.observeCommandForTesting(&storage, key);
            try std.testing.expectEqual(.accepted, after.status);
            const input = after.kind.message.?.content;
            try std.testing.expectEqualDeep(before.kind.message.?.content, input);
            try std.testing.expect(input.value == .parts);
            try std.testing.expect(!storage.isFenced());

            var reader = try @import("../domain/public_parts.zig").Reader.init(session, input.value.parts.owner);
            defer reader.deinit();
            while (true) {
                const progress = storage.readPublicParts(&reader) catch |err| {
                    try std.testing.expectEqual(error.SessionDamaged, err);
                    break;
                };
                try std.testing.expect(progress == .pending);
            }
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "message observation validates accepted admission references independently" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var primary_configuration = try completeConfiguration(
                "reference-primary-configure",
                "",
                workspace,
                "model-a",
            );
            const created_session_0_reply = try storage.configure(&primary_configuration, .{});
            try std.testing.expect(created_session_0_reply == .accepted);
            const created_session_0 = created_session_0_reply.accepted.session;
            var other_configuration = try completeConfiguration(
                "reference-other-configure",
                "",
                workspace,
                "model-a",
            );
            const other_reply = try storage.configure(&other_configuration, .{});
            try std.testing.expect(other_reply == .accepted);
            const other_session = other_reply.accepted.session;

            const primary_file = try tmp.dir.createFile(std.testing.io, "reference-primary-message", .{ .read = true });
            try primary_file.writeStreamingAll(std.testing.io, "primary input");
            try primary_file.sync(std.testing.io);
            var primary_message = try completeMessage(
                "reference-primary-message",
                created_session_0.slice(),
                primary_file,
                "primary input",
            );
            defer primary_message.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(storage.submitMessageWithModel(&primary_message, null, .{}) == .accepted);

            const other_file = try tmp.dir.createFile(std.testing.io, "reference-other-message", .{ .read = true });
            try other_file.writeStreamingAll(std.testing.io, "other input");
            try other_file.sync(std.testing.io);
            var other_message = try completeMessage(
                "reference-other-message",
                other_session.slice(),
                other_file,
                "other input",
            );
            defer other_message.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(storage.submitMessageWithModel(&other_message, null, .{}) == .accepted);

            try store_testing.withoutForeignKeys(&storage, "UPDATE admission SET session_ref=?1 " ++
                "WHERE command_key='reference-primary-message'", .{other_session.slice()});
            try std.testing.expectError(
                error.SessionDamaged,
                store_testing.observeCommandForTesting(&storage, "reference-primary-message"),
            );
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "message observation rejects an answer attached to processing durable facts" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var configuration = try completeConfiguration(
                "corrupt-observation-configure",
                "",
                workspace,
                "model-a",
            );
            const created_session_0_reply = try storage.configure(&configuration, .{});
            try std.testing.expect(created_session_0_reply == .accepted);
            const created_session_0 = created_session_0_reply.accepted.session;
            const file = try tmp.dir.createFile(std.testing.io, "corrupt-observation-message", .{ .read = true });
            try file.writeStreamingAll(std.testing.io, "input");
            try file.sync(std.testing.io);
            var message = try completeMessage(
                "corrupt-observation-message",
                created_session_0.slice(),
                file,
                "input",
            );
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}) == .accepted);
            _ = (try storage.admitNextModelAttempt(.{})).?;
            try store_testing.exec(&storage, "UPDATE turn SET outcome_content_id=(" ++
                "SELECT m.content_id FROM admission m WHERE m.command_key='corrupt-observation-message')", .{});

            try std.testing.expectError(
                error.SessionDamaged,
                store_testing.observeCommandForTesting(&storage, "corrupt-observation-message"),
            );
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "message conflicts and failed commits cannot create another admission" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);

            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var configuration = try completeConfiguration("configure", "", workspace, "model-a");
            const created_session_0_reply = try storage.configure(&configuration, .{});
            try std.testing.expect(created_session_0_reply == .accepted);
            const created_session_0 = created_session_0_reply.accepted.session;

            const text = "one admission";
            const file = try tmp.dir.createFile(std.testing.io, "message", .{ .read = true });
            try file.writeStreamingAll(std.testing.io, text);
            try file.sync(std.testing.io);
            var message = try completeMessage("message", created_session_0.slice(), file, text);
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            var commits: TestingCommits = .{};
            try std.testing.expect(storage.submitMessageWithModel(&message, commits.callback(), .{ .before_commit = true }) == .infrastructure_failure);
            try std.testing.expectEqual(@as(usize, 0), commits.count);
            try storage.close();

            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try std.testing.expect((try store_testing.observeCommandForTesting(&storage, "message")).status == .absent);
            try std.testing.expectEqual(@as(u64, 0), (try storage.inspectSessionForTesting(created_session_0.slice())).pending_messages);
            const accepted = storage.submitMessageWithModel(&message, null, .{});
            try std.testing.expect(accepted == .accepted);

            var retargeted = message;
            retargeted.text.file = null;
            try retargeted.session.set("0ther0");
            try std.testing.expect(storage.submitMessageWithModel(&retargeted, null, .{}) == .conflict);
            var changed = message;
            changed.text.file = null;
            changed.text.length += 1;
            try std.testing.expect(storage.submitMessageWithModel(&changed, null, .{}) == .conflict);
            var changed_kind = try completeConfiguration("message", created_session_0.slice(), workspace, "model-a");
            try std.testing.expect(try storage.configure(&changed_kind, .{}) == .conflict);
            try std.testing.expectEqual(@as(u64, 1), (try storage.inspectSessionForTesting(created_session_0.slice())).pending_messages);
            try storage.close();
        }
    }.run);
}

test "failed message import rolls back content command and admission" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);

            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var configuration = try completeConfiguration("configure", "", workspace, "model-a");
            const created_session_0_reply = try storage.configure(&configuration, .{});
            try std.testing.expect(created_session_0_reply == .accepted);
            const created_session_0 = created_session_0_reply.accepted.session;
            const text = "larger than an empty import";
            const file = try tmp.dir.createFile(std.testing.io, "import-message", .{ .read = true });
            try file.writeStreamingAll(std.testing.io, text);
            try file.sync(std.testing.io);
            var message = try completeMessage("message-import", created_session_0.slice(), file, text);
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(storage.submitMessageWithModel(&message, null, .{ .content_import = true }) == .infrastructure_failure);
            try storage.close();

            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            try std.testing.expect((try store_testing.observeCommandForTesting(&storage, "message-import")).status == .absent);
            try std.testing.expectEqual(@as(u64, 0), (try storage.inspectSessionForTesting(created_session_0.slice())).pending_messages);
            try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}) == .accepted);
        }
    }.run);
}

test "INS-12 every public reader projects parts with their owner" {
    comptime {
        const expected = [_][]const u8{
            "command.primary_content_id",
            "admission.content_id",
            "session_mail.content_id",
            "conversation_entry.content_id",
            "action_operation.resolution_content_id",
            "action_operation.background_content_id",
        };
        var count: usize = 0;
        for (@import("../schema.zig").tables) |table| for (table.columns) |column| {
            if (column.holds != .value) continue;
            const name = table.name ++ "." ++ column.name;
            var covered = false;
            for (expected) |candidate| covered = covered or std.mem.eql(u8, name, candidate);
            if (!covered) @compileError("add compound reader coverage for " ++ name);
            count += 1;
        };
        if (count != expected.len) @compileError("compound reader coverage and value columns disagree");
    }
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try projections(case);
            try ownerless(case, .assistant);
            try ownerless(case, .rejection);
            try deleted(case, .part);
            try deleted(case, .message);
            try deleted(case, .private_part);
        }

        fn deleted(case: *store_testing.Case, target: enum { part, message, private_part }) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "deleted-parts-config");
            try store_testing.submitTestMessageParts(&storage, &tmp, "deleted-parts-message", session.slice(), &.{
                .{ .bytes = "look" },
                .{ .bytes = "again" },
            });
            const query = "SELECT m.{s} FROM admission m WHERE m.command_key='deleted-parts-message'";
            const owner: content_value.Owner = .{ .message = try store_testing.queryU64(&storage, std.fmt.comptimePrint(query, .{"admission_id"}), .{}) };
            const message = try store_testing.queryU64(&storage, std.fmt.comptimePrint(query, .{"content_id"}), .{});
            const first = try store_testing.queryU64(&storage, "SELECT part_content_id FROM content_part WHERE content_id=?1 AND ordinal=0", .{message});
            switch (target) {
                .part, .message => {
                    const gone = if (target == .part) first else message;
                    if (storage.kind() == .mysql) try store_testing.withoutForeignKeys(&storage, "UPDATE content SET head=NULL WHERE content_id=?1", .{gone});
                    try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{gone});
                    try std.testing.expectError(error.ContentNotFound, storage.openPublicPart(session.slice(), owner, 0, 0));
                    if (target == .part) {
                        var reader: ContentReader = undefined;
                        reader.open(try storage.openPublicPart(session.slice(), owner, 1, 0));
                        defer reader.close();
                        var bytes: [16]u8 = undefined;
                        try std.testing.expectEqualStrings("again", bytes[0..try reader.read(0, &bytes)]);
                    } else try std.testing.expectError(error.ContentNotFound, storage.openPublicPart(session.slice(), owner, 1, 0));
                    try std.testing.expect(!storage.isFenced());
                },
                .private_part => {
                    try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=?1", .{first});
                    try std.testing.expectError(error.SessionDamaged, storage.openPublicPart(session.slice(), owner, 0, 0));
                    try std.testing.expect(!storage.isFenced());
                },
            }
        }

        fn projections(case: *store_testing.Case) !void {
            const Capture = @import("../../InputCapture.zig");
            const custody = @import("../../content_custody.zig");
            const compound = @import("../domain/content_parts.zig");
            const access = @import("../access.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "parts-message-config");
            var used: std.atomic.Value(u64) = .init(0);
            var capture: Capture = undefined;
            const spool = try tmp.dir.createFile(std.testing.io, "parts-message-spool", .{ .read = true });
            const index = try tmp.dir.createFile(std.testing.io, "parts-message-index", .{ .read = true });
            try tmp.dir.deleteFile(std.testing.io, "parts-message-spool");
            try tmp.dir.deleteFile(std.testing.io, "parts-message-index");
            capture.init(std.testing.io, spool, index, .{ .used = &used, .limit = 10000 });
            defer capture.close();
            const image = @embedFile("../../testing/fixtures/input-baseline.jpg");
            for ([_][]const u8{ "before", image, "after" }, 0..) |bytes, ordinal| {
                try capture.begin(if (ordinal == 1) .{ .image = .{ .assertion = .jpeg } } else .text, bytes.len);
                var allowance = bytes.len;
                while (allowance != 0) {
                    const start = bytes.len - allowance;
                    var available = allowance;
                    const taken = try capture.append(bytes[start..], &available, false);
                    allowance -= taken;
                }
                try capture.end();
            }
            const loan = try capture.seal();
            const manifest = (try (compound.Source{ .captured = loan }).reference()).parts;
            var command: custody.MessageCommand = .{};
            try command.key.set("compound-message");
            try command.session.set(session.slice());
            const accepted = try storage.submitMessageParts(&command, loan, null, .{});
            try std.testing.expect(accepted == .accepted and !accepted.accepted.replayed);
            const admission = accepted.accepted.admission_id;
            const parts_value: content_value.Value = .{ .parts = .{ .identity = manifest, .owner = .{ .message = admission } } };
            try std.testing.expectEqualDeep(parts_value, accepted.accepted.content);
            const replay = (try storage.submitMessageParts(&command, loan, null, .{})).accepted;
            try std.testing.expect(replay.replayed);
            try std.testing.expectEqual(admission, replay.admission_id);
            try std.testing.expectEqualDeep(parts_value, replay.content);
            const id = try store_testing.queryU64(&storage, "SELECT primary_content_id FROM command WHERE command_key=?1", .{command.key.slice()});
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT form FROM content WHERE content_id=?1", .{id}));
            try std.testing.expectError(error.ContentIsParts, storage.openContent(storage.bind(), accepted.accepted.content.identity()));
            const observed = try store_testing.observeCommandForTesting(&storage, command.key.slice());
            try std.testing.expectEqual(.accepted, observed.status);
            try std.testing.expectEqual(admission, observed.kind.message.?.queue.?.admission_id);
            try std.testing.expectEqualDeep(content_value.Available{ .value = parts_value }, observed.kind.message.?.content);
            try std.testing.expect(!storage.isFenced());
            var owner_buffer: [20]u8 = undefined;
            for ([_]protocol.ReportProfile{ .current, .full }) |profile| {
                const report = try shared_fixtures.testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, profile);
                defer std.testing.allocator.free(report);
                try expectPartsOwner(report, "message", admission);
            }
            {
                const page = try store_core.activityPageForTesting(&storage, .{ .session = session });
                var shown: usize = 0;
                for (page.items[0..page.count]) |item| if (item.value == .admission) {
                    try std.testing.expectEqualDeep(parts_value, item.value.admission.content.value);
                    shown += 1;
                };
                try std.testing.expectEqual(@as(usize, 1), shown);
                try std.testing.expectEqualDeep(@as(?content_value.Available, .{ .value = parts_value }), page.aggregates.?.queued.newest_content);
            }
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            {
                const page = try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = .initOne(.user) });
                try std.testing.expectEqual(@as(usize, 1), page.count);
                try std.testing.expectEqualDeep(parts_value, page.items[0].value.user.content.value);
                try std.testing.expectError(error.ContentIsParts, storage.openActivityContent(&.{ .session = session, .position = page.items[0].position, .ordinal = 0 }));
            }
            var historical: store_testing.TestingPage = undefined;
            historical.open(&storage, binding);
            defer historical.close();
            var frozen: @import("../domain/historical.zig").HistoricalSettings = undefined;
            try historical.settings(&frozen);
            try std.testing.expect(historical.page.compound_inputs.?);
            const message_entry = (try historical.nextEntry(0)).?;
            try std.testing.expect(message_entry.content == null);
            try historical.page.openMessage(message_entry.input.?);
            for ([_][]const u8{ "before", image, "after" }, 0..) |expected, ordinal| {
                const part = (try historical.nextMessagePart()).?;
                try std.testing.expect((part.kind == .image) == (ordinal == 1));
                var part_reader: store_testing.TestingReader = undefined;
                try historical.openContent(part.content, &part_reader);
                defer part_reader.close();
                var bytes: [image.len]u8 = undefined;
                const length = try part_reader.read(0, &bytes);
                try std.testing.expectEqualSlices(u8, expected, bytes[0..length]);
            }
            try std.testing.expect((try historical.nextMessagePart()) == null);
            try std.testing.expect(!storage.isFenced());
            {
                const entry = try store_core.enterFixture(storage.testingLane(), .none);
                defer entry.release();
                var reader: access.Access(.read, error{}) = .open(&entry);
                defer reader.deinit();
                var cursor: compound.Cursor = undefined;
                cursor.init(.{ .content_id = id, .reference = .{ .parts = manifest } });
                for (0..3) |ordinal| try std.testing.expectEqual(@as(u32, @intCast(ordinal)), (try entry.finish(error{}, cursor.next(&reader))).?.ordinal);
                try std.testing.expect((try entry.finish(error{}, cursor.next(&reader))) == null);
            }
            try command.key.set("compound-refused");
            try command.session.set("000000");
            const rejected = try storage.submitMessageParts(&command, loan, null, .{});
            try std.testing.expect(rejected == .rejected and !rejected.rejected.replayed);
            try std.testing.expectEqual(.parts, rejected.rejected.form);
            try std.testing.expectEqualDeep(manifest, rejected.rejected.content);
            try std.testing.expectEqual(id, try store_testing.queryU64(&storage, "SELECT primary_content_id FROM command WHERE command_key=?1", .{command.key.slice()}));
            const refused_replay = (try storage.submitMessageParts(&command, loan, null, .{})).rejected;
            try std.testing.expect(refused_replay.replayed);
            try std.testing.expectEqual(.parts, refused_replay.form);
            try std.testing.expectEqualDeep(manifest, refused_replay.content);
            try std.testing.expectEqual(id, try store_testing.queryU64(&storage, "SELECT m.content_id FROM admission m WHERE m.command_key='compound-message'", .{}));
            try std.testing.expectEqual(id, try store_testing.queryU64(&storage, "SELECT content_id FROM conversation_entry WHERE session_ref=?1 AND entry_kind=1", .{session.slice()}));
            {
                var listed = try testingListRow(&storage, &tmp, session.slice());
                defer listed.parsed.deinit();
                const content = listed.row.object.get("first_message").?.object.get("content").?.object;
                try std.testing.expectEqualStrings("parts", content.get("type").?.string);
                try std.testing.expect(std.mem.eql(u8, content.get("owner").?.object.get("message").?.string, try std.fmt.bufPrint(&owner_buffer, "{d}", .{admission})));
                const page = try store_core.activityPageForTesting(&storage, .{ .session = session });
                var shown: usize = 0;
                for (page.items[0..page.count]) |item| switch (item.value) {
                    .admission, .user => |message| {
                        try std.testing.expectEqualDeep(parts_value, message.content.value);
                        try std.testing.expectError(error.ContentIsParts, storage.openActivityContent(&.{ .session = session, .position = item.position, .ordinal = 0 }));
                        shown += 1;
                    },
                    else => {},
                };
                try std.testing.expectEqual(@as(usize, 2), shown);
            }

            const action_session = try shared_fixtures.configureTestSessionAsk(&storage, "compound-action-config");
            try submitTestMessage(&storage, &tmp, "compound-action-input", "compound-action-message", action_session.slice(), "run actions");
            const action_model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, action_model, "compound-action-calls");
            const background_action = try store_testing.queryU64(&storage, "SELECT min(action_id) FROM action_operation WHERE session_ref=?1", .{action_session.slice()});
            const resolved_action = try store_testing.queryU64(&storage, "SELECT max(action_id) FROM action_operation WHERE session_ref=?1", .{action_session.slice()});
            var allow: protocol.PermissionDecisionCommand = .{ .session = action_session, .action_id = background_action, .decision = .allow_once };
            try allow.key.set("compound-action-allow");
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            var background: @import("../../command_input.zig").ActionBackgroundCommand = .{ .action_id = background_action };
            try background.session.set(action_session.slice());
            try background.key.set("compound-action-background");
            try std.testing.expect(storage.backgroundAction(.{ .command = &background }, .{}) == .accepted);
            const launched = (try storage.admitNextActionAttempt(.fromFree(1, true), 30_000, .{})).?.permit.binding;
            try storage.acknowledgeAction(launched, .{});
            var deny: protocol.PermissionDecisionCommand = .{ .session = action_session, .action_id = resolved_action, .decision = .deny };
            try deny.key.set("compound-action-deny");
            try std.testing.expect(storage.decidePermission(&deny, .{}) == .accepted);
            const old_result = try store_testing.queryU64(&storage, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1", .{resolved_action});
            try store_testing.exec(&storage, "UPDATE action_operation SET resolution_content_id=?1 WHERE action_id=?2", .{ id, resolved_action });
            var result: @import("../../action_read.zig").Read = undefined;
            try storage.readAction(&.{ .session = action_session, .action_id = resolved_action }, &result);
            try std.testing.expectEqualDeep(content_value.Available{ .value = .{ .parts = .{ .identity = manifest, .owner = .{ .action = resolved_action } } } }, result.status.resolved_without_window.content);
            for ([_]protocol.ReportProfile{ .current, .full }) |profile| {
                const report = try shared_fixtures.testingSessionReportWithProfile(&storage, &tmp, action_session.slice(), 1024 * 1024, profile);
                defer std.testing.allocator.free(report);
                try expectPartsOwner(report, "action", resolved_action);
            }
            try store_testing.exec(&storage, "UPDATE action_operation SET resolution_content_id=?1 WHERE action_id=?2", .{ old_result, resolved_action });
            try store_testing.exec(&storage, "UPDATE action_operation SET background_content_id=?1 WHERE action_id=?2", .{ id, background_action });
            try std.testing.expect(!storage.isFenced());
            const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var action_history: store_testing.TestingPage = undefined;
            action_history.open(&storage, continuation);
            defer action_history.close();
            var position: u64 = 0;
            while (try action_history.nextEntry(position)) |item| {
                position = item.position;
                if (item.kind == .tool_results) break;
            }
            const compound_result = (try action_history.nextToolResult()).?;
            try std.testing.expect(compound_result.input != null);
            try std.testing.expect(compound_result.output == null);
            try std.testing.expect(!storage.isFenced());

            const single_session = try configureTestSession(&storage, "single-text-config");
            const single_text = "one ordinary text";
            const single_file = try tmp.dir.createFile(std.testing.io, "single-text-message", .{ .read = true });
            try single_file.writeStreamingAll(std.testing.io, single_text);
            try single_file.sync(std.testing.io);
            var scalar = try completeMessage("single-text-key", single_session.slice(), single_file, single_text);
            defer scalar.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(storage.submitMessageWithModel(&scalar, null, .{}) == .accepted);
            var single_capture: Capture = undefined;
            const single_spool = try tmp.dir.createFile(std.testing.io, "single-text-spool", .{ .read = true });
            const single_index = try tmp.dir.createFile(std.testing.io, "single-text-index", .{ .read = true });
            try tmp.dir.deleteFile(std.testing.io, "single-text-spool");
            try tmp.dir.deleteFile(std.testing.io, "single-text-index");
            single_capture.init(std.testing.io, single_spool, single_index, .{ .used = &used, .limit = 1000000 });
            defer single_capture.close();
            try single_capture.begin(.text, single_text.len);
            var single_allowance: usize = single_text.len;
            _ = try single_capture.append(single_text, &single_allowance, false);
            try single_capture.end();
            const single_loan = try single_capture.seal();
            const single_reference = try (compound.Source{ .captured = single_loan }).reference();
            try std.testing.expect(single_reference == .bytes);
            try std.testing.expectEqual(scalar.semanticDigest(), scalar.semanticDigestForInput(single_reference));
            const replayed_single = try storage.submitMessageParts(&scalar, single_loan, null, .{});
            try std.testing.expect(replayed_single == .accepted and replayed_single.accepted.replayed);
            const single_value: content_value.Value = .{ .text = .{ .length = single_text.len, .digest = protocol.contentDigest(single_text) } };
            try std.testing.expectEqualDeep(single_value, replayed_single.accepted.content);
            const single_id = try store_testing.queryU64(&storage, "SELECT primary_content_id FROM command WHERE command_key='single-text-key'", .{});
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT form FROM content WHERE content_id=?1", .{single_id}));

            const second_session = try configureTestSession(&storage, "deduplicated-parts-config");
            try command.key.set("deduplicated-parts-message");
            try command.session.set(second_session.slice());
            const second = try storage.submitMessageParts(&command, loan, null, .{});
            try std.testing.expect(second == .accepted and !second.accepted.replayed);
            try std.testing.expectEqual(id, try store_testing.queryU64(&storage, "SELECT m.content_id FROM admission m WHERE m.command_key=?1", .{command.key.slice()}));
            const second_admission = second.accepted.admission_id;
            try std.testing.expect(admission != second_admission);
            const owners = [_]content_value.Owner{ .{ .message = admission }, .{ .message = second_admission } };
            const second_parts_value: content_value.Value = .{ .parts = .{ .identity = manifest, .owner = owners[1] } };
            try std.testing.expectEqualDeep(second_parts_value, second.accepted.content);
            const second_observed = try store_testing.observeCommandForTesting(&storage, command.key.slice());
            try std.testing.expectEqual(second_admission, second_observed.kind.message.?.queue.?.admission_id);
            try std.testing.expectEqualDeep(content_value.Available{ .value = second_parts_value }, second_observed.kind.message.?.content);
            for ([_]@TypeOf(session){ session, second_session }, owners, 0..) |receiving, owner, index_in_pair| {
                const page = try store_core.activityPageForTesting(&storage, .{ .session = receiving });
                const expected: content_value.Value = .{ .parts = .{ .identity = manifest, .owner = owner } };
                var admissions: usize = 0;
                for (page.items[0..page.count]) |item| {
                    if (item.value != .admission) continue;
                    try std.testing.expectEqualDeep(expected, item.value.admission.content.value);
                    admissions += 1;
                }
                try std.testing.expectEqual(@as(usize, 1), admissions);
                var reader: ContentReader = undefined;
                reader.open(try storage.openPublicPart(receiving.slice(), owner, 0, 0));
                defer reader.close();
                var bytes: [16]u8 = undefined;
                const length = try reader.read(0, &bytes);
                try std.testing.expectEqualStrings("before", bytes[0..length]);
                try std.testing.expectError(error.ContentNotFound, storage.openPublicPart(receiving.slice(), owners[1 - index_in_pair], 0, 0));
                try std.testing.expectError(error.ContentNotFound, storage.openPublicPart(single_session.slice(), owner, 0, 0));
            }
            try std.testing.expect(!storage.isFenced());

            try store_testing.exec(&storage, "DELETE FROM content_part WHERE content_id=?1 AND ordinal=1", .{id});
            const observed_refusal = try store_testing.observeCommandForTesting(&storage, "compound-refused");
            try std.testing.expectEqual(.rejected, observed_refusal.status);
            try std.testing.expect(observed_refusal.code.eql(@tagName(rejected.rejected.code)));
            try std.testing.expect(observed_refusal.kind == .message and observed_refusal.kind.message == null);
            try std.testing.expect(!storage.isFenced());

            try std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, .{ .session = action_session }));
            try std.testing.expect(!storage.isFenced());
        }

        fn ownerless(case: *store_testing.Case, source: enum { assistant, rejection }) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "ownerless-parts-config");
            try store_testing.submitTestMessageParts(&storage, &tmp, "ownerless-parts-message", session.slice(), &.{
                .{ .bytes = "look" },
                .{ .bytes = @embedFile("../../testing/fixtures/input-baseline.jpg"), .kind = .{ .image = .{ .assertion = .jpeg } } },
            });
            const content = try store_testing.queryU64(&storage, "SELECT m.content_id FROM admission m WHERE m.command_key='ownerless-parts-message'", .{});
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            switch (source) {
                .assistant => {
                    try store_testing.settleItemsForTesting(&storage, &tmp, binding, &.{"{\"type\":\"message\",\"id\":\"answer\",\"role\":\"assistant\",\"phase\":\"final_answer\",\"content\":[{\"type\":\"output_text\",\"text\":\"Done.\"}]}"}, "Done.");
                },
                .rejection => {
                    try shared_fixtures.settleCallsForTesting(&storage, &tmp, binding, "rejected-call", &.{.{
                        .item_id = "rejected-item",
                        .name = "unknown_tool",
                        .encoded_call_id = "rejected-call",
                        .decoded_call_id = "rejected-call",
                        .encoded_arguments = "{}",
                        .decoded_arguments = "{}",
                    }});
                },
            }
            const activity_read = @import("../../activity_read.zig");
            const kind: activity_read.Kind = switch (source) {
                .assistant => .assistant,
                .rejection => .tool_result,
            };
            const request: activity_read.ActivityPage = .{ .session = session, .kinds = .initOne(kind) };
            {
                const page = try store_core.activityPageForTesting(&storage, request);
                try std.testing.expectEqual(@as(usize, 1), page.count);
                try std.testing.expectEqual(kind, std.meta.activeTag(page.items[0].value));
            }
            switch (source) {
                .assistant => try store_testing.exec(&storage, "UPDATE model_output_item SET message_content_id=?1 WHERE operation_id=?2 AND item_kind=2", .{ content, binding.operation_id }),
                .rejection => try store_testing.exec(&storage, "UPDATE model_output_item SET rejection_content_id=?1 WHERE operation_id=?2 AND call_ordinal=0", .{ content, binding.operation_id }),
            }
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, request));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "background Action publication replay damages its Session on compound content" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            const session = try shared_fixtures.configureTestSessionAsk(&storage, "compound-publication-config");
            try submitTestMessage(&storage, &tmp, "compound-publication-input", "compound-publication-message", session.slice(), "run actions");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, model, "compound-publication-calls");
            const action_id = try store_testing.queryU64(&storage, "SELECT min(action_id) FROM action_operation WHERE session_ref=?1", .{session.slice()});
            var allow: protocol.PermissionDecisionCommand = .{ .session = session, .action_id = action_id, .decision = .allow_once };
            try allow.key.set("compound-publication-allow");
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            var background: @import("../../command_input.zig").ActionBackgroundCommand = .{ .action_id = action_id };
            try background.session.set(session.slice());
            try background.key.set("compound-publication-background");
            try std.testing.expect(storage.backgroundAction(.{ .command = &background }, .{}) == .accepted);

            const parts_session = try configureTestSession(&storage, "compound-publication-parts-config");
            const parts_key = "compound-publication-parts-message";
            try store_testing.submitTestMessageParts(&storage, &tmp, parts_key, parts_session.slice(), &.{
                .{ .bytes = "look" },
                .{ .bytes = @embedFile("../../testing/fixtures/input-baseline.jpg"), .kind = .{ .image = .{ .assertion = .jpeg } } },
            });
            const content_id = try store_testing.queryU64(&storage, "SELECT m.content_id FROM admission m WHERE m.command_key=?1", .{parts_key});

            var input: ActionExecutionInput = undefined;
            _ = (try storage.admitNextBash(.fromFree(2, true), 30_000, .{}, &input)).?;
            const handle = input.sender_handle.slice();
            const key = "compound-guard";
            const payload = "ordinary text";
            const first = try testing_live.publishActionValue(&storage, handle, key, payload);
            try std.testing.expect(first == .accepted and first.accepted.action_id == action_id and first.accepted.admission_id != null);
            const replay = try testing_live.publishActionValue(&storage, handle, key, payload);
            try std.testing.expect(replay == .accepted and replay.accepted.replayed);
            try store_testing.exec(&storage, "UPDATE action_value SET content_id=?1 WHERE action_id=?2 AND publication_key=?3", .{ content_id, action_id, key });
            try std.testing.expectError(error.SessionDamaged, testing_live.publishActionValue(&storage, handle, key, payload));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

fn expectPartsOwner(report: []const u8, comptime kind: []const u8, id: u64) !void {
    var buffer: [64]u8 = undefined;
    const owner = try std.fmt.bufPrint(&buffer, "\"owner\":{{\"" ++ kind ++ "\":\"{d}\"}}", .{id});
    if (std.mem.indexOf(u8, report, owner) == null) {
        std.debug.print("missing {s} in {s}\n", .{ owner, report });
        return error.TestUnexpectedResult;
    }
}

test "creating captured Messages reuse matching configuration content" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Capture = @import("../../InputCapture.zig");
            const custody = @import("../../content_custody.zig");
            for ([_]bool{ false, true }) |compound| {
                for ([_]enum { instructions, output_schema, default_instructions }{ .instructions, .output_schema, .default_instructions }) |field| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                    const settings = try completeConfiguration("matching-config", "", workspace, "model-a");
                    var message: custody.MessageCommand = .{ .configuration = settings.configuration };
                    try message.key.set("matching-message");
                    defer message.removeTemporaryContent(std.testing.io) catch unreachable;
                    const text = if (field == .default_instructions) "" else "{\"type\":\"object\",\"title\":\"matching input\"}";
                    switch (field) {
                        .instructions => message.configuration.?.instructions = try testingBytesContent(&tmp, "instructions", text),
                        .output_schema => message.configuration.?.output_schema = try testingBytesContent(&tmp, "output-schema", text),
                        .default_instructions => {},
                    }
                    var used: std.atomic.Value(u64) = .init(0);
                    var capture: Capture = undefined;
                    const spool = try tmp.dir.createFile(std.testing.io, "spool", .{ .read = true });
                    const index = try tmp.dir.createFile(std.testing.io, "index", .{ .read = true });
                    try tmp.dir.deleteFile(std.testing.io, "spool");
                    try tmp.dir.deleteFile(std.testing.io, "index");
                    capture.init(std.testing.io, spool, index, .{ .used = &used, .limit = 100000 });
                    defer capture.close();
                    try capture.begin(.text, text.len);
                    var allowance: usize = text.len;
                    _ = try capture.append(text, &allowance, false);
                    try capture.end();
                    if (compound) {
                        const image = @embedFile("../../testing/fixtures/input-baseline.jpg");
                        try capture.begin(.{ .image = .{ .assertion = .jpeg } }, image.len);
                        var available: usize = image.len;
                        _ = try capture.append(image, &available, false);
                        try capture.end();
                    }
                    const loan = try capture.seal();
                    const reply = try storage.submitMessageParts(&message, loan, null, .{});
                    try std.testing.expect(reply == .accepted and !reply.accepted.replayed);
                    try std.testing.expect(!storage.isFenced());
                    try std.testing.expect((try storage.submitMessageParts(&message, loan, null, .{})).accepted.replayed);
                    const saved = try store_testing.queryU64(&storage, "SELECT primary_content_id FROM command WHERE command_key='matching-message'", .{});
                    const input = if (compound) try store_testing.queryU64(&storage, "SELECT part_content_id FROM content_part WHERE content_id=?1 AND ordinal=0", .{saved}) else saved;
                    const configured = if (field == .output_schema)
                        try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT output_schema_content_id FROM head_settings session WHERE session_ref=?1", .{reply.accepted.session.slice()})
                    else
                        try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT instructions_content_id FROM head_settings session WHERE session_ref=?1", .{reply.accepted.session.slice()});
                    try std.testing.expectEqual(input, configured);
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM content WHERE digest=?1 AND byte_length=?2 AND private=0", .{ store_testing.Blob{ .bytes = &protocol.contentDigest(text) }, text.len }));
                }
            }
        }
    }.run);
}

test "creating Message replay reads independently of Session history in rounds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const settings = try completeConfiguration("receipt-rounds", "", workspace, "model-a");
            var message: wire_request.MessageCommand = .{ .configuration = settings.configuration };
            try message.key.set("receipt-rounds");
            message.text = try testingBytesContent(&tmp, "receipt-rounds-input", "initial");
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            var created_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
            const created = storage.submitMessageWithModelInto(&message, null, &created_receipt, .{});
            try std.testing.expect(created == .accepted);
            const session = created.accepted.session;
            const few = shared_fixtures.TwinRounds.start(&storage);
            var first_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
            const first = storage.submitMessageWithModelInto(&message, null, &first_receipt, .{});
            const few_rounds = few.taken();
            try std.testing.expect(first == .accepted and first.accepted.replayed);
            for (0..64) |index| {
                var key: [64]u8 = undefined;
                const name = try std.fmt.bufPrint(&key, "receipt-rounds-history-{d}", .{index});
                try submitTestMessage(&storage, &tmp, name, name, session.slice(), "history");
            }
            const many = shared_fixtures.TwinRounds.start(&storage);
            var replay_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
            const replay = storage.submitMessageWithModelInto(&message, null, &replay_receipt, .{});
            const many_rounds = many.taken();
            try std.testing.expect(replay == .accepted and replay.accepted.replayed);
            try std.testing.expect(few_rounds > 0);
            try std.testing.expectEqual(few_rounds, many_rounds);
        }
    }.run);
}

test "ADM-38 a creating configure or message answers with the receipt of what it saved, and a replay answers with the same receipt" {
    try store_testing.forEachEngine(struct {
        const Receipt = @import("../../creation_receipt.zig").Configuration;

        fn expectSaved(receipt: *const Receipt, workspace: []const u8) !void {
            try std.testing.expectEqualStrings("codex", receipt.connection.slice());
            try std.testing.expectEqualStrings("model-a", receipt.model.slice());
            try std.testing.expectEqual(@as(?@TypeOf(receipt.reasoning_effort.?), .low), receipt.reasoning_effort);
            try std.testing.expectEqualStrings(workspace, receipt.workspace.slice());
            try std.testing.expectEqualStrings("bash,find_tools,web_search", receipt.tools.slice());
            try std.testing.expectEqualStrings("bash,find_tools", receipt.loaded_tools.slice());
            try std.testing.expectEqual(.ask, receipt.permission_mode);
            try std.testing.expectEqual(@as(?u64, 100), receipt.compaction_trigger);
        }

        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |as_message| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                var create = try completeConfiguration("receipt-owner", "", workspace, "model-a");
                create.configuration.tools = try .of(&.{ "bash", "find_tools", "web_search" });
                create.configuration.loaded_tools = try .of(&.{ "bash", "find_tools" });
                try create.configuration.permission_mode.value.set("ask");
                try create.configuration.compaction_trigger.value.set("100");
                create.configuration.reasoning_effort.state = .value;
                try create.configuration.reasoning_effort.value.set("low");
                var message: wire_request.MessageCommand = .{ .configuration = create.configuration };
                try message.key.set("receipt-owner");
                message.text = try testingBytesContent(&tmp, "receipt-owner-input", "initial");
                defer message.removeTemporaryContent(std.testing.io) catch unreachable;
                var session: protocol.Bounded(protocol.max_session_bytes) = undefined;
                {
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    var created: Receipt = undefined;
                    if (as_message) {
                        const reply = storage.submitMessageWithModelInto(&message, null, &created, .{});
                        try std.testing.expect(reply == .accepted and !reply.accepted.replayed and reply.accepted.configuration == &created);
                        session = reply.accepted.session;
                    } else {
                        const reply = try storage.configureInto(&create, &created, .{});
                        try std.testing.expect(reply == .accepted and reply.accepted.created and !reply.accepted.replayed and reply.accepted.configuration == &created);
                        session = reply.accepted.session;
                    }
                    try expectSaved(&created, workspace);
                    var edit = try completeConfiguration("receipt-owner-edit", session.slice(), workspace, "model-b");
                    edit.configuration.permission_mode.state = .value;
                    try edit.configuration.permission_mode.value.set("bypass");
                    edit.configuration.compaction_trigger.state = .value;
                    try edit.configuration.compaction_trigger.value.set("115200");
                    try std.testing.expect((try storage.configure(&edit, .{})) == .accepted);
                    var replayed: Receipt = undefined;
                    if (as_message) {
                        const reply = storage.submitMessageWithModelInto(&message, null, &replayed, .{});
                        try std.testing.expect(reply == .accepted and reply.accepted.replayed and reply.accepted.configuration == &replayed);
                    } else {
                        const reply = try storage.configureInto(&create, &replayed, .{});
                        try std.testing.expect(reply == .accepted and reply.accepted.replayed and reply.accepted.configuration == &replayed);
                    }
                    try expectSaved(&replayed, workspace);
                }
                {
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    var replayed: Receipt = undefined;
                    if (as_message) {
                        const reply = storage.submitMessageWithModelInto(&message, null, &replayed, .{});
                        try std.testing.expect(reply == .accepted and reply.accepted.replayed);
                    } else {
                        const reply = try storage.configureInto(&create, &replayed, .{});
                        try std.testing.expect(reply == .accepted and reply.accepted.replayed);
                    }
                    try expectSaved(&replayed, workspace);
                }
            }
        }
    }.run);
}

test "creating configure replay reads independently of Session history in rounds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("configure-receipt", "", workspace, "model-a");
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var created_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
            const created = try storage.configureInto(&create, &created_receipt, .{});
            try std.testing.expect(created == .accepted and created.accepted.created and !created.accepted.replayed);
            const session = created.accepted.session;
            const few = shared_fixtures.TwinRounds.start(&storage);
            var early_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
            const early = try storage.configureInto(&create, &early_receipt, .{});
            const few_rounds = few.taken();
            try std.testing.expect(early == .accepted and early.accepted.replayed);
            for (0..64) |index| {
                var key: [64]u8 = undefined;
                const name = try std.fmt.bufPrint(&key, "configure-receipt-history-{d}", .{index});
                try submitTestMessage(&storage, &tmp, name, name, session.slice(), "history");
            }
            for (0..64) |index| {
                var key: [64]u8 = undefined;
                const name = try std.fmt.bufPrint(&key, "configure-receipt-revision-{d}", .{index});
                var update = try completeConfiguration(name, session.slice(), workspace, if (index % 2 == 0) "model-b" else "model-a");
                try std.testing.expect((try storage.configure(&update, .{})) == .accepted);
            }
            const many = shared_fixtures.TwinRounds.start(&storage);
            var late_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
            const late = try storage.configureInto(&create, &late_receipt, .{});
            const many_rounds = many.taken();
            try std.testing.expect(late == .accepted and late.accepted.replayed);
            try std.testing.expect(few_rounds > 0);
            try std.testing.expectEqual(few_rounds, many_rounds);
        }
    }.run);
}

test "creation receipts and new Sessions use the first publication of the exact Workspace" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            try tmp.dir.createDir(std.testing.io, "a", .default_dir);
            try tmp.dir.createDir(std.testing.io, "b", .default_dir);
            var buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var a = try completeConfiguration("origin-a", "", buffer[0..try tmp.dir.realPathFile(std.testing.io, "a", &buffer)], "model-a");
            const b = buffer[0..try tmp.dir.realPathFile(std.testing.io, "b", &buffer)];
            var first = try completeConfiguration("origin-b", "", b, "model-a");
            var next = try completeConfiguration("origin-b-next", "", b, "model-a");
            var later = try completeConfiguration("origin-b-later", "", b, "model-a");
            const foreign = (try storage.configure(&a, .{})).accepted.session;
            const original = (try storage.configure(&first, .{})).accepted.session;
            const sibling = (try storage.configure(&next, .{})).accepted.session;
            const sequence = "SELECT created_seq FROM session WHERE session_ref=?1";
            const wrong = try store_testing.queryU64(&storage, sequence, .{foreign.slice()});
            const key = try store_testing.queryU64(&storage, sequence, .{original.slice()});
            const own = try store_testing.queryU64(&storage, sequence, .{sibling.slice()});
            try std.testing.expect(wrong < key and key < own);
            const change = "UPDATE session_origin SET workspace_key=?1 WHERE created_seq=?2";
            var receipt: @import("../../creation_receipt.zig").Configuration = undefined;
            for ([_]u64{ wrong, own }) |invalid| {
                try store_testing.exec(&storage, change, .{ invalid, own });
                try std.testing.expect((try storage.configureInto(&next, &receipt, .{})) == .session_damaged);
            }
            try store_testing.exec(&storage, change, .{ key, own });
            try std.testing.expect((try storage.configureInto(&next, &receipt, .{})).accepted.replayed);
            try std.testing.expectEqualStrings(b, receipt.workspace.slice());
            try store_testing.exec(&storage, change, .{ wrong, key });
            try std.testing.expect((try storage.configureInto(&first, &receipt, .{})) == .session_damaged);
            try std.testing.expect((try storage.configure(&later, .{})) == .session_damaged);
            try std.testing.expect(!storage.isFenced());
            try std.testing.expect((try storage.configureInto(&a, &receipt, .{})).accepted.replayed);
            try store_testing.exec(&storage, change, .{ key, key });
            try std.testing.expect(!(try storage.configure(&later, .{})).accepted.replayed);
        }
    }.run);
}

test "legacy creation receipts resolve null compaction and replay creating Message without created flag" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            try tmp.dir.createDir(std.testing.io, "project", .default_dir);
            const workspace = workspace_buffer[0..try tmp.dir.realPathFile(std.testing.io, "project", &workspace_buffer)];
            var create = try completeConfiguration("legacy-receipt-config", "", workspace, "model-a");
            create.configuration.compaction_trigger.state = .explicit_null;
            var settings = try completeConfiguration("legacy-receipt-message", "", workspace, "model-a");
            settings.configuration.compaction_trigger.state = .explicit_null;
            var message: wire_request.MessageCommand = .{ .configuration = settings.configuration };
            try message.key.set("legacy-receipt-message");
            message.text = try testingBytesContent(&tmp, "legacy-receipt-input", "initial");
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            var configured_session: protocol.Bounded(protocol.max_session_bytes) = undefined;
            var message_session: protocol.Bounded(protocol.max_session_bytes) = undefined;
            {
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var configured_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
                const configured = try storage.configureInto(&create, &configured_receipt, .{});
                var submitted_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
                const submitted = storage.submitMessageWithModelInto(&message, null, &submitted_receipt, .{});
                try std.testing.expect(configured == .accepted and submitted == .accepted);
                configured_session = configured.accepted.session;
                message_session = submitted.accepted.session;
                const expected = @import("../../model_capability.zig").compactionPolicy("model-a", true, null, null).compaction_trigger.?;
                try std.testing.expect(configured.accepted.configuration != null and submitted.accepted.configuration != null);
                try std.testing.expectEqual(@as(?u64, expected), configured.accepted.configuration.?.compaction_trigger);
                try std.testing.expectEqual(@as(?u64, expected), submitted.accepted.configuration.?.compaction_trigger);
                try std.testing.expectEqual(expected, try store_testing.queryU64(&storage, "SELECT compaction_trigger FROM session_revision WHERE session_ref=?1 AND revision=1", .{configured_session.slice()}));
                try std.testing.expectEqual(expected, try store_testing.queryU64(&storage, "SELECT compaction_trigger FROM session_revision WHERE session_ref=?1 AND revision=1", .{message_session.slice()}));
                try store_testing.exec(&storage, "UPDATE session_revision SET compaction_trigger=NULL WHERE session_ref=?1 AND revision=1", .{configured_session.slice()});
                try store_testing.exec(&storage, "UPDATE session_revision SET compaction_trigger=NULL WHERE session_ref=?1 AND revision=1", .{message_session.slice()});
                try store_testing.exec(&storage, "UPDATE command SET created=0 WHERE command_key=?1", .{message.key.slice()});
            }
            try tmp.dir.deleteDir(std.testing.io, "project");
            {
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const expected: u64 = 115200;
                var configured_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
                const configured = try storage.configureInto(&create, &configured_receipt, .{});
                try std.testing.expect(configured == .accepted and configured.accepted.replayed and configured.accepted.configuration != null);
                try std.testing.expectEqualStrings(configured_session.slice(), configured.accepted.session.slice());
                try std.testing.expectEqual(@as(?u64, expected), configured.accepted.configuration.?.compaction_trigger);
                var submitted_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
                const submitted = storage.submitMessageWithModelInto(&message, null, &submitted_receipt, .{});
                try std.testing.expect(submitted == .accepted and submitted.accepted.replayed and submitted.accepted.configuration != null);
                try std.testing.expectEqualStrings(message_session.slice(), submitted.accepted.session.slice());
                try std.testing.expectEqual(@as(?u64, expected), submitted.accepted.configuration.?.compaction_trigger);
                try std.testing.expectEqualStrings(workspace, configured_receipt.workspace.slice());
                try std.testing.expectEqualStrings(workspace, submitted_receipt.workspace.slice());

                try store_testing.exec(&storage, "UPDATE session_origin SET workspace='/different' WHERE birth_id=(SELECT birth_id FROM session WHERE session_ref=?1)", .{configured_session.slice()});
                try store_testing.exec(&storage, "UPDATE session_origin SET workspace_key=99 WHERE birth_id=(SELECT birth_id FROM session WHERE session_ref=?1)", .{message_session.slice()});
                try std.testing.expect((try storage.configureInto(&create, &configured_receipt, .{})) == .session_damaged);
                try std.testing.expect(storage.submitMessageWithModelInto(&message, null, &submitted_receipt, .{}) == .session_damaged);
                try std.testing.expect(!storage.isFenced());

                var no_origin = try completeConfiguration("no-origin-receipt", "", workspace, "model-a");
                no_origin.configuration.workspace.state = .omitted;
                try std.testing.expect((try storage.configure(&no_origin, .{})) == .accepted);
                const replay = try storage.configureInto(&no_origin, &configured_receipt, .{});
                try std.testing.expect(replay == .accepted and replay.accepted.replayed and replay.accepted.configuration != null);
                try std.testing.expectEqualStrings("", configured_receipt.workspace.slice());
            }
        }
    }.run);
}

test "creation receipt answers SessionDamaged without fencing for a mismatched revision identity or malformed tool sets" {
    try store_testing.forEachEngine(struct {
        const Damage = enum { revision_key, configured_missing, loaded_missing, configured_count, loaded_count, duplicate_name, configured_dangling, loaded_dangling, configured_ordinal, loaded_ordinal };
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |as_message| {
                for (std.enums.values(Damage)) |damage| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                    var create = try completeConfiguration("receipt-corrupt", "", workspace, "model-a");
                    create.configuration.tools = try .of(&.{ "bash", "find_tools", "web_search" });
                    create.configuration.loaded_tools = try .of(&.{ "bash", "find_tools" });
                    var message: wire_request.MessageCommand = .{ .configuration = create.configuration };
                    try message.key.set("receipt-corrupt");
                    message.text = try testingBytesContent(&tmp, "receipt-corrupt-input", "initial");
                    defer message.removeTemporaryContent(std.testing.io) catch unreachable;
                    const session = if (as_message) blk: {
                        var result_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
                        const result = storage.submitMessageWithModelInto(&message, null, &result_receipt, .{});
                        try std.testing.expect(result == .accepted);
                        break :blk result.accepted.session;
                    } else blk: {
                        var result_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
                        const result = try storage.configureInto(&create, &result_receipt, .{});
                        try std.testing.expect(result == .accepted);
                        break :blk result.accepted.session;
                    };
                    switch (damage) {
                        .revision_key => {
                            try submitTestMessage(&storage, &tmp, "receipt-corrupt-other", "receipt-corrupt-other", session.slice(), "other");
                            try store_testing.exec(&storage, "UPDATE session_revision SET command_key=?1 WHERE session_ref=?2 AND revision=1", .{ "receipt-corrupt-other", session.slice() });
                        },
                        .configured_missing => try store_testing.withoutForeignKeys(&storage, "UPDATE session_revision SET tool_set_id=9223372036854775807 WHERE session_ref=?1 AND revision=1", .{session.slice()}),
                        .loaded_missing => try store_testing.withoutForeignKeys(&storage, "UPDATE session_revision SET loaded_tool_set_id=9223372036854775807 WHERE session_ref=?1 AND revision=1", .{session.slice()}),
                        .configured_count => try store_testing.exec(&storage, "UPDATE tool_set SET member_count=member_count+1 WHERE tool_set_id=(SELECT tool_set_id FROM session_revision WHERE session_ref=?1 AND revision=1)", .{session.slice()}),
                        .loaded_count => try store_testing.exec(&storage, "UPDATE tool_set SET member_count=member_count+1 WHERE tool_set_id=(SELECT loaded_tool_set_id FROM session_revision WHERE session_ref=?1 AND revision=1)", .{session.slice()}),
                        .configured_ordinal, .loaded_ordinal => {
                            const set = if (damage == .configured_ordinal)
                                try store_testing.queryU64(&storage, "SELECT tool_set_id FROM session_revision WHERE session_ref=?1 AND revision=1", .{session.slice()})
                            else
                                try store_testing.queryU64(&storage, "SELECT loaded_tool_set_id FROM session_revision WHERE session_ref=?1 AND revision=1", .{session.slice()});
                            try store_testing.exec(&storage, "UPDATE tool_set_member SET ordinal=128 WHERE tool_set_id=?1 AND ordinal=0", .{set});
                        },
                        .configured_dangling, .loaded_dangling => {
                            const set = if (damage == .configured_dangling)
                                try store_testing.queryU64(&storage, "SELECT tool_set_id FROM session_revision WHERE session_ref=?1 AND revision=1", .{session.slice()})
                            else
                                try store_testing.queryU64(&storage, "SELECT loaded_tool_set_id FROM session_revision WHERE session_ref=?1 AND revision=1", .{session.slice()});
                            try store_testing.withoutForeignKeys(&storage, "UPDATE tool_set_member SET tool_record_id=9223372036854775807 WHERE tool_set_id=?1 AND ordinal=0", .{set});
                            try store_testing.exec(&storage, "UPDATE tool_set SET member_count=member_count-1 WHERE tool_set_id=?1", .{set});
                        },
                        .duplicate_name => {
                            const set = try store_testing.queryU64(&storage, "SELECT tool_set_id FROM session_revision WHERE session_ref=?1 AND revision=1", .{session.slice()});
                            const record = try store_testing.queryU64(&storage, "SELECT tool_record_id FROM tool_set_member WHERE tool_set_id=?1 AND ordinal=0", .{set});
                            try store_testing.exec(&storage, "UPDATE tool_set_member SET tool_record_id=?1 WHERE tool_set_id=?2 AND ordinal=1", .{ record, set });
                        },
                    }
                    var failed_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
                    if (as_message) {
                        try std.testing.expect(storage.submitMessageWithModelInto(&message, null, &failed_receipt, .{}) == .session_damaged);
                    } else {
                        try std.testing.expect((try storage.configureInto(&create, &failed_receipt, .{})) == .session_damaged);
                    }
                    try std.testing.expect(!storage.isFenced());
                }
            }
        }
    }.run);
}

test "caller owned creation receipt survives later Store operations and failed commit" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |as_message| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                const create = try completeConfiguration("owned-receipt", "", workspace, "model-a");
                var message: wire_request.MessageCommand = .{ .configuration = create.configuration };
                try message.key.set("owned-receipt");
                message.text = try testingBytesContent(&tmp, "owned-receipt-input", "initial");
                defer message.removeTemporaryContent(std.testing.io) catch unreachable;
                var receipt: @import("../../creation_receipt.zig").Configuration = undefined;
                var later_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
                var original: @import("../../creation_receipt.zig").Configuration = undefined;
                {
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    if (as_message) {
                        const first = storage.submitMessageWithModelInto(&message, null, &receipt, .{});
                        try std.testing.expect(first == .accepted and first.accepted.configuration != null);
                        try std.testing.expect(first.accepted.configuration.? == &receipt);
                    } else {
                        const first = try storage.configureInto(&create, &receipt, .{});
                        try std.testing.expect(first == .accepted and first.accepted.configuration != null);
                        try std.testing.expect(first.accepted.configuration.? == &receipt);
                    }
                    original = receipt;
                    var ordinary_create = create;
                    try ordinary_create.key.set("owned-receipt-wrapper-config");
                    const ordinary_config = try storage.configure(&ordinary_create, .{});
                    try std.testing.expect(ordinary_config == .accepted and ordinary_config.accepted.configuration == null);
                    var ordinary_message = message;
                    try ordinary_message.key.set("owned-receipt-wrapper-message");
                    const ordinary_submit = storage.submitMessageWithModel(&ordinary_message, null, .{});
                    try std.testing.expect(ordinary_submit == .accepted and ordinary_submit.accepted.configuration == null);
                    try expectCreationReceipt(original, receipt);
                    if (as_message) {
                        var changed = message;
                        try changed.configuration.?.model.value.set("model-b");
                        try std.testing.expect(storage.submitMessageWithModelInto(&changed, null, &later_receipt, .{}) == .conflict);
                        var rejected = message;
                        try rejected.key.set("owned-receipt-rejected");
                        rejected.configuration.?.workspace.value = .{};
                        try std.testing.expect(storage.submitMessageWithModelInto(&rejected, null, &later_receipt, .{}) == .rejected);
                        var failed = message;
                        try failed.key.set("owned-receipt-failed");
                        try std.testing.expect(storage.submitMessageWithModelInto(&failed, null, &later_receipt, .{ .before_commit = true }) == .infrastructure_failure);
                    } else {
                        var changed = create;
                        try changed.configuration.model.value.set("model-b");
                        try std.testing.expect((try storage.configureInto(&changed, &later_receipt, .{})) == .conflict);
                        var rejected = create;
                        try rejected.key.set("owned-receipt-rejected");
                        rejected.configuration.workspace.value = .{};
                        try std.testing.expect((try storage.configureInto(&rejected, &later_receipt, .{})) == .rejected);
                        var failed = create;
                        try failed.key.set("owned-receipt-failed");
                        try std.testing.expect((try storage.configureInto(&failed, &later_receipt, .{ .before_commit = true })) == .infrastructure_failure);
                    }
                    try expectCreationReceipt(original, receipt);
                }
                {
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    try std.testing.expectEqual(.absent, (try store_testing.observeCommandForTesting(&storage, "owned-receipt-failed")).status);
                    if (as_message) {
                        var retry = message;
                        try retry.key.set("owned-receipt-failed");
                        const accepted = storage.submitMessageWithModelInto(&retry, null, &later_receipt, .{});
                        try std.testing.expect(accepted == .accepted and !accepted.accepted.replayed and accepted.accepted.configuration != null);
                    } else {
                        var retry = create;
                        try retry.key.set("owned-receipt-failed");
                        const accepted = try storage.configureInto(&retry, &later_receipt, .{});
                        try std.testing.expect(accepted == .accepted and !accepted.accepted.replayed and accepted.accepted.configuration != null);
                    }
                    try expectCreationReceipt(original, receipt);
                }
            }
        }
    }.run);
}

test "offline creation receipt survives a later successful or failed write" {
    const Reply = union(enum) {
        configure: @import("../../command_reply.zig").ConfigureReply,
        message: @import("../../command_reply.zig").MessageReply,
    };
    const Job = struct {
        storage: *Store,
        configure: *const wire_request.ConfigureCommand,
        message: *const wire_request.MessageCommand,
        as_message: bool,
        faults: store_core.Faults,
        receipt: @import("../../creation_receipt.zig").Configuration = undefined,
        reply: Reply = undefined,

        fn run(job: *@This()) void {
            job.reply = if (job.as_message)
                .{ .message = job.storage.submitMessageWithModelInto(job.message, null, &job.receipt, job.faults) }
            else
                .{ .configure = job.storage.configureInto(job.configure, &job.receipt, job.faults) catch .infrastructure_failure };
        }

        fn expectSuccess(job: *@This(), model: []const u8) !void {
            const receipt = switch (job.reply) {
                .configure => |reply| blk: {
                    try std.testing.expect(reply == .accepted and reply.accepted.configuration != null);
                    break :blk reply.accepted.configuration.?;
                },
                .message => |reply| blk: {
                    try std.testing.expect(reply == .accepted and reply.accepted.configuration != null);
                    break :blk reply.accepted.configuration.?;
                },
            };
            try std.testing.expect(receipt == &job.receipt);
            try std.testing.expectEqualStrings(model, receipt.model.slice());
        }

        fn expectLost(job: *@This()) !void {
            switch (job.reply) {
                .configure => |reply| try std.testing.expect(reply == .infrastructure_failure),
                .message => |reply| try std.testing.expect(reply == .infrastructure_failure),
            }
        }
    };
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |as_message| for ([_]bool{ false, true }) |lost| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch {};
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                const first = try completeConfiguration("batch-receipt-first", "", workspace, "model-a");
                const second = try completeConfiguration("batch-receipt-second", "", workspace, "model-b");
                var first_message: wire_request.MessageCommand = .{ .configuration = first.configuration };
                try first_message.key.set("batch-receipt-first");
                first_message.text = try testingBytesContent(&tmp, "batch-receipt-first-input", "first");
                defer first_message.removeTemporaryContent(std.testing.io) catch unreachable;
                var second_message: wire_request.MessageCommand = .{ .configuration = second.configuration };
                try second_message.key.set("batch-receipt-second");
                second_message.text = try testingBytesContent(&tmp, "batch-receipt-second-input", "second");
                defer second_message.removeTemporaryContent(std.testing.io) catch unreachable;
                var first_job: Job = .{ .storage = &storage, .configure = &first, .message = &first_message, .as_message = as_message, .faults = .{} };
                var second_job: Job = .{ .storage = &storage, .configure = &second, .message = &second_message, .as_message = as_message, .faults = if (lost) .{ .before_commit = true, .rollback_failure = true } else .{} };
                first_job.run();
                second_job.run();
                try first_job.expectSuccess("model-a");
                if (lost) {
                    try second_job.expectLost();
                    try std.testing.expect(storage.isFenced());
                } else {
                    try second_job.expectSuccess("model-b");
                }
            };
        }
    }.run);
}

test "fresh creation rejects reused corrupt tool sets" {
    try store_testing.forEachEngine(struct {
        const Damage = enum { count, missing_member, duplicate_member, dangling_member, wrong_member, out_of_range_ordinal };
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |as_message| {
                for ([_]bool{ false, true }) |loaded| {
                    for (std.enums.values(Damage)) |damage| {
                        var tmp = std.testing.tmpDir(.{});
                        defer tmp.cleanup();
                        var storage: Store = undefined;
                        try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                        defer storage.close() catch unreachable;
                        var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                        const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                        var seed = try completeConfiguration("reuse-seed", "", workspace, "model-a");
                        seed.configuration.tools = try .of(&.{ "bash", "find_tools", "web_search" });
                        seed.configuration.loaded_tools = try .of(&.{ "bash", "find_tools" });
                        const created = try storage.configure(&seed, .{});
                        try std.testing.expect(created == .accepted);
                        const session = created.accepted.session;
                        const configured_set = try store_testing.queryU64(&storage, "SELECT tool_set_id FROM session_revision WHERE session_ref=?1 AND revision=1", .{session.slice()});
                        const loaded_set = try store_testing.queryU64(&storage, "SELECT loaded_tool_set_id FROM session_revision WHERE session_ref=?1 AND revision=1", .{session.slice()});
                        try std.testing.expect(configured_set != loaded_set);
                        const set = if (loaded) loaded_set else configured_set;
                        switch (damage) {
                            .count => try store_testing.exec(&storage, "UPDATE tool_set SET member_count=member_count+1 WHERE tool_set_id=?1", .{set}),
                            .missing_member => try store_testing.exec(&storage, "DELETE FROM tool_set_member WHERE tool_set_id=?1 AND ordinal=0", .{set}),
                            .out_of_range_ordinal => try store_testing.exec(&storage, "UPDATE tool_set_member SET ordinal=128 WHERE tool_set_id=?1 AND ordinal=0", .{set}),
                            .wrong_member => {
                                const replacement = try store_testing.queryU64(&storage, "SELECT min(tool_record_id) FROM tool_record WHERE tool_record_id NOT IN (SELECT tool_record_id FROM tool_set_member WHERE tool_set_id=?1)", .{set});
                                try store_testing.exec(&storage, "UPDATE tool_set_member SET tool_record_id=?1 WHERE tool_set_id=?2 AND ordinal=0", .{ replacement, set });
                            },
                            .dangling_member => {
                                try store_testing.withoutForeignKeys(&storage, "UPDATE tool_set_member SET tool_record_id=9223372036854775807 WHERE tool_set_id=?1 AND ordinal=0", .{set});
                                try store_testing.exec(&storage, "UPDATE tool_set SET member_count=member_count-1 WHERE tool_set_id=?1", .{set});
                            },
                            .duplicate_member => {
                                const record = try store_testing.queryU64(&storage, "SELECT tool_record_id FROM tool_set_member WHERE tool_set_id=?1 AND ordinal=0", .{set});
                                try store_testing.exec(&storage, "UPDATE tool_set_member SET tool_record_id=?1 WHERE tool_set_id=?2 AND ordinal=1", .{ record, set });
                            },
                        }
                        var create = seed;
                        try create.key.set("reuse-target");
                        var receipt: @import("../../creation_receipt.zig").Configuration = undefined;
                        if (as_message) {
                            var message: wire_request.MessageCommand = .{ .configuration = create.configuration };
                            try message.key.set("reuse-target");
                            message.text = try testingBytesContent(&tmp, "reuse-target-input", "initial");
                            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
                            try std.testing.expect(storage.submitMessageWithModelInto(&message, null, &receipt, .{}) == .session_damaged);
                        } else {
                            try std.testing.expect((try storage.configureInto(&create, &receipt, .{})) == .session_damaged);
                        }
                        try std.testing.expect(!storage.isFenced());
                        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
                        try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key=?1", .{"reuse-target"}));
                    }
                }
            }
        }
    }.run);
}

test "creation image defaults and parent authority match receipts on replay" {
    const product = @import("../../product_defaults.zig");
    const can_read_images = @import("../../os/read_image_file.zig").available;
    try store_testing.forEachEngine(struct {
        const Loaded = enum { omitted, reachable, missing_discovery };
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |as_message| for ([_]bool{ false, true }) |with_parent| for ([_]bool{ false, true }) |images| for ([_]bool{ false, true }) |explicit| for (std.enums.values(Loaded)) |loaded| {
                var stage: []const u8 = "open";
                errdefer std.debug.print("image-default case: message={} parent={} images={} explicit={} loaded={s} stage={s}\n", .{ as_message, with_parent, images, explicit, @tagName(loaded), stage });
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                const policy = @import("configuration.zig").catalogPolicy("codex", "azure");
                for (storage.servedSet().entries[0..storage.servedSet().len]) |*entry| {
                    if (entry.name.eql(policy.name)) entry.formats = .{ .policy = &policy };
                }
                var create = try completeConfiguration("image-default-create", "", workspace, if (images) "unlisted-model" else "gpt-3.5-turbo-0125");
                create.configuration.compaction_trigger.state = .omitted;
                create.configuration.tools = if (explicit) try .of(&.{"bash"}) else .{};
                if (loaded != .omitted) create.configuration.loaded_tools = if (!explicit and loaded == .reachable) try .of(&.{ "bash", "find_tools" }) else try .of(&.{"bash"});
                if (with_parent) {
                    var parent = try completeConfiguration("image-default-parent", "", workspace, "unlisted-model");
                    parent.configuration.tools = .{ .state = .value };
                    for (@import("../../tools.zig").built_in_tool_set.records) |record| {
                        if (!std.mem.eql(u8, record.name, "read_image")) try parent.configuration.tools.insert(record.name);
                    }
                    stage = "parent creation";
                    const result = try storage.configure(&parent, .{});
                    try std.testing.expect(result == .accepted);
                    create.configuration.workspace.state = .omitted;
                    create.configuration.parent.state = .value;
                    try create.configuration.parent.value.set(result.accepted.session.slice());
                }
                var message: wire_request.MessageCommand = .{ .configuration = create.configuration };
                try message.key.set("image-default-create");
                message.text = try testingBytesContent(&tmp, "image-default-input", "initial");
                defer message.removeTemporaryContent(std.testing.io) catch unreachable;
                var fresh: @import("../../creation_receipt.zig").Configuration = undefined;
                var replay: @import("../../creation_receipt.zig").Configuration = undefined;
                const refused = !explicit and loaded == .missing_discovery;
                stage = "creation and replay";
                if (as_message) {
                    const first = storage.submitMessageWithModelInto(&message, null, &fresh, .{});
                    const again = storage.submitMessageWithModelInto(&message, null, &replay, .{});
                    if (refused) {
                        try std.testing.expect(first == .rejected and again == .rejected);
                        try std.testing.expectEqual(protocol.MessageRejection.loaded_tools_unreachable, first.rejected.code);
                        try std.testing.expect(again.rejected.replayed);
                        continue;
                    }
                    try std.testing.expect(first == .accepted and again == .accepted and again.accepted.replayed);
                    try std.testing.expect(first.accepted.configuration == &fresh and again.accepted.configuration == &replay);
                    try std.testing.expectEqualStrings(first.accepted.session.slice(), again.accepted.session.slice());
                } else {
                    const first = try storage.configureInto(&create, &fresh, .{});
                    const again = try storage.configureInto(&create, &replay, .{});
                    if (refused) {
                        try std.testing.expect(first == .rejected and again == .rejected);
                        try std.testing.expectEqual(protocol.ConfigurationRejection.loaded_tools_unreachable, first.rejected.code);
                        try std.testing.expect(again.rejected.replayed);
                        continue;
                    }
                    try std.testing.expect(first == .accepted and again == .accepted and again.accepted.replayed);
                    try std.testing.expect(first.accepted.configuration == &fresh and again.accepted.configuration == &replay);
                    try std.testing.expectEqualStrings(first.accepted.session.slice(), again.accepted.session.slice());
                }
                stage = "receipt defaults";
                const defaults = product.creationTools(images, can_read_images and !with_parent);
                try std.testing.expectEqualStrings(if (explicit) "bash" else defaults, fresh.tools.slice());
                try std.testing.expectEqualStrings(if (explicit) "bash" else if (loaded == .reachable) "bash,find_tools" else defaults, fresh.loaded_tools.slice());
                try expectCreationReceipt(fresh, replay);
            };
        }
    }.run);
}

test "fresh Messages enforce connection model policy while committed answers replay" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "policy-session");
            var message: wire_request.MessageCommand = .{};
            try message.key.set("policy-accepted");
            try message.session.set(session.slice());
            message.text = try testingBytesContent(&tmp, "policy-input", "hello");
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}) == .accepted);

            var policy = @import("configuration.zig").catalogPolicy("codex", "openai");
            policy.models.allow = &.{"other-*"};
            for (storage.servedSet().entries[0..storage.servedSet().len]) |*entry| entry.formats = .{ .policy = &policy };
            try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}).accepted.replayed);
            try message.key.set("policy-refused");
            const refused = storage.submitMessageWithModel(&message, null, .{});
            try std.testing.expectEqual(protocol.MessageRejection.model_not_allowed, refused.rejected.code);
            try std.testing.expect(!refused.rejected.replayed);
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const settings = try completeConfiguration("policy-create-settings", "", workspace, "blocked-model");
            var creating: wire_request.MessageCommand = .{ .configuration = settings.configuration };
            try creating.key.set("policy-create-refused");
            creating.text = try testingBytesContent(&tmp, "policy-create-input", "start");
            defer creating.removeTemporaryContent(std.testing.io) catch unreachable;
            const creation = storage.submitMessageWithModel(&creating, null, .{});
            try std.testing.expectEqual(protocol.MessageRejection.model_not_allowed, creation.rejected.code);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
            policy.models.allow = null;
            try std.testing.expect(storage.submitMessageWithModel(&creating, null, .{}).rejected.replayed);
            const replay = storage.submitMessageWithModel(&message, null, .{});
            try std.testing.expectEqual(protocol.MessageRejection.model_not_allowed, replay.rejected.code);
            try std.testing.expect(replay.rejected.replayed);
            try message.key.set("policy-allowed");
            try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}) == .accepted);
        }
    }.run);
}
