const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const action_domain = @import("../domain/action.zig");
const configuration_domain = @import("../domain/configuration.zig");
const content_domain = @import("../domain/content.zig");
const store_testing = @import("../testing.zig");
const AttemptBinding = store_core.AttemptBinding;
const ActionExecutionInput = action_domain.ActionExecutionInput;
const ContentReader = content_domain.ContentReader;
const Faults = store_core.Faults;
const TestingPage = store_testing.TestingPage;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const completeMessage = store_testing.completeMessage;
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;
const skills_fixture_domain = @import("../domain/skills.zig");
const TestingCall = shared_fixtures.TestingCall;
const TestingConfiguring = shared_fixtures.TestingConfiguring;
const TestingScript = shared_fixtures.TestingScript;
const completeSessionStop = shared_fixtures.completeSessionStop;
const expectContent = shared_fixtures.expectContent;
const settleCallsForTesting = shared_fixtures.settleCallsForTesting;
const settleTwoActionsForTesting = shared_fixtures.settleTwoActionsForTesting;
const testingAgentSpec = shared_fixtures.testingAgentSpec;
const testingBytesContent = shared_fixtures.testingBytesContent;
const testingContentReference = shared_fixtures.testingContentReference;
const testingSessionReportWithProfile = shared_fixtures.testingSessionReportWithProfile;

const skills_fixture_initial: skills_fixture_domain.Initial = .{ .ready = .{
    .encoded = "{\"entries\":[{\"name\":\"child-catalog\",\"description\":\"Captured after the parent was created\",\"path\":\"/skills/child-catalog/SKILL.md\"}]}",
    .instruction = "Available skills: child-catalog at /skills/child-catalog/SKILL.md",
} };

test "skills start_agent posts a frozen request and imports six distinct contents atomically and retries after reopen" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |before_commit| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                var opened = true;
                defer if (opened) storage.close() catch unreachable;
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                var create = try completeConfiguration("skills-six-parent", "", workspace, "model-a");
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
                try std.testing.expectError(if (before_commit) error.InjectedCommitFailure else error.InjectedContentImportFailure, storage.startAgentWithInitialSkills(action.binding, parent.slice(), task, true, &spec, callback, &skills_fixture_initial, null, .{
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
                try std.testing.expect(try storage.startAgentWithInitialSkills(action.binding, parent.slice(), task, true, &spec, callback, &skills_fixture_initial, null, .{}) == .started);
                try std.testing.expectEqual(@as(usize, 1), capture.calls);
                try std.testing.expectEqual(baseline + 7, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
                var result_buffer: [64]u8 = undefined;
                const started = try std.fmt.bufPrint(&result_buffer, "Started {s}.", .{capture.child.slice()});
                for ([_][]const u8{ authored, schema, skills_fixture_initial.ready.encoded, skills_fixture_initial.ready.instruction.?, task, started }) |bytes| {
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM content WHERE digest=?1 AND byte_length=?2 AND private=0", .{ store_testing.Blob{ .bytes = &protocol.contentDigest(bytes) }, bytes.len }));
                }
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry e JOIN content text_content ON text_content.content_id=e.content_id JOIN content metadata ON metadata.content_id=e.catalog_content_id WHERE e.session_ref=?1 AND e.entry_kind=2 AND e.turn_id IS NULL AND e.source_revision IS NULL AND e.source_admission_id IS NULL AND e.source_operation_id IS NULL AND text_content.private=0 AND metadata.private=0", .{capture.child.slice()}));
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL", .{parent.slice()}));
                const child = (try store_core.readSessionForTesting(&storage, capture.child.slice())).?;
                try std.testing.expectEqualSlices(u8, &protocol.contentDigest(authored), &(try testingContentReference(&storage, child.instructions_id.?)).digest);
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                const state = try storage.readSkills(arena.allocator(), capture.child.slice());
                try std.testing.expectEqual(@as(usize, 1), state.catalog.entries.len);
                try std.testing.expectEqualStrings("/skills/child-catalog/SKILL.md", state.catalog.entries[0].path);
            }
        }
    }.run);
}

test "skills catalog provenance damage answers SessionDamaged without fencing, and a catalog or instruction a database team deleted reads as empty or unavailable" {
    try store_testing.forEachEngine(struct {
        const skills = @import("../../skills.zig");
        const Corruption = enum { detached, private_metadata, private_instruction, deleted_metadata, deleted_instruction };
        const Consumer = enum { skills, history, full_report, reload };

        fn scan(storage: *Store, binding: AttemptBinding) !void {
            var view: TestingPage = undefined;
            view.open(storage, binding);
            defer view.close();
            var position: u64 = 0;
            while (try view.nextEntry(position)) |entry| position = entry.position;
        }

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Corruption)) |corruption| for (std.enums.values(Consumer)) |consumer| damaged(case, corruption, consumer) catch |err| {
                std.debug.print("{s} catalog read by {s}\n", .{ @tagName(corruption), @tagName(consumer) });
                return err;
            };
        }

        fn damaged(case: *store_testing.Case, corruption: Corruption, consumer: Consumer) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("skills-certificate", "", workspace, "model-a");
            const session = (try storage.configureWithInitialSkills(&create, null, &skills_fixture_initial, .{})).accepted.session;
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
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            switch (corruption) {
                .detached => switch (consumer) {
                    .skills => {
                        try std.testing.expectEqual(@as(usize, 0), (try storage.readSkills(arena.allocator(), session.slice())).catalog.entries.len);
                        try std.testing.expect(!storage.isFenced());
                    },
                    .history => {
                        var after: [1024]u8 = undefined;
                        const rendered = try shared_fixtures.renderTestingRequest(&storage, binding, &after);
                        try std.testing.expect(std.mem.indexOf(u8, before, skills_fixture_initial.ready.instruction.?) != null);
                        try std.testing.expect(std.mem.indexOf(u8, rendered, skills_fixture_initial.ready.instruction.?) == null);
                        try std.testing.expect(!storage.isFenced());
                    },
                    .full_report, .reload => {},
                },
                .private_metadata, .private_instruction => {
                    switch (consumer) {
                        .skills => try std.testing.expectError(error.SessionDamaged, storage.readSkills(arena.allocator(), session.slice())),
                        .history => {
                            try std.testing.expectError(error.SessionDamaged, scan(&storage, binding));
                            try std.testing.expect(!storage.isFenced());
                        },
                        .full_report => {
                            try std.testing.expectError(error.SessionDamaged, testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full));
                            try std.testing.expect(!storage.isFenced());
                            try std.testing.expectError(error.SessionDamaged, storage.readSkills(arena.allocator(), session.slice()));
                        },
                        .reload => try std.testing.expect(try reload(&storage, &arena, session) == .session_damaged),
                    }
                    try std.testing.expect(!storage.isFenced());
                },
                .deleted_metadata, .deleted_instruction => {
                    const metadata_gone = corruption == .deleted_metadata;
                    switch (consumer) {
                        .skills => try std.testing.expectEqual(@as(usize, if (metadata_gone) 0 else 1), (try storage.readSkills(arena.allocator(), session.slice())).catalog.entries.len),
                        .history => {
                            const expected = if (metadata_gone) before else try std.mem.replaceOwned(u8, arena.allocator(), before, skills_fixture_initial.ready.instruction.?, "");
                            try std.testing.expect(metadata_gone or !std.mem.eql(u8, expected, before));
                            var after: [1024]u8 = undefined;
                            try std.testing.expectEqualStrings(expected, try shared_fixtures.renderTestingRequest(&storage, binding, &after));
                        },
                        .full_report => std.testing.allocator.free(try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full)),
                        .reload => {
                            try std.testing.expect(try reload(&storage, &arena, session) == .accepted);
                            try std.testing.expectEqual(@as(u64, if (metadata_gone) 2 else 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL", .{session.slice()}));
                            try std.testing.expectEqual(@as(usize, 1), (try storage.readSkills(arena.allocator(), session.slice())).catalog.entries.len);
                        },
                    }
                    try std.testing.expect(!storage.isFenced());
                },
            }
        }

        fn reload(storage: *Store, arena: *std.heap.ArenaAllocator, session: anytype) !configuration_domain.ConfigureReply {
            var command: wire_request.ConfigureCommand = .{ .session = session, .reload_skills = true };
            try command.key.set("skills-certificate-reload");
            const same: skills_fixture_domain.Capture = .{ .reload = .{ .catalog = try skills.decodeCatalog(arena.allocator(), skills_fixture_initial.ready.encoded) } };
            return storage.configureWithCapturedSkills(&command, null, null, &same, std.testing.allocator, .{});
        }
    }.run);
}

