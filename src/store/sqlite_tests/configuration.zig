const shared_fixtures = @import("../sqlite_tests.zig");
const tests = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const tool_defs = @import("../../tools.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const historical_domain = @import("../domain/historical.zig");
const sqlite = @import("../sqlite.zig");
const store_testing = @import("../testing.zig");
const c = sqlite.c;
const HistoricalSettings = historical_domain.HistoricalSettings;
const TestingPage = store_testing.TestingPage;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const completeMessage = store_testing.completeMessage;
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;
const configureTestSessionAsk = tests.configureTestSessionAsk;
const testSettings = tests.testSettings;
const testingBytesContent = tests.testingBytesContent;
const testingStore = store_testing.testingSqliteStore;
const expectModelRevisions = shared_fixtures.expectModelRevisions;

test "a fresh Store creates a Session with instructions, an output schema and the default tools" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var texts: std.StringHashMapUnmanaged(void) = .empty;
    defer texts.deinit(std.testing.allocator);
    for (tool_defs.built_in_tool_set.records) |record| for ([_][]const u8{ record.description, record.input_schema }) |text|
        try texts.put(std.testing.allocator, text, {});
    const tool_texts: u64 = texts.count();
    try std.testing.expectEqual(tool_texts, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var command = try completeConfiguration("fresh-tool-texts", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
    command.configuration.instructions = try testingBytesContent(&tmp, "fresh-instructions", "Be brief.");
    command.configuration.output_schema = try testingBytesContent(&tmp, "fresh-schema", "{\"type\":\"object\"}");
    defer command.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect(try storage.configure(&command, .{}) == .accepted);
    try std.testing.expectEqual(tool_texts + 2, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
}

test "a request that finds its Session damaged answers SessionDamaged, saves nothing and leaves other Sessions working" {
    const sql = store_testing.sqlite_only;
    const Kind = enum { stop, pin, retry, archive, configure, saved_key_replay, read, activity_read, history_import, content_read, search_candidate, permission, background, action_stop, delivery, import_seal, import_settle, import_call };
    for (std.enums.values(Kind)) |kind| {
        errdefer std.debug.print("request {t}\n", .{kind});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const good = try configureTestSession(&storage, "intact");
        const bad = try configureTestSession(&storage, "victim");
        var edit: wire_request.ConfigureCommand = .{ .session = bad, .key = try .from("first") };
        edit.configuration.label.state = .value;
        try edit.configuration.label.value.set("new");
        if (kind == .saved_key_replay) try std.testing.expect(try storage.configure(&edit, .{}) == .accepted);
        if (kind == .search_candidate) {
            try store_testing.submitTestMessage(&storage, &tmp, "searched", "searched", bad.slice(), "quartz");
            while (try storage.catchUpCorpus()) {}
            try sql.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id IN (SELECT content_id FROM admission WHERE session_ref=?1)", .{bad.slice()});
        }
        const imports = kind == .import_seal or kind == .import_settle or kind == .import_call;
        const step: @import("../domain/history_import.zig").Step = .{ .import_id = if (imports) (try storage.beginHistoryImport(bad.slice(), .{ .system = "codex", .version = "1", .id = "x" }, 1, .{})).begun.import_id else 0, .ordinal = if (kind == .import_seal) 0 else 1 };
        const record: @import("../../tool_record.zig").Record = .{ .name = "read_file", .owner = .imported };
        const imported_set: @import("../../tool_record.zig").HostToolSet = .{ .records = &.{record}, .digests = &.{@import("../../tool_record.zig").recordDigest(&record)} };
        var opened: store_core.AttemptBinding = undefined;
        if (kind == .import_settle or kind == .import_call) {
            const file = try tmp.dir.createFile(std.testing.io, "imported-item", .{ .read = true });
            try file.writeStreamingAll(std.testing.io, "imported");
            try file.sync(std.testing.io);
            var key: [@TypeOf(step).max_key_bytes]u8 = undefined;
            const first: @TypeOf(step) = .{ .import_id = step.import_id, .ordinal = 0 };
            var message = try completeMessage(first.key(&key), bad.slice(), file, "imported");
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(try storage.appendImportedMessage(&message, null, first, .{}) == .accepted);
            const set = try @import("../opening.zig").saveImportedToolSet(&storage, &imported_set);
            opened = (try storage.openImportedOperation(bad.slice(), step, set, .{})).opened;
        }
        const imported_calls = [_]tests.TestingCall{.{ .item_id = "item", .name = "read_file", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
        const item: @import("../domain/model_settlement.zig").ImportedItem = .{ .session = bad.slice(), .step = step, .dropped_reasoning = 0 };
        if (kind == .import_call) try tests.settleImportedCallsForTesting(&storage, &tmp, opened, "imported-calls", &imported_calls, item);
        var sender: @import("../domain/action.zig").ActionAttemptBinding = undefined;
        if (kind == .delivery) {
            var workspace: [protocol.max_workspace_bytes]u8 = undefined;
            var config = try completeConfiguration("sender", "", try canonicalCwd(std.testing.io, &workspace), "model-a");
            config.configuration.tools = try .of(&.{"message_agent"});
            const from = (try storage.configure(&config, .{})).accepted.session;
            try submitTestMessage(&storage, &tmp, "sender-input", "sender-input", from.slice(), "send");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            try tests.settleCallsForTesting(&storage, &tmp, model, "sender-calls", &.{try tests.messageCall(arena.allocator(), "one", .{ .id = bad.slice(), .text = "hi" })});
            sender = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action.binding;
        }
        if (kind == .delivery) try std.testing.expect(try storage.sendAgentMessage(sender, bad.slice(), .{}) == .queued);
        if (kind == .import_settle) {
            try sqlite.exec(storage.sqliteDatabase(), "PRAGMA ignore_check_constraints=ON");
            defer sqlite.exec(storage.sqliteDatabase(), "PRAGMA ignore_check_constraints=OFF") catch @panic("checks stayed off");
            try sql.exec(&storage, "UPDATE model_call SET admission_position=0 WHERE operation_id=?1", .{opened.operation_id});
        }
        if (kind == .configure) try sql.exec(&storage, "CREATE TABLE kept AS SELECT * FROM " ++ "session_state", .{});
        const table = switch (kind) {
            .saved_key_replay => "session_revision",
            .import_settle => "model_call",
            else => "session_state",
        };
        try sql.withoutForeignKeys(&storage, "DELETE FROM " ++ "session_state WHERE session_ref=?1 AND ?2='session_state'", .{ bad.slice(), table });
        try sql.withoutForeignKeys(&storage, "DELETE FROM " ++ "session_revision WHERE session_ref=?1 AND ?2='session_revision'", .{ bad.slice(), table });
        const commands = try sql.queryU64(&storage, "SELECT count(*) FROM command", .{});
        switch (kind) {
            .stop => try std.testing.expect(storage.stopSession(&.{ .session = bad, .key = try .from("failed") }, .{}) == .session_damaged),
            .pin => try std.testing.expect(storage.pinSession(&.{ .session = bad, .key = try .from("failed"), .pinned = true }, .{}) == .session_damaged),
            .retry => try std.testing.expect(storage.retrySession(&.{ .session = bad, .key = try .from("failed"), .retry_offer = 1 }, .{}) == .session_damaged),
            .archive => try std.testing.expect(storage.archiveSession(&.{ .session = bad, .key = try .from("failed") }, .{}) == .session_damaged),
            .configure, .saved_key_replay => try std.testing.expect(try storage.configure(&edit, .{}) == .session_damaged),
            .read => try std.testing.expectError(error.SessionDamaged, storage.inspectSessionForTesting(bad.slice())),
            .activity_read => {
                var page: @import("../../activity_facts.zig").Page = undefined;
                try std.testing.expectError(error.SessionDamaged, storage.activityPage(&.{ .session = bad, .kinds = .initOne(.turn_ended) }, &page));
            },
            .history_import => try std.testing.expectError(error.SessionDamaged, storage.beginHistoryImport(bad.slice(), .{ .system = "codex", .version = "1", .id = "x" }, 1, .{})),
            .permission => try std.testing.expect(storage.decidePermission(&.{ .session = bad, .key = try .from("failed"), .action_id = 1 }, .{}) == .session_damaged),
            .background => try std.testing.expect(storage.backgroundAction(.{ .command = &.{ .session = bad, .key = try .from("failed"), .action_id = 1 } }, .{}) == .session_damaged),
            .action_stop => try std.testing.expect(storage.requestActionStop(&.{ .session = bad, .key = try .from("failed"), .action_id = 1 }, .{}) == .session_damaged),
            .delivery => try store_testing.drainPeerMail(&storage),
            .import_seal => try std.testing.expectError(error.SessionDamaged, storage.sealHistoryImport(step.import_id, 0, .{})),
            .import_settle => try std.testing.expectError(error.SessionDamaged, tests.settleImportedCallsForTesting(&storage, &tmp, opened, "imported-calls", &imported_calls, item)),
            .import_call => try std.testing.expectError(error.SessionDamaged, storage.resolveImportedCall(bad.slice(), step, "call", .lost, .{})),
            .content_read => try std.testing.expectError(error.SessionDamaged, storage.openSessionContent(storage.bind(), .{ .digest = @splat(0), .length = 1 })),
            .search_candidate => {
                const out = try std.testing.allocator.create(@import("../../session_search.zig").Page);
                defer std.testing.allocator.destroy(out);
                try storage.searchSessions(&.{ .start = .{ .query = try .from("quartz"), .kinds = .initOne(.user) } }, out);
                try std.testing.expect(out.status == .ready and out.count == 0);
            },
        }
        try std.testing.expect(!storage.isFenced());
        if (kind != .delivery) try std.testing.expectEqual(commands, try sql.queryU64(&storage, "SELECT count(*) FROM command", .{}));
        if (kind == .configure) {
            try sql.exec(&storage, "INSERT INTO " ++ "session_state SELECT * FROM kept WHERE session_ref=?1", .{bad.slice()});
            try std.testing.expect(try storage.configure(&edit, .{}) == .accepted);
            try std.testing.expectEqual(commands + 1, try sql.queryU64(&storage, "SELECT count(*) FROM command", .{}));
        }
        try std.testing.expect(storage.stopSession(&.{ .session = good, .key = try .from("healthy") }, .{}) == .accepted);
        var unknown: wire_request.ConfigureCommand = .{};
        try unknown.session.set("ffffff");
        try std.testing.expect(storage.stopSession(&.{ .session = unknown.session, .key = try .from("unknown") }, .{}).rejected.code == .unknown_session);
    }
}

test "a read whose statement the database interrupts stops the Host" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "victim");
    c.sqlite3_progress_handler(storage.sqliteDatabase(), 1, struct {
        fn interrupt(_: ?*anyopaque) callconv(.c) c_int {
            return 1;
        }
    }.interrupt, null);
    defer c.sqlite3_progress_handler(storage.sqliteDatabase(), 0, null, null);
    if (storage.inspectSessionForTesting(session.slice())) |_| return error.TestUnexpectedResult else |err| try std.testing.expect(err != error.SessionDamaged);
    try std.testing.expect(storage.isFenced());
}

test "a public part whose read fails in the database stops the Host" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "refused");
    try store_testing.failReadsOf(&storage, "admission");
    try std.testing.expectError(error.StatementFailed, storage.openPublicPart(session.slice(), .{ .message = 1 }, 0, 0));
    try std.testing.expect(storage.isFenced());
}

test "damage found while saving the model catalog stops the Host, since no Session owns it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    try store_testing.withoutForeignKeys(&storage, "DELETE FROM store", .{});
    try std.testing.expectError(error.CorruptStore, storage.saveModelFacts(&.{.{ .id = "model-a", .context_window = 1, .efforts = .{}, .provider = "openai" }}, null, null));
    try std.testing.expect(storage.isFenced());
}

