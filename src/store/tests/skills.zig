const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const configuration_domain = @import("../domain/configuration.zig");
const store_testing = @import("../testing.zig");
const completeConfiguration = store_testing.completeConfiguration;
const completeMessage = store_testing.completeMessage;
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;
const TestingCall = shared_fixtures.TestingCall;
const TestingConfiguring = shared_fixtures.TestingConfiguring;
const TestingScript = shared_fixtures.TestingScript;
const completeSessionStop = shared_fixtures.completeSessionStop;
const settleCallsForTesting = shared_fixtures.settleCallsForTesting;
const testingAgentSpec = shared_fixtures.testingAgentSpec;
const testingBytesContent = shared_fixtures.testingBytesContent;
const testingContentReference = shared_fixtures.testingContentReference;
const testingSessionReportWithProfile = shared_fixtures.testingSessionReportWithProfile;

const encoded_catalog = "{\"entries\":[{\"name\":\"demo\",\"description\":\"Demo\",\"path\":\"/gone/demo/SKILL.md\"}]}";
const catalog_instruction = "Available skills: demo at /gone/demo/SKILL.md";

test "start_agent imports authored content atomically and retries after reopen without a catalog" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |before_commit| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                var opened = true;
                defer if (opened) storage.close() catch unreachable;
                var create = try completeConfiguration("skills-six-parent", "", "model-a");
                create.configuration.tools = try .of(&.{"start_agent"});
                const parent = (try storage.configure(&create, .{})).accepted.session;
                try submitTestMessage(&storage, &tmp, "skills-six-input", "skills-six-input", parent.slice(), "Please start a fresh worker");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleCallsForTesting(&storage, &tmp, model, "skills-six-call", &.{.{
                    .item_id = "skills-six-item",
                    .name = "start_agent",
                    .encoded_call_id = "skills-six-call",
                    .decoded_call_id = "skills-six-call",
                    .encoded_arguments = "{}",
                    .decoded_arguments = "{}",
                }});
                const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                const baseline = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
                const parent_position = (try store_core.readSessionForTesting(&storage, parent.slice())).?.next_position;
                const task = "A distinct child task captured after its parent existed";
                const authored = "Distinct child-authored instructions, not a catalog";
                const schema = "{\"type\":\"object\",\"properties\":{\"six_imports\":{\"type\":\"boolean\"}}}";
                var spec = try testingAgentSpec(&.{}, "ask");
                spec.instructions = .{ .state = .value, .borrowed = authored.ptr, .length = authored.len, .digest = protocol.contentDigest(authored) };
                spec.output_schema = .{ .state = .value, .borrowed = schema.ptr, .length = schema.len, .digest = protocol.contentDigest(schema) };
                const Capture = struct {
                    child: protocol.Bounded(protocol.session_id_bytes) = .{},
                    calls: usize = 0,
                    fn call(context: *anyopaque, admission: Store.MessageAdmission) void {
                        const self: *@This() = @ptrCast(@alignCast(context));
                        self.child.set(admission.session) catch unreachable;
                        self.calls += 1;
                    }
                };
                var capture: Capture = .{};
                const callback: Store.MessageCommitted = .{ .context = &capture, .call = Capture.call };
                try std.testing.expectError(if (before_commit) error.InjectedCommitFailure else error.InjectedContentImportFailure, storage.startAgent(action.binding, parent.slice(), task, true, &spec, callback, .{
                    .before_commit = before_commit,
                    .content_import = !before_commit,
                }));
                try std.testing.expect(storage.isFenced());
                try std.testing.expectEqual(@as(usize, 0), capture.calls);
                try storage.close();
                opened = false;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                opened = true;
                try std.testing.expectEqual(baseline, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(DISTINCT session_ref) FROM conversation_entry WHERE catalog_content_id IS NOT NULL", .{}));
                try std.testing.expectEqual(parent_position, (try store_core.readSessionForTesting(&storage, parent.slice())).?.next_position);
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code IS NOT NULL", .{}));
                try std.testing.expect(try storage.startAgent(action.binding, parent.slice(), task, true, &spec, callback, .{}) == .started);
                try std.testing.expectEqual(@as(usize, 1), capture.calls);
                try std.testing.expectEqual(baseline + 5, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
                var result_buffer: [64]u8 = undefined;
                const started = try std.fmt.bufPrint(&result_buffer, "Started {s}.", .{capture.child.slice()});
                for ([_][]const u8{ authored, schema, task, started }) |bytes| {
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM content WHERE digest=?1 AND byte_length=?2 AND private=0", .{ store_testing.Blob{ .bytes = &protocol.contentDigest(bytes) }, bytes.len }));
                }
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(DISTINCT session_ref) FROM conversation_entry WHERE catalog_content_id IS NOT NULL", .{}));
                const child = (try store_core.readSessionForTesting(&storage, capture.child.slice())).?;
                try std.testing.expectEqualSlices(u8, &protocol.contentDigest(authored), &(try testingContentReference(&storage, child.instructions_id.?)).digest);
            }
        }
    }.run);
}