test "skills empty initial snapshot is valid and schema rejects mismatched catalog positions" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("skills-empty", "", workspace, "model-a");
            const empty: skills_fixture_domain.Initial = .{ .ready = .{ .encoded = "{\"entries\":[]}", .instruction = null } };
            const session = (try storage.configureWithInitialSkills(&create, null, &empty, .{})).accepted.session;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const state = try storage.readSkills(arena.allocator(), session.slice());
            try std.testing.expectEqual(@as(usize, 0), state.catalog.entries.len);
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL", .{session.slice()}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL", .{session.slice()}));
            var reload: wire_request.ConfigureCommand = .{ .session = session, .reload_skills = true };
            try reload.key.set("skills-empty-reload");
            const candidate: skills_fixture_domain.Capture = .{ .reload = .{ .catalog = .{ .entries = &.{.{ .name = "nonempty", .description = "now available", .path = "/skills/nonempty/SKILL.md" }} } } };
            try std.testing.expect(try storage.configureWithCapturedSkills(&reload, null, null, &candidate, std.testing.allocator, .{}) == .accepted);
            const constraint_error = if (case.engine == .mysql) error.MysqlFixtureFailed else error.StatementFailed;
            try std.testing.expectError(constraint_error, store_testing.exec(&storage, "UPDATE conversation_entry SET catalog_content_id=NULL WHERE session_ref=?1 AND catalog_content_id IS NOT NULL", .{session.slice()}));
            try std.testing.expect(!storage.isFenced());
            const reloaded = try storage.readSkills(arena.allocator(), session.slice());
            try std.testing.expectEqual(@as(usize, 1), reloaded.catalog.entries.len);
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
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var sessions: [2]protocol.Bounded(protocol.max_session_bytes) = undefined;
            for (&sessions, [_][]const u8{ "skills-shared-first", "skills-shared-second" }) |*session, key| {
                var create = try completeConfiguration(key, "", workspace, "model-a");
                session.* = (try storage.configureWithInitialSkills(&create, null, &skills_fixture_initial, .{})).accepted.session;
            }
            const catalog_sql = "SELECT catalog_content_id FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL ORDER BY session_position DESC LIMIT 1";
            const text_sql = "SELECT content_id FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL";
            try std.testing.expectEqual(try store_testing.queryU64(&storage, catalog_sql, .{sessions[0].slice()}), try store_testing.queryU64(&storage, catalog_sql, .{sessions[1].slice()}));
            try std.testing.expectEqual(try store_testing.queryU64(&storage, text_sql, .{sessions[0].slice()}), try store_testing.queryU64(&storage, text_sql, .{sessions[1].slice()}));
            for (sessions) |session| try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT entry_ordinal FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL", .{session.slice()}));
        }
    }.run);
}

test "skills a Message's refusal diagnostic that fails to import saves nothing" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("skills-diagnostic-session", "", workspace, "model-a");
            const session = (try storage.configure(&create, .{})).accepted.session;
            const text = "/missing please";
            const file = try tmp.dir.createFile(std.testing.io, "skills-diagnostic-text", .{ .read = true });
            try file.writeStreamingAll(std.testing.io, text);
            try file.sync(std.testing.io);
            var message = try completeMessage("skills-diagnostic-message", session.slice(), file, text);
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            const diagnostic = "Skill missing is not in this Session's saved catalog; nothing was sent.";
            const captured: skills_fixture_domain.MessageCapture = .{ .failed = .{ .skill = .{ .code = .skill_file_unavailable, .bytes = diagnostic } } };
            try std.testing.expect(storage.submitMessageCapturedSkills(&message, null, null, &captured, .{ .content_import = true }) == .infrastructure_failure);
            try std.testing.expect(storage.isFenced());
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            try std.testing.expect((try store_testing.observeCommandForTesting(&storage, "skills-diagnostic-message")).status == .absent);
            const rejected = storage.submitMessageCapturedSkills(&message, null, null, &captured, .{});
            try std.testing.expect(rejected == .rejected and !rejected.rejected.replayed);
            try std.testing.expectEqual(protocol.MessageRejection.skill_file_unavailable, rejected.rejected.code);
            try std.testing.expectEqual(@as(u64, diagnostic.len), try store_testing.queryU64(&storage, "SELECT content.byte_length FROM command JOIN content ON content.content_id=command.secondary_content_id WHERE command_key=?1", .{"skills-diagnostic-message"}));
        }
    }.run);
}

test "skills a creating Message saves the skills its text bound with its admission" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const settings = try completeConfiguration("skills-creating", "", workspace, "model-a");
            var message: wire_request.MessageCommand = .{ .configuration = settings.configuration };
            try message.key.set("skills-creating");
            message.text = try testingBytesContent(&tmp, "skills-creating-text", "use /demo");
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            const capture: skills_fixture_domain.MessageCapture = .{ .bound = .{ .skills = &.{.{ .name = "demo", .bytes = "demo body" }} } };
            const reply = storage.submitMessageCapturedSkills(&message, null, null, &capture, .{});
            try std.testing.expect(reply == .accepted);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM context_capture k JOIN content c ON c.content_id=k.content_id WHERE k.admission_id=?1 AND k.name='demo' AND c.digest=?2", .{ reply.accepted.admission_id, store_testing.Blob{ .bytes = &protocol.contentDigest("demo body") } }));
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