test "a command whose write fails in the database stops the Host" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "victim");
    try store_testing.allowFailingStatements(&storage);
    try sqlite.exec(storage.sqliteDatabase(), "CREATE TEMP TRIGGER refuse BEFORE INSERT ON main.command BEGIN SELECT rui_disk_failure(); END");
    try std.testing.expect(storage.stopSession(&.{ .session = session, .key = try .from("failed") }, .{}) == .infrastructure_failure);
    try std.testing.expect(storage.isFenced());
}

test "a failed revision write rolls back the compaction choice" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var session: protocol.Bounded(protocol.max_session_bytes) = .{};
    var revision: u64 = 0;
    {
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
        try storage.saveModelFacts(&.{.{ .provider = "openai", .id = "wide-model", .context_window = 1000000, .efforts = .{} }}, null, null);
        var create = try completeConfiguration("choice-rollback-create", "", try canonicalCwd(std.testing.io, &workspace_buffer), "wide-model");
        create.configuration.compaction_trigger.state = .omitted;
        session = (try storage.configure(&create, .{})).accepted.session;
        revision = (try storage.inspectSessionForTesting(session.slice())).revision;
        try sqlite.exec(storage.sqliteDatabase(), "CREATE TEMP TRIGGER fail_choice_revision BEFORE INSERT ON main.session_revision WHEN NEW.revision>1 BEGIN SELECT RAISE(IGNORE); END");
        var edit: wire_request.ConfigureCommand = .{};
        try edit.key.set("choice-rollback-edit");
        try edit.session.set(session.slice());
        edit.configuration.compaction_trigger.state = .value;
        try edit.configuration.compaction_trigger.value.set("244800");
        try std.testing.expect(try storage.configure(&edit, .{}) == .session_damaged);
        try std.testing.expect(!storage.isFenced());
    }
    {
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const saved = try storage.inspectSessionForTesting(session.slice());
        try std.testing.expectEqual(revision, saved.revision);
        try std.testing.expectEqual(@as(?u64, 244800), saved.compaction_trigger);
        try std.testing.expect((try store_testing.observeCommandForTesting(&storage, "choice-rollback-edit")).status == .absent);
        var move: wire_request.ConfigureCommand = .{};
        try move.key.set("choice-rollback-move");
        try move.session.set(session.slice());
        move.configuration.provider.state = .value;
        try move.configuration.provider.value.set("openai");
        try std.testing.expect(try storage.configure(&move, .{}) == .accepted);
        try std.testing.expectEqual(@as(?u64, 900000), (try storage.inspectSessionForTesting(session.slice())).compaction_trigger);
    }
}