test "historical catalog provenance and content visibility survive damage without fencing" {
    try store_testing.forEachEngine(struct {
        const Corruption = enum { detached, private_metadata, private_instruction, deleted_metadata, deleted_instruction };

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Corruption)) |corruption| {
                errdefer std.debug.print("catalog damage {s}\n", .{@tagName(corruption)});
                try damaged(case, corruption);
            }
        }

        fn damaged(case: *store_testing.Case, corruption: Corruption) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "skills-certificate");
            try store_testing.seedCatalog(&storage, session.slice(), encoded_catalog, catalog_instruction);
            try submitTestMessage(&storage, &tmp, "skills-certificate-input", "skills-certificate-input", session.slice(), "Read the catalog");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var before_buffer: [1024]u8 = undefined;
            const before = try shared_fixtures.renderTestingRequest(&storage, binding, &before_buffer);
            const metadata = "(SELECT catalog_content_id FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL ORDER BY session_position DESC LIMIT 1)";
            const instruction = "(SELECT content_id FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL)";
            switch (corruption) {
                .detached => try store_testing.exec(&storage, "DELETE FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL", .{session.slice()}),
                .private_metadata => try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=" ++ metadata, .{session.slice()}),
                .private_instruction => try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=" ++ instruction, .{session.slice()}),
                .deleted_metadata => try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=" ++ metadata, .{session.slice()}),
                .deleted_instruction => try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=" ++ instruction, .{session.slice()}),
            }
            try std.testing.expect(std.mem.indexOf(u8, before, catalog_instruction) != null);
            var after: [1024]u8 = undefined;
            const request = shared_fixtures.renderTestingRequest(&storage, binding, &after);
            switch (corruption) {
                .private_metadata, .private_instruction => {
                    try std.testing.expectError(error.SessionDamaged, request);
                    try std.testing.expect(!storage.isFenced());
                    try std.testing.expectError(error.SessionDamaged, testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full));
                },
                .detached => try std.testing.expect(std.mem.indexOf(u8, try request, catalog_instruction) == null),
                .deleted_metadata, .deleted_instruction => {
                    if (corruption == .deleted_metadata) {
                        try std.testing.expectEqualStrings(before, try request);
                    } else {
                        const expected = try std.mem.replaceOwned(u8, std.testing.allocator, before, catalog_instruction, "");
                        defer std.testing.allocator.free(expected);
                        try std.testing.expectEqualStrings(expected, try request);
                    }
                    std.testing.allocator.free(try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full));
                },
            }
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a new Session has no catalog and historical instructions require their catalog source" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "skills-empty");
            const count_sql = "SELECT count(*) FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL";
            try std.testing.expectEqual(0, try store_testing.queryU64(&storage, count_sql, .{session.slice()}));
            try store_testing.seedCatalog(&storage, session.slice(), encoded_catalog, catalog_instruction);
            const constraint_error = if (case.engine == .mysql) error.MysqlFixtureFailed else error.StatementFailed;
            try std.testing.expectError(constraint_error, store_testing.exec(&storage, "UPDATE conversation_entry SET catalog_content_id=NULL WHERE session_ref=?1 AND catalog_content_id IS NOT NULL", .{session.slice()}));
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, count_sql, .{session.slice()}));
        }
    }.run);
}