test "skills reload out of memory in configure or the skill tool rolls back without fencing" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const skills = @import("../../skills.zig");
            const entries = try arena.allocator().alloc(skills.Entry, 66);
            for (entries, 0..) |*entry, index| entry.* = .{
                .name = try std.fmt.allocPrint(arena.allocator(), "skill-{d:0>3}", .{index}),
                .description = "reload pressure",
                .path = try std.fmt.allocPrint(arena.allocator(), "/skills/skill-{d:0>3}/SKILL.md", .{index}),
            };
            const saved: skills.Catalog = .{ .entries = entries[0..64] };
            const initial: skills_fixture_domain.Initial = .{ .ready = .{
                .encoded = try skills.encodeCatalog(arena.allocator(), saved),
                .instruction = try skills.initialInstruction(arena.allocator(), saved),
            } };
            var path: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try completeConfiguration("reload-oom", "", try canonicalCwd(std.testing.io, &path), "model-a");
            create.configuration.tools = try .of(&.{"skill"});
            const session = (try storage.configureWithInitialSkills(&create, null, &initial, .{})).accepted.session;

            var reload: wire_request.ConfigureCommand = .{ .session = session, .reload_skills = true };
            try reload.key.set("reload-oom-configure");
            const configured: skills_fixture_domain.Capture = .{ .reload = .{ .catalog = .{ .entries = entries[0..65] } } };
            var fail_index: usize = 0;
            while (true) : (fail_index += 1) {
                var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = fail_index });
                const reply = storage.configureWithCapturedSkills(&reload, null, null, &configured, failing.allocator(), .{});
                try std.testing.expect(!storage.isFenced());
                if (!failing.has_induced_failure) {
                    try std.testing.expectEqual(protocol.SkillsReloadStatus.reloaded, (try reply).accepted.skills.?);
                    break;
                }
                try std.testing.expectError(error.OutOfMemory, reply);
                try std.testing.expect(!try storage.commandExists("reload-oom-configure"));
            }
            try std.testing.expect(fail_index > 1);
            try std.testing.expectEqual(@as(usize, 65), (try storage.readSkills(arena.allocator(), session.slice())).catalog.entries.len);

            try submitTestMessage(&storage, &tmp, "reload-oom-input", "reload-oom-message", session.slice(), "reload skills");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const calls = [_]TestingCall{.{ .item_id = "reload-item", .name = "skill", .encoded_call_id = "reload-call", .decoded_call_id = "reload-call", .encoded_arguments = "{\\\"operation\\\":\\\"reload\\\"}", .decoded_arguments = "{\"operation\":\"reload\"}" }};
            try settleCallsForTesting(&storage, &tmp, model, "reload-oom-calls", &calls);
            const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            const tool: skills_fixture_domain.Capture = .{ .reload = .{ .catalog = .{ .entries = entries } } };
            fail_index = 0;
            while (true) : (fail_index += 1) {
                var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = fail_index });
                var memory: std.heap.ArenaAllocator = .init(failing.allocator());
                defer memory.deinit();
                const settled = storage.settleSkillTool(input.binding, memory.allocator(), &tool, .{});
                try std.testing.expect(!storage.isFenced());
                if (!failing.has_induced_failure) {
                    try settled;
                    break;
                }
                try std.testing.expectError(error.OutOfMemory, settled);
                try std.testing.expectEqual(@as(usize, 65), (try storage.readSkills(arena.allocator(), session.slice())).catalog.entries.len);
            }
            try std.testing.expect(fail_index > 1);
            try std.testing.expectEqual(@as(usize, 66), (try storage.readSkills(arena.allocator(), session.slice())).catalog.entries.len);
        }
    }.run);
}

test "inline skills a peer Session's Message may list the recipient's skills" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const sender = try configureTestSession(&storage, "skills-peer-accept-sender");
            const receiver = try configureTestSession(&storage, "skills-peer-accept-receiver");
            var update: wire_request.ConfigureCommand = .{ .session = sender };
            try update.key.set("skills-peer-accept-bypass");
            update.configuration.tools = try .of(&.{ "bash", "message_agent" });
            update.configuration.permission_mode.state = .value;
            try update.configuration.permission_mode.value.set("bypass");
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            const authored = "check the flaky tests";
            const action = try shared_fixtures.proposeMessageAgent(&storage, &tmp, sender.slice(), receiver.slice(), authored);
            const body = "Skill file: \"/receiver/skills/demo/SKILL.md\"\n\nreceiver body";
            const capture: skills_fixture_domain.MessageCapture = .{ .bound = .{ .skills = &.{.{ .name = "demo", .bytes = body }} } };
            var activity_request: protocol.ActivityPage = .{ .session = receiver };
            activity_request.position = (try store_core.activityPageForTesting(&storage, activity_request)).end;
            try std.testing.expect(try store_testing.sendMessage(&storage, action, receiver.slice(), &capture));
            const page = try store_core.activityPageForTesting(&storage, activity_request);
            try std.testing.expectEqual(@as(usize, 1), page.count);
            const received = switch (page.items[0].value) {
                .admission, .received => |message| message,
                else => return error.TestUnexpectedResult,
            };
            try std.testing.expectEqualStrings(sender.slice(), received.origin.peer.session.slice());
            try std.testing.expectEqualSlices(u8, &protocol.contentDigest(authored), &received.content.value.text.digest);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM context_capture k JOIN admission m ON m.admission_id=k.admission_id JOIN content c ON c.content_id=k.content_id WHERE m.sender_session_ref=?2 AND k.position=1 AND k.name='demo' AND c.digest=?1", .{ store_testing.Blob{ .bytes = &protocol.contentDigest(body) }, sender.slice() }));
        }
    }.run);
}