test "a failed instruction revision write commits neither the revision nor its instructions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var session: protocol.Bounded(protocol.max_session_bytes) = .{};
    var revision: u64 = 0;
    var instructions_length: u64 = 0;
    var instructions_digest: [32]u8 = @splat(0);
    {
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
        var create = try completeConfiguration("instruction-atomic-create", "", try canonicalCwd(std.testing.io, &workspace_buffer), "gpt-6.2-astra");
        create.configuration.instructions = try testingBytesContent(&tmp, "instruction-atomic-create-text", "Be brief.");
        session = (try storage.configure(&create, .{})).accepted.session;
        const observed = try storage.inspectSessionForTesting(session.slice());
        revision = observed.revision;
        instructions_length = observed.instructions.length;
        instructions_digest = observed.instructions.digest;
        try store_testing.allowFailingStatements(&storage);
        try sqlite.exec(storage.sqliteDatabase(), "CREATE TEMP TRIGGER fail_instruction_revision BEFORE INSERT ON main.session_revision WHEN NEW.revision>1 AND NEW.instructions_updated=1 BEGIN SELECT rui_disk_failure(); END");
        var update: wire_request.ConfigureCommand = .{};
        try update.key.set("instruction-atomic-update");
        try update.session.set(session.slice());
        update.configuration.instructions = try testingBytesContent(&tmp, "instruction-atomic-update-text", "Be terse.");
        try std.testing.expect(try storage.configure(&update, .{}) == .infrastructure_failure);
    }
    {
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const after = try storage.inspectSessionForTesting(session.slice());
        try std.testing.expectEqual(revision, after.revision);
        try std.testing.expectEqual(instructions_length, after.instructions.length);
        try std.testing.expectEqualSlices(u8, &instructions_digest, &after.instructions.digest);
        try std.testing.expect((try store_testing.observeCommandForTesting(&storage, "instruction-atomic-update")).status == .absent);
    }
}