test "skills initial catalog equal to an earlier Session's shares its content and starts the conversation" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var sessions: [2]protocol.Bounded(protocol.max_session_bytes) = undefined;
            for (&sessions, [_][]const u8{ "skills-shared-first", "skills-shared-second" }) |*session, key| {
                session.* = try configureTestSession(&storage, key);
                try store_testing.seedCatalog(&storage, session.slice(), encoded_catalog, catalog_instruction);
            }
            const catalog_sql = "SELECT catalog_content_id FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL ORDER BY session_position DESC LIMIT 1";
            const text_sql = "SELECT content_id FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL";
            try std.testing.expectEqual(try store_testing.queryU64(&storage, catalog_sql, .{sessions[0].slice()}), try store_testing.queryU64(&storage, catalog_sql, .{sessions[1].slice()}));
            try std.testing.expectEqual(try store_testing.queryU64(&storage, text_sql, .{sessions[0].slice()}), try store_testing.queryU64(&storage, text_sql, .{sessions[1].slice()}));
            for (sessions) |session| try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT entry_ordinal FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL", .{session.slice()}));
        }
    }.run);
}

test "a Message's replay whose admission names other content answers SessionDamaged without fencing" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "replay-content");
            var first = try completeMessage("replay-content-first", session.slice(), try tmp.dir.createFile(std.testing.io, "first", .{ .read = true }), "first text");
            try first.text.file.?.writeStreamingAll(std.testing.io, "first text");
            defer first.removeTemporaryContent(std.testing.io) catch unreachable;
            var second = try completeMessage("replay-content-second", session.slice(), try tmp.dir.createFile(std.testing.io, "second", .{ .read = true }), "second text");
            try second.text.file.?.writeStreamingAll(std.testing.io, "second text");
            defer second.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(storage.submitMessageWithModel(&first, null, .{}) == .accepted);
            try std.testing.expect(storage.submitMessageWithModel(&second, null, .{}) == .accepted);
            try std.testing.expect(storage.submitMessageWithModel(&first, null, .{}).accepted.replayed);
            const other = try store_testing.queryU64(&storage, "SELECT m.content_id FROM admission m WHERE m.command_key=?1", .{"replay-content-second"});
            try store_testing.exec(&storage, "UPDATE admission SET content_id=?2 WHERE command_key=?1", .{ "replay-content-first", other });
            try std.testing.expect(storage.submitMessageWithModel(&first, null, .{}) == .session_damaged);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "peer Messages keep slash text literal when the recipient has a historical catalog" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const sender = try shared_fixtures.configurePeerSender(&storage, "skills-peer-accept-sender");
            const receiver = try configureTestSession(&storage, "skills-peer-accept-receiver");
            try store_testing.seedCatalog(&storage, receiver.slice(), encoded_catalog, catalog_instruction);
            const authored = "check the flaky tests /demo";
            const action = try shared_fixtures.proposeMessageAgent(&storage, &tmp, sender.slice(), receiver.slice(), authored);
            var activity_request: protocol.ActivityPage = .{ .session = receiver };
            activity_request.position = (try store_core.activityPageForTesting(&storage, activity_request)).end;
            try std.testing.expect(try store_testing.sendMessage(&storage, action, receiver.slice()));
            const page = try store_core.activityPageForTesting(&storage, activity_request);
            try std.testing.expectEqual(@as(usize, 1), page.count);
            const received = switch (page.items[0].value) {
                .admission, .received => |message| message,
                else => return error.TestUnexpectedResult,
            };
            try std.testing.expectEqualStrings(sender.slice(), received.origin.peer.session.slice());
            try std.testing.expectEqualSlices(u8, &protocol.contentDigest(authored), &received.content.value.text.digest);
            try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM context_capture WHERE kind='skill'", .{}));
        }
    }.run);
}