test "skills reload settles catalog and result atomically across faults retry replay and no-op" {
    try store_testing.forEachEngine(struct {
        fn expectResult(storage: *Store, key: []const u8, expected: []const u8) !void {
            const reference = try storage.commandResult(key);
            try std.testing.expectEqual(@as(u64, expected.len), reference.length);
            try std.testing.expectEqualSlices(u8, &protocol.contentDigest(expected), &reference.digest);
            var reader: ContentReader = undefined;
            reader.open(try storage.openContent(storage.bind(), reference));
            defer reader.close();
            var bytes: [128]u8 = undefined;
            try std.testing.expectEqual(expected.len, try reader.read(0, bytes[0..expected.len]));
            try std.testing.expectEqualStrings(expected, bytes[0..expected.len]);
        }

        fn expectCatalog(storage: *Store, allocator: std.mem.Allocator, session: []const u8, encoded: []const u8) !void {
            const state = try storage.readSkills(allocator, session);
            const actual = try @import("../../skills.zig").encodeCatalog(allocator, state.catalog);
            try std.testing.expectEqualStrings(encoded, actual);
        }

        fn run(case: *store_testing.Case) !void {
            const skills = @import("../../skills.zig");
            for ([_]bool{ false, true }) |before_commit| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                var opened = true;
                defer if (opened) storage.close() catch unreachable;
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                var create = try completeConfiguration("skills-reload-atomic-create", "", workspace, "model-a");
                const authored = "Authored baseline instructions must survive every catalog reload";
                create.configuration.instructions = .{ .state = .value, .borrowed = authored.ptr, .length = authored.len, .digest = protocol.contentDigest(authored) };
                const session = (try storage.configureWithInitialSkills(&create, null, &skills_fixture_initial, .{})).accepted.session;
                const baseline = (try store_core.readSessionForTesting(&storage, session.slice())).?;
                try std.testing.expectEqual(@as(u64, 1), baseline.revision);
                const original_content = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
                const original_commands = try store_testing.queryU64(&storage, "SELECT count(*) FROM command", .{});
                const original_snapshot = try store_testing.queryU64(&storage, "SELECT session_position FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL", .{session.slice()});
                var command: wire_request.ConfigureCommand = .{ .session = session, .reload_skills = true };
                try command.key.set("skills-reload-atomic");
                const candidate: skills_fixture_domain.Capture = .{ .reload = .{ .catalog = .{ .entries = &.{.{
                    .name = "reloaded-only",
                    .description = "A distinct catalog captured for this reload",
                    .path = "/skills/reloaded-only/SKILL.md",
                }} } } };
                const encoded = try skills.encodeCatalog(arena.allocator(), candidate.reload.catalog);
                const old_catalog = try skills.decodeCatalog(arena.allocator(), skills_fixture_initial.ready.encoded);
                const delta = try skills.diff(arena.allocator(), old_catalog, candidate.reload.catalog);
                const delta_text = try skills.deltaInstruction(arena.allocator(), delta);
                const refused = try storage.configureWithCapturedSkills(&command, null, null, &candidate, std.testing.allocator, .{
                    .content_import = !before_commit,
                    .before_commit = before_commit,
                });
                try std.testing.expect(refused == .infrastructure_failure);
                try std.testing.expect(storage.isFenced());
                try storage.close();
                opened = false;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                opened = true;
                try std.testing.expectEqual(original_content, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
                try std.testing.expectEqual(original_commands, try store_testing.queryU64(&storage, "SELECT count(*) FROM command", .{}));
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key=?1", .{command.key.slice()}));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry e WHERE e.session_ref=?1 AND e.catalog_content_id IS NOT NULL AND e.session_position=(SELECT max(n.session_position) FROM conversation_entry n WHERE n.session_ref=?1 AND n.catalog_content_id IS NOT NULL)", .{session.slice()}));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL", .{session.slice()}));
                try std.testing.expectEqual(baseline.next_position, (try store_core.readSessionForTesting(&storage, session.slice())).?.next_position);
                try std.testing.expectError(error.ResultNotFound, storage.commandResult(command.key.slice()));
                try expectCatalog(&storage, arena.allocator(), session.slice(), skills_fixture_initial.ready.encoded);
                const accepted = try storage.configureWithCapturedSkills(&command, null, null, &candidate, std.testing.allocator, .{});
                try std.testing.expect(accepted == .accepted and !accepted.accepted.replayed and !accepted.accepted.created);
                try std.testing.expectEqual(@as(u64, 1), accepted.accepted.revision);
                try std.testing.expectEqual(protocol.SkillsReloadStatus.reloaded, accepted.accepted.skills.?);
                try std.testing.expectEqual(original_content + 3, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
                try std.testing.expectEqual(original_commands + 1, try store_testing.queryU64(&storage, "SELECT count(*) FROM command", .{}));
                try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL", .{session.slice()}));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry e JOIN content c ON c.content_id=e.catalog_content_id WHERE e.session_ref=?1 AND e.session_position=?2 AND c.digest=?3 AND c.private=0", .{ session.slice(), baseline.next_position, store_testing.Blob{ .bytes = &protocol.contentDigest(encoded) } }));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry e JOIN content c ON c.content_id=e.content_id WHERE e.session_ref=?1 AND e.session_position=?2 AND e.catalog_content_id IS NOT NULL AND e.entry_kind=2 AND e.turn_id IS NULL AND c.digest=?3 AND c.private=0", .{ session.slice(), baseline.next_position, store_testing.Blob{ .bytes = &protocol.contentDigest(delta_text) } }));
                try expectCatalog(&storage, arena.allocator(), session.slice(), encoded);
                try expectResult(&storage, command.key.slice(), "Skills catalog reloaded.");
                const other_captures = [_]skills_fixture_domain.Capture{
                    .{ .reload = .{ .catalog = .{ .entries = &.{} } } },
                    .{ .failed = .{ .code = .skills_unavailable, .bytes = "A later scan failed, but cannot replace the saved acknowledgment" } },
                };
                for (&other_captures) |*captured| {
                    const replay = try storage.configureWithCapturedSkills(&command, null, null, captured, std.testing.allocator, .{});
                    try std.testing.expect(replay == .accepted and replay.accepted.replayed);
                    try std.testing.expectEqual(protocol.SkillsReloadStatus.reloaded, replay.accepted.skills.?);
                    try std.testing.expectEqual(@as(u64, 1), replay.accepted.revision);
                    try expectResult(&storage, command.key.slice(), "Skills catalog reloaded.");
                    try expectCatalog(&storage, arena.allocator(), session.slice(), encoded);
                    try std.testing.expectEqual(original_content + 3, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
                    try std.testing.expectEqual(original_commands + 1, try store_testing.queryU64(&storage, "SELECT count(*) FROM command", .{}));
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry e WHERE e.session_ref=?1 AND e.catalog_content_id IS NOT NULL AND e.session_position=(SELECT max(n.session_position) FROM conversation_entry n WHERE n.session_ref=?1 AND n.catalog_content_id IS NOT NULL)", .{session.slice()}));
                    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL", .{session.slice()}));
                }
                var unchanged = command;
                try unchanged.key.set("skills-reload-atomic-unchanged");
                const noop = try storage.configureWithCapturedSkills(&unchanged, null, null, &candidate, std.testing.allocator, .{});
                try std.testing.expect(noop == .accepted and !noop.accepted.replayed);
                try std.testing.expectEqual(protocol.SkillsReloadStatus.unchanged, noop.accepted.skills.?);
                try expectResult(&storage, unchanged.key.slice(), "Skills are unchanged.");
                try std.testing.expectEqual(original_content + 4, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry e WHERE e.session_ref=?1 AND e.catalog_content_id IS NOT NULL AND e.session_position=(SELECT max(n.session_position) FROM conversation_entry n WHERE n.session_ref=?1 AND n.catalog_content_id IS NOT NULL)", .{session.slice()}));
                try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE session_ref=?1 AND catalog_content_id IS NOT NULL", .{session.slice()}));
                const after = (try store_core.readSessionForTesting(&storage, session.slice())).?;
                try std.testing.expectEqual(@as(u64, 1), after.revision);
                try std.testing.expectEqual(baseline.instructions_id, after.instructions_id);
                try std.testing.expectEqual(baseline.next_position + 1, after.next_position);
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1", .{session.slice()}));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry e JOIN content c ON c.content_id=e.catalog_content_id WHERE e.session_ref=?1 AND e.session_position=?2 AND c.digest=?3 AND c.private=0", .{ session.slice(), original_snapshot, store_testing.Blob{ .bytes = &protocol.contentDigest(skills_fixture_initial.ready.encoded) } }));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry e JOIN content c ON c.content_id=e.content_id WHERE e.session_ref=?1 AND e.session_position=?2 AND e.catalog_content_id IS NOT NULL AND c.digest=?3 AND c.private=0", .{ session.slice(), original_snapshot, store_testing.Blob{ .bytes = &protocol.contentDigest(skills_fixture_initial.ready.instruction.?) } }));
            }
        }
    }.run);
}