test "a Session's tools are saved once and read back as saved, not as today's built-ins" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const Tools = struct {
        fn set(store: *Store, key: []const u8, session: protocol.Bounded(protocol.max_session_bytes), offered: []const []const u8) !void {
            var command: wire_request.ConfigureCommand = .{};
            try command.key.set(key);
            command.session = session;
            command.configuration.tools = try .of(offered);
            try std.testing.expect(try store.configure(&command, .{}) == .accepted);
        }
        fn counts(store: *Store) ![3]u64 {
            return .{
                try store_testing.queryU64(store, "SELECT count(*) FROM tool_set", .{}),
                try store_testing.queryU64(store, "SELECT count(*) FROM tool_record", .{}),
                try store_testing.queryU64(store, "SELECT count(*) FROM tool_set_member", .{}),
            };
        }
    };
    const built_ins: u64 = tool_defs.built_in_tool_set.records.len;
    const all_names = comptime names: {
        var names: [tool_defs.built_in_tool_set.records.len][]const u8 = undefined;
        for (tool_defs.built_in_tool_set.records, &names) |record, *name| name.* = record.name;
        const final = names;
        break :names final;
    };
    try std.testing.expectEqual([3]u64{ 1, built_ins, built_ins }, try Tools.counts(&storage));
    const first = try configureTestSessionAsk(&storage, "saved-tools-first");
    const second = try configureTestSessionAsk(&storage, "saved-tools-second");
    try std.testing.expectEqual([3]u64{ 2, built_ins, built_ins + 1 }, try Tools.counts(&storage));
    try Tools.set(&storage, "saved-tools-all", first, &all_names);
    try std.testing.expectEqual([3]u64{ 2, built_ins, built_ins + 1 }, try Tools.counts(&storage));
    try Tools.set(&storage, "saved-tools-both", second, &.{ "bash", "web_search" });
    try std.testing.expectEqual([3]u64{ 3, built_ins, built_ins + 3 }, try Tools.counts(&storage));
    try Tools.set(&storage, "saved-tools-none", first, &.{});
    try std.testing.expectEqual([3]u64{ 4, built_ins, built_ins + 3 }, try Tools.counts(&storage));
    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(DISTINCT tool_set_id) FROM session_revision WHERE revision IN (1,2) AND " ++
        "session_ref=(SELECT session_ref FROM session_revision WHERE command_key='saved-tools-both')", .{}));

    const reworded = "Reworded description.";
    try submitTestMessage(&storage, &tmp, "saved-tools-message", "saved-tools-message", second.slice(), reworded);
    try sqlite.exec(storage.sqliteDatabase(), "UPDATE tool_record SET description_content_id=(SELECT content_id FROM content WHERE CAST(payload AS TEXT)='Reworded description.') WHERE name='bash'");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    var view: TestingPage = undefined;
    view.open(&storage, binding);
    defer view.close();
    var settings: HistoricalSettings = undefined;
    try view.settings(&settings);
    try std.testing.expectEqual(@as(u64, 2), settings.tool_count);
    var tool: historical_domain.HistoricalTool = .{};
    try std.testing.expect(try view.nextTool(&tool));
    try std.testing.expectEqualStrings("bash", tool.name.slice());
    try std.testing.expectEqual(tool_defs.Owner.rui, tool.owner);
    try std.testing.expectEqual(protocol.contentDigest(reworded), tool.description.digest);
    try std.testing.expectEqual(protocol.contentDigest(tool_defs.bash_record.input_schema), tool.input_schema.digest);
    try std.testing.expect(try view.nextTool(&tool));
    try std.testing.expectEqualStrings("web_search", tool.name.slice());
    try std.testing.expectEqual(tool_defs.Owner.provider, tool.owner);
    try std.testing.expect(!try view.nextTool(&tool));
}