test "replaying a Message with historical skill bindings preserves archive intent" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "skills-archive-session");
            var archive: protocol.SessionArchiveCommand = .{ .session = session };
            try archive.key.set("skills-archive");
            try std.testing.expect(storage.archiveSession(&archive, .{}) == .accepted);
            try std.testing.expectEqual(protocol.SessionArchiveState.archived, (try storage.inspectSessionForTesting(session.slice())).archive_state);
            const text = "use /demo";
            var command = try completeMessage("skills-archive-admitted", session.slice(), try tmp.dir.createFile(std.testing.io, "admitted", .{ .read = true }), text);
            defer command.removeTemporaryContent(std.testing.io) catch unreachable;
            try command.text.file.?.writeStreamingAll(std.testing.io, text);
            const accepted = storage.submitMessageWithModel(&command, null, .{});
            try std.testing.expect(accepted == .accepted and !accepted.accepted.replayed);
            try std.testing.expectEqual(protocol.SessionArchiveState.active, (try storage.inspectSessionForTesting(session.slice())).archive_state);
            try store_testing.seedBound(&storage, session.slice(), accepted.accepted.admission_id, .{ .skills = &.{.{ .name = "demo", .bytes = "old skill" }} });
            try archive.key.set("skills-archive-again");
            try std.testing.expect(storage.archiveSession(&archive, .{}) == .accepted);
            try std.testing.expectEqual(protocol.SessionArchiveState.archived, (try storage.inspectSessionForTesting(session.slice())).archive_state);
            const replay = storage.submitMessageWithModel(&command, null, .{});
            try std.testing.expect(replay == .accepted and replay.accepted.replayed);
            try std.testing.expectEqual(protocol.SessionArchiveState.archived, (try storage.inspectSessionForTesting(session.slice())).archive_state);
        }
    }.run);
}