test "skills preserve archive intent until a fresh invocation is admitted" {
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
            var command: wire_request.MessageCommand = .{ .session = session, .text = .{ .state = .value, .digest = protocol.contentDigest("") } };
            try command.key.set("skills-archive-refused");
            const failed: skills_fixture_domain.MessageCapture = .{ .failed = .{ .skill = .{ .code = .skill_file_unavailable, .bytes = "The advertised name was not found" } } };
            const refused = storage.submitMessageCapturedSkills(&command, null, null, &failed, .{});
            try std.testing.expect(refused == .rejected and refused.rejected.code == .skill_file_unavailable);
            try std.testing.expectEqual(protocol.SessionArchiveState.archived, (try storage.inspectSessionForTesting(session.slice())).archive_state);
            var reload: wire_request.ConfigureCommand = .{ .session = session, .reload_skills = true };
            try reload.key.set("skills-archive-reload");
            const empty: skills_fixture_domain.Capture = .{ .reload = .{ .catalog = .{ .entries = &.{} } } };
            try std.testing.expect(try storage.configureWithCapturedSkills(&reload, null, null, &empty, std.testing.allocator, .{}) == .accepted);
            try std.testing.expectEqual(protocol.SessionArchiveState.archived, (try storage.inspectSessionForTesting(session.slice())).archive_state);
            try command.key.set("skills-archive-admitted");
            const invocation: skills_fixture_domain.MessageCapture = .{ .bound = .{ .skills = &.{.{ .name = "demo", .bytes = "Skill file: \"/skills/demo/SKILL.md\"\n\nComplete ordinary skill input" }} } };
            const accepted = storage.submitMessageCapturedSkills(&command, null, null, &invocation, .{});
            try std.testing.expect(accepted == .accepted and !accepted.accepted.replayed);
            try std.testing.expectEqual(protocol.SessionArchiveState.active, (try storage.inspectSessionForTesting(session.slice())).archive_state);
            try archive.key.set("skills-archive-again");
            try std.testing.expect(storage.archiveSession(&archive, .{}) == .accepted);
            try std.testing.expectEqual(protocol.SessionArchiveState.archived, (try storage.inspectSessionForTesting(session.slice())).archive_state);
            const replay = storage.submitMessageCapturedSkills(&command, null, null, &failed, .{});
            try std.testing.expect(replay == .accepted and replay.accepted.replayed);
            try std.testing.expectEqual(protocol.SessionArchiveState.archived, (try storage.inspectSessionForTesting(session.slice())).archive_state);
        }
    }.run);
}

test "skills native reload validates targets after replay without changing ordinary precedence" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            var opened = true;
            defer if (opened) storage.close() catch unreachable;
            const session = try store_testing.configureTestSession(&storage, "reload-target-create");
            const candidate: skills_fixture_domain.Capture = .{ .reload = .{ .catalog = .{ .entries = &.{} } } };
            const targets = [_][]const u8{ "bad", "abcdefg", "ABCDEF", "iiiiii", "ab/cde", "ab\x00cde", "éabcd", "absent", "" };
            for (targets, 0..) |target, index| {
                var key: [64]u8 = undefined;
                var command: wire_request.ConfigureCommand = .{ .reload_skills = true };
                try command.key.set(try std.fmt.bufPrint(&key, "reload-target-{d}", .{index}));
                try command.session.set(target);
                const expected: protocol.ConfigurationRejection = if (index < targets.len - 2) .invalid_session_reference else .unknown_session;
                const answer = try storage.configureWithCapturedSkills(&command, null, null, &candidate, std.testing.allocator, .{});
                try std.testing.expect(answer == .rejected);
                try std.testing.expectEqual(expected, answer.rejected.code);
                try std.testing.expect(!answer.rejected.replayed);
                try storage.close();
                opened = false;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                opened = true;
                const replay = try storage.configureWithCapturedSkills(&command, null, null, null, std.testing.allocator, .{});
                try std.testing.expect(replay == .rejected and replay.rejected.replayed);
                try std.testing.expectEqual(expected, replay.rejected.code);
                command.reload_skills = false;
                try std.testing.expect(try storage.configure(&command, .{}) == .conflict);
            }
            var existing: wire_request.ConfigureCommand = .{ .session = session, .reload_skills = true };
            try existing.key.set("reload-target-existing");
            const accepted = try storage.configureWithCapturedSkills(&existing, null, null, &candidate, std.testing.allocator, .{});
            try std.testing.expect(accepted == .accepted);
            try std.testing.expectEqual(@as(u64, 1), accepted.accepted.revision);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision", .{}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission", .{}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry", .{}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(DISTINCT session_ref) FROM conversation_entry WHERE catalog_content_id IS NOT NULL", .{}));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a skills reload is refused when it carries settings or has no catalog, and saves a failed capture's diagnostic" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try store_testing.configureTestSession(&storage, "reload-failed-create");
            var command: wire_request.ConfigureCommand = .{ .session = session, .reload_skills = true };
            try command.key.set("reload-failed");
            const diagnostic = "Rui could not reload skills: the scan failed. The previous catalog is unchanged.";
            const failed: skills_fixture_domain.Capture = .{ .failed = .{ .code = .skills_unavailable, .bytes = diagnostic } };
            const refused = try storage.configureWithCapturedSkills(&command, null, null, &failed, std.testing.allocator, .{});
            try std.testing.expect(refused == .rejected and !refused.rejected.replayed);
            try std.testing.expectEqual(protocol.ConfigurationRejection.skills_unavailable, refused.rejected.code);
            const diagnostic_id = try store_testing.queryU64(&storage, "SELECT primary_content_id FROM command WHERE command_key=?1 AND accepted=0 AND code='skills_unavailable'", .{command.key.slice()});
            var reader: ContentReader = undefined;
            reader.open(try storage.openContent(storage.bind(), try testingContentReference(&storage, diagnostic_id)));
            defer reader.close();
            var bytes: [diagnostic.len]u8 = undefined;
            try std.testing.expectEqual(bytes.len, try reader.read(0, &bytes));
            try std.testing.expectEqualStrings(diagnostic, &bytes);
            const replay = try storage.configureWithCapturedSkills(&command, null, null, null, std.testing.allocator, .{});
            try std.testing.expect(replay == .rejected and replay.rejected.replayed);
            try std.testing.expectEqual(protocol.ConfigurationRejection.skills_unavailable, replay.rejected.code);
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(DISTINCT session_ref) FROM conversation_entry WHERE catalog_content_id IS NOT NULL", .{}));
            const empty: skills_fixture_domain.Capture = .{ .reload = .{ .catalog = .{ .entries = &.{} } } };
            for (0..2) |index| {
                var mixed: wire_request.ConfigureCommand = .{ .session = session, .reload_skills = true };
                try mixed.key.set(if (index == 0) "reload-with-label" else "reload-requiring-model");
                if (index == 0) {
                    mixed.configuration.label.state = .value;
                    try mixed.configuration.label.value.set("renamed");
                } else mixed.require_model = true;
                const answer = try storage.configureWithCapturedSkills(&mixed, null, null, &empty, std.testing.allocator, .{});
                try std.testing.expect(answer == .rejected and !answer.rejected.replayed);
                try std.testing.expectEqual(protocol.ConfigurationRejection.settings_on_reload, answer.rejected.code);
            }
            const invocation: skills_fixture_domain.Capture = .{ .invocation = "a model tool's capture" };
            for ([_]?*const skills_fixture_domain.Capture{ null, &invocation }, 0..) |captured, index| {
                var uncaptured: wire_request.ConfigureCommand = .{ .session = session, .reload_skills = true };
                try uncaptured.key.set(if (index == 0) "reload-uncaptured" else "reload-invocation");
                const answer = try storage.configureWithCapturedSkills(&uncaptured, null, null, captured, std.testing.allocator, .{});
                try std.testing.expect(answer == .rejected and !answer.rejected.replayed);
                try std.testing.expectEqual(protocol.ConfigurationRejection.skills_unavailable, answer.rejected.code);
            }
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(DISTINCT session_ref) FROM conversation_entry WHERE catalog_content_id IS NOT NULL", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision", .{}));
        }
    }.run);
}