test "a Session saved with a retired built-in is offered, listed and resaved without it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSessionAsk(&storage, "retired-first");
    var command: wire_request.ConfigureCommand = .{};
    try command.key.set("retired-tools");
    command.session = session;
    command.configuration.tools = try .of(&.{ "bash", "stop_action" });
    try std.testing.expect(try storage.configure(&command, .{}) == .accepted);

    const sqlite_only = store_testing.sqlite_only;
    try sqlite_only.exec(&storage, "INSERT INTO tool_record(name,remote_name,owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id) " ++
        "SELECT 'read_action','read_action',owner,server,replay,restart_limit,wait_ms,description_content_id,input_schema_content_id FROM tool_record WHERE name='stop_action'", .{});
    try sqlite_only.exec(&storage, "INSERT INTO tool_set(digest,member_count) VALUES(zeroblob(32),3)", .{});
    inline for (.{ "bash", "read_action", "stop_action" }, 0..) |name, ordinal| {
        try sqlite_only.exec(&storage, "INSERT INTO tool_set_member(tool_set_id,ordinal,tool_record_id) " ++
            "SELECT (SELECT tool_set_id FROM tool_set WHERE digest=zeroblob(32)),?1,tool_record_id FROM tool_record WHERE name=?2", .{ @as(u64, ordinal), name });
    }
    try sqlite_only.exec(&storage, "UPDATE session SET tool_set_id=(SELECT tool_set_id FROM tool_set WHERE digest=zeroblob(32)),loaded_tool_set_id=NULL WHERE session_ref=?1", .{session.slice()});
    try sqlite_only.exec(&storage, "UPDATE session_revision SET tool_set_id=(SELECT tool_set_id FROM tool_set WHERE digest=zeroblob(32)),loaded_tool_set_id=NULL WHERE session_ref=?1", .{session.slice()});

    try command.key.set("retired-loaded");
    command.configuration = .{};
    command.configuration.loaded_tools = try .of(&.{ "bash", "stop_action" });
    try std.testing.expect(try storage.configure(&command, .{}) == .accepted);

    try submitTestMessage(&storage, &tmp, "retired-input", "retired-input", session.slice(), "hello");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const frozen = "(SELECT tool_set_id FROM model_call WHERE operation_id=?1)";
    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_set_member m JOIN tool_record t ON t.tool_record_id=m.tool_record_id WHERE m.tool_set_id=" ++ frozen ++ " AND t.name='read_action'", .{binding.operation_id}));
    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_set_member m WHERE m.tool_set_id=" ++ frozen, .{binding.operation_id}));

    try sqlite_only.exec(&storage, "INSERT INTO tool_set_member(tool_set_id,ordinal,tool_record_id) " ++
        "SELECT " ++ frozen ++ ",2,tool_record_id FROM tool_record WHERE name='read_action'", .{binding.operation_id});
    const answer = "{\"type\":\"message\",\"id\":\"retired-answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"hello\"}]}";
    try store_testing.settleItemsForTesting(&storage, &tmp, binding, &.{answer}, "hello");
}