test "historical skills keep the typed text once and project each bound skill as its own entry after it" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "bound-config");
            const typed = "use /other then /demo";
            const body = "Skill file: \"/skills/same/SKILL.md\"\n\nsame body";
            var command = try completeMessage("bound-message", session.slice(), try tmp.dir.createFile(std.testing.io, "typed", .{ .read = true }), typed);
            try command.text.file.?.writeStreamingAll(std.testing.io, typed);
            defer command.removeTemporaryContent(std.testing.io) catch unreachable;
            const bound: store_testing.Bound = .{ .skills = &.{
                .{ .name = "other", .bytes = body }, .{ .name = "demo", .bytes = body }, .{ .name = "s3", .bytes = "three" }, .{ .name = "s4", .bytes = "four" },
                .{ .name = "s5", .bytes = "five" },  .{ .name = "s6", .bytes = "six" },  .{ .name = "s7", .bytes = "seven" }, .{ .name = "s8", .bytes = "eight" },
            } };
            const reply = storage.submitMessageWithModel(&command, null, .{});
            try std.testing.expect(reply == .accepted);
            try std.testing.expectEqualSlices(u8, &protocol.contentDigest(typed), &reply.accepted.content.text.digest);
            try store_testing.seedBound(&storage, session.slice(), reply.accepted.admission_id, bound);
            const page = try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = .initOne(.admission) });
            try std.testing.expectEqualSlices(u8, &protocol.contentDigest(typed), &page.items[0].value.admission.content.value.text.digest);
            try std.testing.expectEqual(@as(u64, 7), try store_testing.queryU64(&storage, "SELECT count(DISTINCT content_id) FROM context_capture WHERE kind='skill'", .{}));
            _ = (try storage.admitNextModelAttempt(.{})).?;
            const Entry = struct { kind: u64, skill: u64, name: []const u8, bytes: []const u8 };
            const expected = [_]Entry{ .{ .kind = 1, .skill = 0, .name = "", .bytes = typed }, .{ .kind = 4, .skill = 1, .name = "other", .bytes = body }, .{ .kind = 4, .skill = 2, .name = "demo", .bytes = body }, .{ .kind = 4, .skill = 8, .name = "s8", .bytes = "eight" } };
            const first = try store_testing.queryU64(&storage, "SELECT min(session_position) FROM conversation_entry WHERE session_ref=?1 AND entry_kind IN (1,4)", .{session.slice()});
            for (expected) |entry| {
                const offset = entry.skill;
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry e JOIN content c ON c.content_id=e.content_id " ++
                    "LEFT JOIN context_capture k ON k.admission_id=e.source_skill_admission_id AND k.position=e.source_skill_position " ++
                    "WHERE e.session_ref=?1 AND e.session_position=?2 AND e.entry_kind=?3 AND coalesce(e.source_skill_position,0)=?4 AND coalesce(k.name,'')=?5 AND c.digest=?6", .{ session.slice(), first + offset, entry.kind, entry.skill, entry.name, store_testing.Blob{ .bytes = &protocol.contentDigest(entry.bytes) } }));
            }
            const constraint_error = if (case.engine == .mysql) error.MysqlFixtureFailed else error.SqliteExecFailed;
            try std.testing.expectError(constraint_error, store_testing.exec(&storage, "UPDATE conversation_entry SET source_skill_position=NULL WHERE entry_kind=4", .{}));
        }
    }.run);
}

test "initial configuration refusals keep the command without creating a Session" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Case = struct { field: []const u8, value: []const u8, code: protocol.MessageRejection };
            const cases = [_]Case{
                .{ .field = "model", .value = "", .code = .invalid_model },
                .{ .field = "tool", .value = "skill", .code = .unknown_tool },
                .{ .field = "label", .value = "bad\nlabel", .code = .invalid_label },
            };
            for (cases) |test_case| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var configure = try completeConfiguration("inline-invalid-config", "", "model-a");
                const configuration = &configure.configuration;
                if (std.mem.eql(u8, test_case.field, "model")) try configuration.model.value.set(test_case.value);
                if (std.mem.eql(u8, test_case.field, "tool")) configuration.tools = try .of(&.{test_case.value});
                if (std.mem.eql(u8, test_case.field, "label")) {
                    configuration.label.state = .value;
                    try configuration.label.value.set(test_case.value);
                }
                var command: wire_request.MessageCommand = .{ .key = configure.key, .configuration = configuration.*, .text = .{ .state = .value, .borrowed = "authored".ptr, .length = 8, .digest = protocol.contentDigest("authored") } };
                const baseline = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
                const reply = storage.submitMessageWithModel(&command, null, .{});
                try std.testing.expect(reply == .rejected);
                try std.testing.expectEqual(test_case.code, reply.rejected.code);
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission", .{}));
                try std.testing.expectEqual(baseline + 1, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM command cmd JOIN content c ON c.content_id=cmd.primary_content_id WHERE cmd.command_key=?1 AND cmd.accepted=0 AND c.byte_length=8 AND c.digest=?2 AND c.form=0 AND cmd.secondary_content_id IS NULL", .{ command.key.slice(), store_testing.Blob{ .bytes = &protocol.contentDigest("authored") } }));
            }
        }
    }.run);
}