test "skills saved catalog read retains only decoded result metadata" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("catalog-read-retention", "", workspace, "model-a");
            const session = (try storage.configureWithInitialSkills(&create, null, &skills_fixture_initial, .{})).accepted.session;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var requested = std.testing.FailingAllocator.init(arena.allocator(), .{});
            const result = try storage.readSkills(requested.allocator(), session.slice());
            try std.testing.expectEqual(@as(usize, 1), result.catalog.entries.len);
            const entry = result.catalog.entries[0];
            const owned_bytes = @sizeOf(Store.SkillsState) + @sizeOf(protocol.Bounded(protocol.max_workspace_bytes)) +
                @sizeOf(@import("../../skills.zig").Entry) + entry.name.len + entry.description.len + entry.path.len;
            try std.testing.expectEqual(owned_bytes, requested.allocated_bytes);
        }
    }.run);
}

test "inline skills keep the typed text once and project each bound skill as its own entry after it" {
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
            const capture: skills_fixture_domain.MessageCapture = .{ .bound = .{ .skills = &.{
                .{ .name = "other", .bytes = body }, .{ .name = "demo", .bytes = body }, .{ .name = "s3", .bytes = "three" }, .{ .name = "s4", .bytes = "four" },
                .{ .name = "s5", .bytes = "five" },  .{ .name = "s6", .bytes = "six" },  .{ .name = "s7", .bytes = "seven" }, .{ .name = "s8", .bytes = "eight" },
            } } };
            const reply = storage.submitMessageCapturedSkills(&command, null, null, &capture, .{});
            try std.testing.expect(reply == .accepted);
            try std.testing.expectEqualSlices(u8, &protocol.contentDigest(typed), &reply.accepted.content.text.digest);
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

test "inline skills initial failure preserves all ordinary configuration refusals before creation writes" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Case = struct { field: []const u8, value: []const u8, code: protocol.MessageRejection };
            const cases = [_]Case{
                .{ .field = "model", .value = "", .code = .invalid_model },
                .{ .field = "tool", .value = "not-a-tool", .code = .unknown_tool },
                .{ .field = "workspace", .value = "/rui-no-such-inline-workspace", .code = .invalid_workspace },
                .{ .field = "label", .value = "bad\nlabel", .code = .invalid_label },
            };
            for (cases) |test_case| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                var configure = try completeConfiguration("inline-invalid-config", "", workspace, "model-a");
                const configuration = &configure.configuration;
                if (std.mem.eql(u8, test_case.field, "model")) try configuration.model.value.set(test_case.value);
                if (std.mem.eql(u8, test_case.field, "tool")) configuration.tools = try .of(&.{test_case.value});
                if (std.mem.eql(u8, test_case.field, "workspace")) try configuration.workspace.value.set(test_case.value);
                if (std.mem.eql(u8, test_case.field, "label")) {
                    configuration.label.state = .value;
                    try configuration.label.value.set(test_case.value);
                }
                var command: wire_request.MessageCommand = .{ .key = configure.key, .configuration = configuration.*, .text = .{ .state = .value, .borrowed = "authored".ptr, .length = 8, .digest = protocol.contentDigest("authored") } };
                const failed: skills_fixture_domain.MessageCapture = .{ .failed = .{ .skill = .{ .code = .skill_file_unavailable, .bytes = "missing skill" } } };
                const baseline = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
                const reply = storage.submitMessageCapturedSkills(&command, null, &skills_fixture_initial, &failed, .{});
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

test "inline skills configuration validation borrows one Store-owned plan through content imports" {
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
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                var update = try completeConfiguration("borrowed-plan-update", session.slice(), try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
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

test "find_tools and the skill tool can settle until the child receives its parent’s Stop" {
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
            var path: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try completeConfiguration("stop-calls", "", try canonicalCwd(std.testing.io, &path), "model-a");
            create.configuration.tools = try .of(&.{ "bash", "find_tools", "skill" });
            create.configuration.loaded_tools = try .of(&.{ "find_tools", "skill" });
            const session = (try storage.configure(&create, .{})).accepted.session;
            const root = try configureTestSession(&storage, "stop-calls-root");
            try store_testing.attach(&storage, root.slice(), session.slice());
            try submitTestMessage(&storage, &tmp, "stop-calls-input", "stop-calls-key", session.slice(), "find and invoke");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const calls = [_]TestingCall{
                .{ .item_id = "find", .name = "find_tools", .encoded_call_id = "find", .decoded_call_id = "find", .encoded_arguments = "{\\\"words\\\":\\\"bash\\\"}", .decoded_arguments = "{\"words\":\"bash\"}" },
                .{ .item_id = "invoke", .name = "skill", .encoded_call_id = "invoke", .decoded_call_id = "invoke", .encoded_arguments = "{\\\"operation\\\":\\\"reload\\\"}", .decoded_arguments = "{\"operation\":\"reload\"}" },
            };
            try settleCallsForTesting(&storage, &tmp, model, "stop-calls", &calls);
            const find = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            try std.testing.expect(find.tool == .find_tools);
            var skill = find.binding;
            skill.action_id = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1 AND action_id<>?2", .{ find.binding.parent_operation_id, find.binding.action_id });
            var stop = try completeSessionStop("stop-calls-root-stop", root.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE kind='stop' AND delivered IS NULL AND target_ref=?1", .{session.slice()}));
            const open_sql = "SELECT count(*) FROM action_operation WHERE parent_operation_id=?1 AND resolution_code IS NULL";
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, open_sql, .{model.operation_id}));
            const revisions = try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1", .{session.slice()});

            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var words: @import("../../find_tools_words.zig").FindTools = .{ .count = 1 };
            words.words[0] = "bash";
            const invocation: skills_fixture_domain.Capture = .{ .invocation = "a skill's body" };
            switch (timing) {
                .before_receipt => {
                    try storage.findTools(find.binding, arena.allocator(), &words, null, .{});
                    try storage.settleSkillTool(skill, arena.allocator(), &invocation, .{});
                    try store_testing.drainPeerMail(&storage);
                },
                .after_receipt => {
                    try store_testing.drainPeerMail(&storage);
                    try std.testing.expectError(error.StaleActionAttemptBinding, storage.findTools(find.binding, arena.allocator(), &words, null, .{}));
                    try std.testing.expectError(error.StaleActionAttemptBinding, storage.settleSkillTool(skill, arena.allocator(), &invocation, .{}));
                },
            }
            const outcome: []const u8 = if (timing == .before_receipt) "succeeded" else "cancelled";
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE parent_operation_id=?1 AND resolution_code=?2", .{ model.operation_id, outcome }));
            const loads: u64 = @intFromBool(timing == .before_receipt);
            try std.testing.expectEqual(revisions + loads, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1", .{session.slice()}));
            const key = try std.fmt.allocPrint(arena.allocator(), "rui.core/find_tools/{d}", .{find.binding.action_id});
            try std.testing.expectEqual(loads, try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key=?1", .{key}));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "the skill tool resolves an invocation or a failed capture with its text, and a fault saves nothing" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            var opened = true;
            defer if (opened) storage.close() catch unreachable;
            var path: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try completeConfiguration("skill-tool", "", try canonicalCwd(std.testing.io, &path), "model-a");
            create.configuration.tools = try .of(&.{"skill"});
            const session = (try storage.configure(&create, .{})).accepted.session;
            try submitTestMessage(&storage, &tmp, "skill-tool-input", "skill-tool-key", session.slice(), "invoke");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var calls: [2]TestingCall = undefined;
            for (&calls, [_][]const u8{ "invoke", "fail" }) |*call, name| call.* = .{ .item_id = name, .name = "skill", .encoded_call_id = name, .decoded_call_id = name, .encoded_arguments = "{\\\"operation\\\":\\\"reload\\\"}", .decoded_arguments = "{\"operation\":\"reload\"}" };
            try settleCallsForTesting(&storage, &tmp, model, "skill-tool-calls", &calls);
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const invocation: skills_fixture_domain.Capture = .{ .invocation = "the skill's own text" };
            const failed: skills_fixture_domain.Capture = .{ .failed = .{ .code = .skill_file_unavailable, .bytes = "Rui could not read the skill's file." } };
            const Expected = struct { captured: *const skills_fixture_domain.Capture, code: []const u8, text: []const u8 };
            for ([_]Expected{
                .{ .captured = &invocation, .code = "succeeded", .text = "the skill's own text" },
                .{ .captured = &failed, .code = "failed", .text = "Rui could not read the skill's file." },
            }) |expected| {
                const pending = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                for ([_]struct { Faults, anyerror }{
                    .{ .{ .content_import = true }, error.InjectedContentImportFailure },
                    .{ .{ .before_commit = true }, error.InjectedCommitFailure },
                }) |fault| {
                    try std.testing.expectError(fault[1], storage.settleSkillTool(pending.binding, arena.allocator(), expected.captured, fault[0]));
                    try storage.close();
                    opened = false;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    opened = true;
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NULL", .{pending.binding.action_id}));
                }
                try storage.settleSkillTool(pending.binding, arena.allocator(), expected.captured, .{});
                const result_id = try store_testing.queryU64(&storage, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1 AND resolution_code=?2", .{ pending.binding.action_id, expected.code });
                try expectContent(&storage, try testingContentReference(&storage, result_id), expected.text);
            }
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "SH-59 compound skills submission commits and rolls back with its callback" {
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
            const spool = try tmp.dir.createFile(std.testing.io, "compound-skills-spool", .{ .read = true });
            const index = try tmp.dir.createFile(std.testing.io, "compound-skills-index", .{ .read = true });
            try tmp.dir.deleteFile(std.testing.io, "compound-skills-spool");
            try tmp.dir.deleteFile(std.testing.io, "compound-skills-index");
            capture.init(std.testing.io, spool, index, .{ .used = &used, .limit = 10000 });
            defer capture.close();
            for ([_][]const u8{ "first", "second" }) |bytes| {
                try capture.begin(.text, bytes.len);
                var available = bytes.len;
                _ = try capture.append(bytes, &available, false);
                try capture.end();
            }
            const loan = try capture.seal();
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const config = try completeConfiguration("compound-skills", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            var command: wire_request.MessageCommand = .{ .key = config.key, .configuration = config.configuration };
            const captured: skills_fixture_domain.MessageCapture = .{ .bound = .{ .skills = &.{.{ .name = "demo", .bytes = "captured skill body" }} } };
            var commits: shared_fixtures.TestingCommits = .{};
            const baseline = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
            const failed = try storage.submitMessagePartsCapturedSkills(&command, loan, commits.callback(), &skills_fixture_initial, &captured, .{ .before_commit = true });
            try std.testing.expect(failed == .infrastructure_failure);
            try std.testing.expectEqual(@as(usize, 0), commits.count);
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try std.testing.expectEqual(baseline, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM context_capture WHERE kind='skill'", .{}));
            const accepted = try storage.submitMessagePartsCapturedSkills(&command, loan, commits.callback(), &skills_fixture_initial, &captured, .{});
            try std.testing.expect(accepted == .accepted and !accepted.accepted.replayed);
            try std.testing.expectEqual(@as(usize, 1), commits.count);
            try std.testing.expectEqual(accepted.accepted.admission_id, commits.calls[0].admission_id);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(DISTINCT session_ref) FROM conversation_entry WHERE catalog_content_id IS NOT NULL", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM context_capture WHERE kind='skill'", .{}));
            try std.testing.expect((try storage.submitMessagePartsCapturedSkills(&command, loan, commits.callback(), &skills_fixture_initial, &captured, .{})).accepted.replayed);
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
            var path: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try completeConfiguration("load-keeps", "", try canonicalCwd(std.testing.io, &path), "model-a");
            create.configuration.tools = try .of(&.{ "bash", "find_tools" });
            create.configuration.loaded_tools = try .of(&.{"find_tools"});
            create.configuration.compaction_instructions = try testingBytesContent(&tmp, "load-keeps-text", "keep the ledger");
            create.configuration.instructions = try testingBytesContent(&tmp, "load-keeps-instructions", "work slowly");
            create.configuration.compaction_trigger.state = .value;
            try create.configuration.compaction_trigger.value.set("20000");
            defer create.removeTemporaryContent(std.testing.io) catch unreachable;
            const session = (try storage.configure(&create, .{})).accepted.session;
            const before = (try store_core.readSessionForTesting(&storage, session.slice())).?;
            try std.testing.expect(before.compaction_instructions_id != null);
            try submitTestMessage(&storage, &tmp, "load-keeps-input", "load-keeps-key", session.slice(), "find bash");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const calls = [_]TestingCall{
                .{ .item_id = "find", .name = "find_tools", .encoded_call_id = "find", .decoded_call_id = "find", .encoded_arguments = "{\\\"words\\\":\\\"bash\\\"}", .decoded_arguments = "{\"words\":\"bash\"}" },
            };
            try settleCallsForTesting(&storage, &tmp, model, "load-keeps", &calls);
            const find = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            try std.testing.expect(find.tool == .find_tools);
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var words: @import("../../find_tools_words.zig").FindTools = .{ .count = 1 };
            words.words[0] = "bash";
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

fn sizedCatalog(allocator: std.mem.Allocator, length: usize, marker: u8) !@import("../../skills.zig").Catalog {
    const skills = @import("../../skills.zig");
    const entries = try allocator.alloc(skills.Entry, 768);
    const path = try allocator.alloc(u8, std.fs.max_path_bytes);
    @memset(path, marker);
    path[0] = '/';
    for (entries, 0..) |*entry, i| entry.* = .{
        .name = try std.fmt.allocPrint(allocator, "skill-{d:0>4}", .{i}),
        .description = "Catalog boundary",
        .path = path[0..2],
    };
    const catalog: skills.Catalog = .{ .entries = entries };
    const extra = length - (try skills.encodeCatalog(allocator, catalog)).len;
    for (entries, 0..) |*entry, i| entry.path = path[0 .. 2 + extra / entries.len + @as(usize, @intFromBool(i < extra % entries.len))];
    return catalog;
}

test "a saved skill catalog must match its digest through the last byte across windows" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const allocator = arena.allocator();
            const window = content_domain.Windows.max_bytes;
            const catalog = try sizedCatalog(allocator, window + 1, 'a');
            const saved = try @import("../../skills.zig").initialCatalog(allocator, catalog);
            const initial: skills_fixture_domain.Initial = .{ .ready = .{ .encoded = saved.encoded, .instruction = saved.instruction } };
            var path: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try completeConfiguration("catalog-digest", "", try canonicalCwd(std.testing.io, &path), "model-a");
            const session = (try storage.configureWithInitialSkills(&create, null, &initial, .{})).accepted.session;
            const rounds = shared_fixtures.ViewRounds.start(&storage);
            const actual = try storage.readSkills(allocator, session.slice());
            try std.testing.expectEqual(@as(u16, 2), rounds.taken().content_rounds);
            try std.testing.expectEqualDeep(catalog, actual.catalog);

            try store_testing.exec(&storage, "UPDATE content SET digest=?1 WHERE content_id=(SELECT catalog_content_id FROM conversation_entry WHERE session_ref=?2 AND catalog_content_id IS NOT NULL)", .{
                store_testing.Blob{ .bytes = &protocol.contentDigest(saved.encoded[0..window]) }, session.slice(),
            });
            try std.testing.expectError(error.SessionDamaged, storage.readSkills(allocator, session.slice()));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "skills creation and both reloads page fresh catalogs across MySQL queue and packet boundaries" {
    const skills = @import("../../skills.zig");
    const chunk: usize = @import("../schema.zig").content_chunk_bytes;
    const queue = @import("../pass_plan.zig").capacity(.write) * chunk;
    const packet = @import("../wire/mysql_connection.zig").batch_bytes / 2;
    for ([_]usize{ queue - 1, queue + 1, packet - 4096, packet + 1 }) |length| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try @import("../mysql_testing.zig").openLive(&storage, &tmp);
        defer storage.close() catch unreachable;
        var session: @FieldType(wire_request.ConfigureCommand, "session") = undefined;
        for ([_]u8{ 'a', 'b', 'c' }) |marker| {
            errdefer std.debug.print("catalog {c}, {d} bytes\n", .{ marker, length });
            var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer memory.deinit();
            const allocator = memory.allocator();
            const catalog = try sizedCatalog(allocator, length, marker);
            const candidate: skills_fixture_domain.Capture = .{ .reload = .{ .catalog = catalog } };
            const encoded = try skills.encodeCatalog(allocator, catalog);
            try std.testing.expectEqual(length, encoded.len);
            switch (marker) {
                'a' => {
                    var path: [protocol.max_workspace_bytes]u8 = undefined;
                    var create = try completeConfiguration("large-catalog-create", "", try canonicalCwd(std.testing.io, &path), "model-a");
                    create.configuration.tools = try .of(&.{"skill"});
                    const initial: skills_fixture_domain.Initial = .{ .ready = .{ .encoded = encoded, .instruction = try skills.initialInstruction(allocator, catalog) } };
                    session = (try storage.configureWithInitialSkills(&create, null, &initial, .{})).accepted.session;
                },
                'b' => {
                    var reload: wire_request.ConfigureCommand = .{ .session = session, .reload_skills = true };
                    try reload.key.set("large-catalog-reload");
                    const reply = try storage.configureWithCapturedSkills(&reload, null, null, &candidate, allocator, .{});
                    try std.testing.expectEqual(protocol.SkillsReloadStatus.reloaded, reply.accepted.skills.?);
                },
                else => {
                    try submitTestMessage(&storage, &tmp, "input", "message", session.slice(), "reload skills");
                    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    const calls = [_]TestingCall{.{ .item_id = "reload-item", .name = "skill", .encoded_call_id = "reload-call", .decoded_call_id = "reload-call", .encoded_arguments = "{\\\"operation\\\":\\\"reload\\\"}", .decoded_arguments = "{\"operation\":\"reload\"}" }};
                    try settleCallsForTesting(&storage, &tmp, model, "calls", &calls);
                    const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                    try storage.settleSkillTool(input.binding, allocator, &candidate, .{});
                },
            }
            const actual = try storage.readSkills(allocator, session.slice());
            try std.testing.expectEqualStrings(encoded, try skills.encodeCatalog(allocator, actual.catalog));
        }
    }
}

test "variable core, skill and find_tools outcomes page across MySQL queue and packet boundaries" {
    const chunk: usize = @import("../schema.zig").content_chunk_bytes;
    const queue = @import("../pass_plan.zig").capacity(.write) * chunk;
    const packet = @import("../wire/mysql_connection.zig").batch_bytes / 2;
    for ([_]usize{ queue - 1, queue + 1, packet - 4096, packet + 1 }) |length| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try @import("../mysql_testing.zig").openLive(&storage, &tmp);
        defer storage.close() catch unreachable;
        var path: [protocol.max_workspace_bytes]u8 = undefined;
        var create = try completeConfiguration("wide-tools", "", try canonicalCwd(std.testing.io, &path), "model-a");
        create.configuration.tools = try .of(&.{ "find_tools", "skill", "start_agent" });
        const session = (try storage.configure(&create, .{})).accepted.session;
        try submitTestMessage(&storage, &tmp, "input", "key", session.slice(), "use tools");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        const calls = [_]TestingCall{
            .{ .item_id = "find", .name = "find_tools", .encoded_call_id = "find", .decoded_call_id = "find", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            .{ .item_id = "skill", .name = "skill", .encoded_call_id = "skill", .decoded_call_id = "skill", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            .{ .item_id = "core", .name = "skill", .encoded_call_id = "core", .decoded_call_id = "core", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            .{ .item_id = "start", .name = "start_agent", .encoded_call_id = "start", .decoded_call_id = "start", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        };
        try settleCallsForTesting(&storage, &tmp, model, "calls", &calls);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const text = try arena.allocator().alloc(u8, length);
        for (0..4) |index| {
            const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            @memset(text, @intCast('a' + index));
            switch (index) {
                0 => {
                    const words: @import("../../find_tools_words.zig").FindTools = .{ .count = 0, .report = text };
                    try storage.findTools(input.binding, arena.allocator(), &words, null, .{});
                },
                1 => try storage.settleSkillTool(input.binding, arena.allocator(), &.{ .invocation = text }, .{}),
                2 => try std.testing.expect(try storage.succeedCoreCall(input.binding, text, .{})),
                else => {
                    var spec = try testingAgentSpec(&.{}, "ask");
                    try std.testing.expect(try storage.startAgent(input.binding, session.slice(), text, true, &spec, null, .{}) == .started);
                },
            }
            try @import("content.zig").expectStoredBytes(&storage, text);
        }
    }
}