test "persisted settings survive reopen and a corrupt canonical provider damages its Session, not the Store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
    var configuration = try completeConfiguration("provider-reopen", "", workspace, "model-a");
    configuration.configuration.tools.state = .value;
    configuration.configuration.tools = try .of(&.{"bash"});
    configuration.configuration.permission_mode.state = .value;
    try configuration.configuration.permission_mode.value.set("ask");
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    const created_session_0_reply = try storage.configure(&configuration, .{});
    try std.testing.expect(created_session_0_reply == .accepted);
    const created_session_0 = created_session_0_reply.accepted.session;
    try expectModelRevisions(&storage, created_session_0.slice(), "before-reopen");
    try storage.close();
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const reopened = try storage.inspectSessionForTesting(created_session_0.slice());
    try std.testing.expectEqualStrings("codex", reopened.provider.?.slice());
    try tests.expectToolSetNames(&storage, reopened.tool_set_id, &.{"bash"});
    try std.testing.expectEqualStrings("ask", reopened.permission_mode.slice());
    try expectModelRevisions(&storage, created_session_0.slice(), "after-reopen");

    const file = try tmp.dir.createFile(std.testing.io, "provider-reopen-message", .{ .read = true });
    try file.writeStreamingAll(std.testing.io, "message");
    try file.sync(std.testing.io);
    var message = try completeMessage("provider-reopen-message", created_session_0.slice(), file, "message");
    defer message.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}) == .accepted);
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store_testing.sqlite_only.exec(&storage, "UPDATE session_revision SET provider='x_y' WHERE session_ref=?1", .{created_session_0.slice()});
    var view: TestingPage = undefined;
    view.open(&storage, binding);
    try std.testing.expectError(error.SessionDamaged, testSettings(&view));
    view.close();
    try store_testing.sqlite_only.exec(&storage, "UPDATE session_revision SET provider='codex' WHERE session_ref=?1", .{created_session_0.slice()});
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT codec='openai-responses/2' AND codec_options IS NULL FROM session_revision WHERE session_ref=?1 AND revision=1", .{created_session_0.slice()}));
    for ([_][:0]const u8{
        "UPDATE session SET provider='Codex' WHERE session_ref=?1",
        "UPDATE session_revision SET provider='9codex' WHERE session_ref=?1",
        "UPDATE session SET provider='codex.v2' WHERE session_ref=?1",
        "UPDATE session SET provider='' WHERE session_ref=?1",
        "UPDATE session SET provider='abcdefghijklmnopq' WHERE session_ref=?1",
        "UPDATE session_revision SET codec='' WHERE session_ref=?1",
        "UPDATE session_revision SET codec_options=x'' WHERE session_ref=?1",
    }) |fault| try std.testing.expectError(error.StatementFailed, store_testing.sqliteExec(storage.sqliteDatabase(), fault, .{created_session_0.slice()}));
    try storage.close();
    try testingStore(&storage, &tmp, std.testing.io);

    try store_testing.sqlite_only.exec(&storage, "UPDATE session SET provider='x_y' WHERE session_ref=?1", .{created_session_0.slice()});
    try std.testing.expectError(error.SessionDamaged, storage.inspectSessionForTesting(created_session_0.slice()));
    try std.testing.expect(!storage.isFenced());
}