test "configuration validation borrows one Store-owned plan through content imports" {
    const Ready = @FieldType(configuration_domain.Validation, "ready");
    try std.testing.expect(Ready == *const configuration_domain.ValidatedConfiguration);
    if (comptime Ready == *const configuration_domain.ValidatedConfiguration) {
        try store_testing.forEachEngine(struct {
            fn run(case: *store_testing.Case) !void {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "borrowed-plan-config");
                var update = try completeConfiguration("borrowed-plan-update", session.slice(), "model-a");
                update.configuration.instructions = try testingBytesContent(&tmp, "plan-instructions", "new retained plan instructions");
                defer update.removeTemporaryContent(std.testing.io) catch unreachable;
                update.configuration.label.state = .value;
                try update.configuration.label.value.set("retained");
                update.configuration.permission_mode.state = .value;
                try update.configuration.permission_mode.value.set("ask");
                {
                    const Check = struct {
                        original_instructions: ?@FieldType(configuration_domain.CurrentConfiguration, "instructions_id") = null,
                        checked: u8 = 0,

                        pub fn ready(check: *@This(), plan: *const configuration_domain.ValidatedConfiguration, reads: *configuration_domain.ConfigurationReads) !void {
                            try std.testing.expect(plan == &reads.validated);
                            check.original_instructions = plan.before.?.instructions_id;
                            try std.testing.expect(plan.before.?.label == null);
                            check.checked += 1;
                        }

                        pub fn applied(check: *@This(), plan: *const configuration_domain.ValidatedConfiguration, reads: *configuration_domain.ConfigurationReads, answer: *const configuration_domain.Applied) !void {
                            try std.testing.expect(plan == &reads.validated);
                            try std.testing.expectEqual(check.original_instructions.?, plan.before.?.instructions_id);
                            try std.testing.expect(reads.next.instructions_id != check.original_instructions.?);
                            try std.testing.expect(plan.before.?.label == null);
                            try std.testing.expectEqualStrings("retained", reads.next.label.?.slice());
                            const expected: std.EnumSet(protocol.SessionField) = .initMany(&.{ .instructions, .permission_mode, .label });
                            try std.testing.expectEqual(expected, answer.changes);
                            check.checked += 1;
                        }
                    };
                    const entry = try store_core.enterFixture(storage.testingLane(), .none);
                    defer entry.release();
                    var updating: TestingConfiguring(Check) = .{ .storage = &storage, .session = session.slice(), .configuration = &update.configuration };
                    try TestingScript(@TypeOf(updating)).run(&entry, &updating);
                    try std.testing.expectEqual(@as(u8, 2), updating.check.checked);
                }
                const saved = (try store_core.readSessionForTesting(&storage, session.slice())).?;
                try std.testing.expectEqual(@as(u64, 1), saved.revision);
                try std.testing.expect(saved.label == null);
                try std.testing.expect(!storage.isFenced());
            }
        }.run);
    }
}