test "a Session pinned to a codec this Host cannot build reads as a damaged Session" {
    for ([_]?[:0]const u8{
        null,
        "UPDATE session_revision SET codec='unknown-codec/1' WHERE session_ref=?1",
        "UPDATE session_revision SET codec_options=x'00' WHERE session_ref=?1",
    }) |fault| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const session = try configureTestSession(&storage, "config");
        try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT codec='openai-responses/2' AND codec_options IS NULL FROM session_revision WHERE session_ref=?1 AND revision=1", .{session.slice()}));
        try submitTestMessage(&storage, &tmp, "one", "one", session.slice(), "text");
        const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        if (fault) |sql| try store_testing.sqliteExec(storage.sqliteDatabase(), sql, .{session.slice()});
        var view: TestingPage = undefined;
        view.open(&storage, binding);
        defer view.close();
        if (fault == null) _ = try testSettings(&view) else try std.testing.expectError(error.SessionDamaged, testSettings(&view));
        if (fault != null) try std.testing.expect(!storage.isFenced());
    }
}

test "configuration rejections bypass content effects and replay committed answer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const instructions = "rejected instructions";
    const instructions_file = try tmp.dir.createFile(std.testing.io, "rejected-instructions", .{ .read = true });
    try instructions_file.writeStreamingAll(std.testing.io, instructions);
    try instructions_file.sync(std.testing.io);
    const schema = "{\"type\":\"object\"}";
    const schema_file = try tmp.dir.createFile(std.testing.io, "rejected-schema", .{ .read = true });
    try schema_file.writeStreamingAll(std.testing.io, schema);
    try schema_file.sync(std.testing.io);
    var command: wire_request.ConfigureCommand = .{};
    try command.key.set("rejected-content");
    try command.session.set("invalid/session");
    command.configuration.instructions = .{
        .state = .value,
        .file = instructions_file,
        .length = instructions.len,
        .digest = protocol.contentDigest(instructions),
    };
    command.configuration.output_schema = .{
        .state = .value,
        .file = schema_file,
        .length = schema.len,
        .digest = protocol.contentDigest(schema),
    };
    defer command.removeTemporaryContent(std.testing.io) catch unreachable;

    {
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        try std.testing.expect(try storage.configure(&command, .{
            .content_import = true,
            .before_commit = true,
        }) == .infrastructure_failure);
        try storage.close();
    }
    {
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        try std.testing.expect((try store_testing.observeCommandForTesting(&storage, "rejected-content")).status == .absent);
        const rolled_back_content = try sqlite.prepare(storage.sqliteDatabase(), "SELECT count(*) FROM content WHERE content_id NOT IN (SELECT description_content_id FROM tool_record) AND content_id NOT IN (SELECT input_schema_content_id FROM tool_record)");
        defer _ = c.sqlite3_finalize(rolled_back_content);
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(rolled_back_content));
        try std.testing.expectEqual(@as(i64, 0), c.sqlite3_column_int64(rolled_back_content, 0));

        const rejected = try storage.configure(&command, .{ .content_import = true });
        try std.testing.expect(rejected == .rejected);
        try std.testing.expectEqual(protocol.ConfigurationRejection.invalid_session_reference, rejected.rejected.code);
        const committed_content = try sqlite.prepare(
            storage.sqliteDatabase(),
            "SELECT COUNT(*) FROM command WHERE command_key='rejected-content' " ++
                "AND primary_content_id IS NULL AND secondary_content_id IS NULL",
        );
        defer _ = c.sqlite3_finalize(committed_content);
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(committed_content));
        try std.testing.expectEqual(@as(i64, 1), c.sqlite3_column_int64(committed_content, 0));

        const replay = try storage.configure(&command, .{ .content_import = true });
        try std.testing.expect(replay == .rejected);
        try std.testing.expect(replay.rejected.replayed);
        try std.testing.expectEqual(protocol.ConfigurationRejection.invalid_session_reference, replay.rejected.code);
        const retained_content = try sqlite.prepare(storage.sqliteDatabase(), "SELECT count(*) FROM content WHERE content_id NOT IN (SELECT description_content_id FROM tool_record) AND content_id NOT IN (SELECT input_schema_content_id FROM tool_record)");
        defer _ = c.sqlite3_finalize(retained_content);
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(retained_content));
        try std.testing.expectEqual(@as(i64, 0), c.sqlite3_column_int64(retained_content, 0));
    }
}