test "find_tools can settle until the child receives its parent’s Stop" {
    try store_testing.forEachEngine(struct {
        const Timing = enum { before_receipt, after_receipt };

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Timing)) |timing| try check(case, timing);
        }

        fn check(case: *store_testing.Case, timing: Timing) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var create = try completeConfiguration("stop-calls", "", "model-a");
            create.configuration.tools = try .of(&.{ "find_tools", "shell" });
            create.configuration.loaded_tools = try .of(&.{"find_tools"});
            const session = (try storage.configure(&create, .{})).accepted.session;
            const root = try configureTestSession(&storage, "stop-calls-root");
            try store_testing.attach(&storage, root.slice(), session.slice());
            try submitTestMessage(&storage, &tmp, "stop-calls-input", "stop-calls-key", session.slice(), "find shell");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const calls = [_]TestingCall{
                .{ .item_id = "find", .name = "find_tools", .encoded_call_id = "find", .decoded_call_id = "find", .encoded_arguments = "{\\\"words\\\":\\\"shell\\\"}", .decoded_arguments = "{\"words\":\"shell\"}" },
            };
            try settleCallsForTesting(&storage, &tmp, model, "stop-calls", &calls);
            const find = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            try std.testing.expect(find.tool == .find_tools);
            var stop = try completeSessionStop("stop-calls-root-stop", root.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE kind='stop' AND delivered IS NULL AND target_ref=?1", .{session.slice()}));
            const open_sql = "SELECT count(*) FROM action_operation WHERE parent_operation_id=?1 AND resolution_code IS NULL";
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, open_sql, .{model.operation_id}));
            const revisions = try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1", .{session.slice()});

            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var words: @import("../../find_tools_words.zig").FindTools = .{ .count = 1 };
            words.words[0] = "shell";
            switch (timing) {
                .before_receipt => {
                    try storage.findTools(find.binding, arena.allocator(), &words, null, .{});
                    try store_testing.drainPeerMail(&storage);
                },
                .after_receipt => {
                    try store_testing.drainPeerMail(&storage);
                    try std.testing.expectError(error.StaleActionAttemptBinding, storage.findTools(find.binding, arena.allocator(), &words, null, .{}));
                },
            }
            const outcome: []const u8 = if (timing == .before_receipt) "succeeded" else "cancelled";
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE parent_operation_id=?1 AND resolution_code=?2", .{ model.operation_id, outcome }));
            const loads: u64 = @intFromBool(timing == .before_receipt);
            try std.testing.expectEqual(revisions + loads, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1", .{session.slice()}));
            const key = try std.fmt.allocPrint(arena.allocator(), "rui.core/find_tools/{d}", .{find.binding.action_id});
            try std.testing.expectEqual(loads, try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key=?1", .{key}));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "compound submission commits its callback once without expanding slash text" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Capture = @import("../../InputCapture.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var used: std.atomic.Value(u64) = .init(0);
            var capture: Capture = undefined;
            const loan = try store_testing.captureTestParts(&tmp, &capture, &used, &.{ .{ .bytes = "first" }, .{ .bytes = "/demo" } });
            defer capture.close();
            const config = try completeConfiguration("compound-skills", "", "model-a");
            var command: wire_request.MessageCommand = .{ .key = config.key, .configuration = config.configuration };
            var commits: shared_fixtures.TestingCommits = .{};
            const baseline = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
            const failed = try storage.submitMessageParts(&command, loan, commits.callback(), .{ .before_commit = true });
            try std.testing.expect(failed == .infrastructure_failure);
            try std.testing.expectEqual(@as(usize, 0), commits.count);
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try std.testing.expectEqual(baseline, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM context_capture WHERE kind='skill'", .{}));
            const accepted = try storage.submitMessageParts(&command, loan, commits.callback(), .{});
            try std.testing.expect(accepted == .accepted and !accepted.accepted.replayed);
            try std.testing.expectEqual(@as(usize, 1), commits.count);
            try std.testing.expectEqual(accepted.accepted.admission_id, commits.calls[0].admission_id);
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(DISTINCT session_ref) FROM conversation_entry WHERE catalog_content_id IS NOT NULL", .{}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM context_capture WHERE kind='skill'", .{}));
            try std.testing.expect((try storage.submitMessageParts(&command, loan, commits.callback(), .{})).accepted.replayed);
            try std.testing.expectEqual(@as(usize, 1), commits.count);
        }
    }.run);
}

test "every other setting survives the revision a find_tools load makes" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var create = try completeConfiguration("load-keeps", "", "model-a");
            create.configuration.tools = try .of(&.{ "find_tools", "shell" });
            create.configuration.loaded_tools = try .of(&.{"find_tools"});
            create.configuration.compaction_instructions = try testingBytesContent(&tmp, "load-keeps-text", "keep the ledger");
            create.configuration.instructions = try testingBytesContent(&tmp, "load-keeps-instructions", "work slowly");
            create.configuration.compaction_trigger.state = .value;
            try create.configuration.compaction_trigger.value.set("20000");
            defer create.removeTemporaryContent(std.testing.io) catch unreachable;
            const session = (try storage.configure(&create, .{})).accepted.session;
            const before = (try store_core.readSessionForTesting(&storage, session.slice())).?;
            try std.testing.expect(before.compaction_instructions_id != null);
            try submitTestMessage(&storage, &tmp, "load-keeps-input", "load-keeps-key", session.slice(), "find shell");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const calls = [_]TestingCall{
                .{ .item_id = "find", .name = "find_tools", .encoded_call_id = "find", .decoded_call_id = "find", .encoded_arguments = "{\\\"words\\\":\\\"shell\\\"}", .decoded_arguments = "{\"words\":\"shell\"}" },
            };
            try settleCallsForTesting(&storage, &tmp, model, "load-keeps", &calls);
            const find = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            try std.testing.expect(find.tool == .find_tools);
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var words: @import("../../find_tools_words.zig").FindTools = .{ .count = 1 };
            words.words[0] = "shell";
            try storage.findTools(find.binding, arena.allocator(), &words, null, .{});
            const after = (try store_core.readSessionForTesting(&storage, session.slice())).?;
            try std.testing.expectEqual(before.revision + 1, after.revision);
            try std.testing.expect(before.instructions_id != null and before.compaction_trigger != null);
            try std.testing.expectEqualStrings(before.model.slice(), after.model.slice());
            inline for (.{ "instructions_id", "permission_mode", "output_schema_id", "compaction_trigger", "output_reservation", "reasoning_effort", "app_tool_set_id", "compaction_instructions_id", "metadata_id" }) |name| {
                try std.testing.expectEqual(@field(before, name), @field(after, name));
            }
        }
    }.run);
}

test "variable core and find_tools outcomes page across MySQL queue and packet boundaries" {
    const chunk: usize = @import("../schema.zig").content_chunk_bytes;
    const queue = @import("../pass_plan.zig").capacity(.write) * chunk;
    const packet = @import("../wire/mysql_connection.zig").batch_bytes / 2;
    for ([_]usize{ queue - 1, queue + 1, packet - 4096, packet + 1 }) |length| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try @import("../mysql_testing.zig").openLive(&storage, &tmp);
        defer storage.close() catch unreachable;
        var create = try completeConfiguration("wide-tools", "", "model-a");
        create.configuration.tools = try .of(&.{ "find_tools", "read_transcript", "start_agent" });
        const session = (try storage.configure(&create, .{})).accepted.session;
        try submitTestMessage(&storage, &tmp, "input", "key", session.slice(), "use tools");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        const calls = [_]TestingCall{
            .{ .item_id = "find", .name = "find_tools", .encoded_call_id = "find", .decoded_call_id = "find", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            .{ .item_id = "core", .name = "read_transcript", .encoded_call_id = "core", .decoded_call_id = "core", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            .{ .item_id = "start", .name = "start_agent", .encoded_call_id = "start", .decoded_call_id = "start", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        };
        try settleCallsForTesting(&storage, &tmp, model, "calls", &calls);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const text = try arena.allocator().alloc(u8, length);
        for (0..3) |index| {
            const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            @memset(text, @intCast('a' + index));
            switch (index) {
                0 => {
                    const words: @import("../../find_tools_words.zig").FindTools = .{ .count = 0, .report = text };
                    try storage.findTools(input.binding, arena.allocator(), &words, null, .{});
                },
                1 => try std.testing.expect(try storage.succeedCoreCall(input.binding, text, .{})),
                else => {
                    var spec = try testingAgentSpec(&.{}, "ask");
                    try std.testing.expect(try storage.startAgent(input.binding, session.slice(), text, true, &spec, null, .{}) == .started);
                },
            }
            try @import("content.zig").expectStoredBytes(&storage, text);
        }
    }
}
