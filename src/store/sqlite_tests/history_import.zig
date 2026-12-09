const std = @import("std");
const protocol = @import("../../protocol.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const history_import = @import("../domain/history_import.zig");
const store_testing = @import("../testing.zig");
const fixtures = @import("../tests.zig");
const wire_request = @import("../../wire_request.zig");
const command_domain = @import("../domain/command.zig");
const retry_policy = @import("../../retry_policy.zig");
const tool_record = @import("../../tool_record.zig");
const import_open = @import("../domain/import_open.zig");
const import_result = @import("../domain/import_result.zig");
const content_string = @import("../../content_string.zig");
const tool_presentation = @import("../../tool_presentation.zig");
const model_settlement = @import("../domain/model_settlement.zig");
const opening = @import("../opening.zig");
const content_value = @import("../../content_value.zig");
const input_media = @import("../../input_media.zig");
const input_parts = @import("../../input_parts.zig");
const public_parts = @import("../domain/public_parts.zig");
const InputCapture = @import("../../InputCapture.zig");
const compaction_writer = @import("../domain/compaction_writer.zig");

const png = @embedFile("../../codecs/fixtures/image-input/pixel.png");

const pi_durable_release = "1.6.0";
const source: history_import.Source = .{ .system = "pi-durable", .version = pi_durable_release, .id = "maps/conversation-1" };

fn configure(storage: *Store, key: []const u8) !protocol.Bounded(protocol.max_session_bytes) {
    return store_testing.configureTestSession(storage, key);
}

fn begun(answer: history_import.BeginAnswer) !history_import.Begun {
    return switch (answer) {
        .begun => |found| found,
        .refused => error.TestUnexpectedRefusal,
    };
}

fn importBindsOneFreshSessionPerSource(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configure(&storage, "import-fresh");
    const other = try configure(&storage, "import-other");

    const first = try begun(try storage.beginHistoryImport(session.slice(), source, 1, .{}));
    try std.testing.expectEqual(history_import.Begun{ .import_id = first.import_id, .next_ordinal = 0, .sealed = false }, first);
    try std.testing.expectEqual(first, try begun(try storage.beginHistoryImport(session.slice(), source, 1, .{})));

    var upgraded = source;
    upgraded.version = "pi-durable-next";
    try std.testing.expectEqual(history_import.BeginAnswer{ .refused = .source_format_changed }, try storage.beginHistoryImport(session.slice(), upgraded, 1, .{}));
    try std.testing.expectEqual(history_import.BeginAnswer{ .refused = .source_format_changed }, try storage.beginHistoryImport(session.slice(), source, 2, .{}));
    try std.testing.expectEqual(history_import.BeginAnswer{ .refused = .source_in_other_session }, try storage.beginHistoryImport(other.slice(), source, 1, .{}));
    var second_source = source;
    second_source.id = "maps/conversation-2";
    try std.testing.expectEqual(history_import.BeginAnswer{ .refused = .session_holds_other_source }, try storage.beginHistoryImport(session.slice(), second_source, 1, .{}));
    try std.testing.expectEqual(history_import.BeginAnswer{ .refused = .session_not_found }, try storage.beginHistoryImport("zzzzzz", second_source, 1, .{}));

    try std.testing.expectEqual(history_import.SealAnswer{ .count_mismatch = .{ .landed = 0 } }, try storage.sealHistoryImport(first.import_id, 3, .{}));
    try std.testing.expectEqual(history_import.SealAnswer.sealed, try storage.sealHistoryImport(first.import_id, 0, .{}));
    try std.testing.expectEqual(history_import.SealAnswer.sealed, try storage.sealHistoryImport(first.import_id, 0, .{}));
    try std.testing.expectEqual(history_import.SealAnswer.import_not_found, try storage.sealHistoryImport(first.import_id + 1, 0, .{}));
    try std.testing.expectEqual(history_import.Begun{ .import_id = first.import_id, .next_ordinal = 0, .sealed = true }, try begun(try storage.beginHistoryImport(session.slice(), source, 1, .{})));
}

test "an import binds one fresh Session per source, resumes there and seals once every item landed" {
    try store_testing.forEachEngine(importBindsOneFreshSessionPerSource);
}

test "a Session that has taken input or has an agent refuses an import" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(&.{ .engine = .sqlite }, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configure(&storage, "import-used");
    try store_testing.submitTestMessage(&storage, &tmp, "import-used", "import-used-message", session.slice(), "hello");
    try std.testing.expectEqual(history_import.BeginAnswer{ .refused = .session_not_fresh }, try storage.beginHistoryImport(session.slice(), source, 1, .{}));

    const parent = try configure(&storage, "import-parent");
    var child = try childCommand("import-parent-child", parent.slice());
    try std.testing.expect(try storage.configure(&child, .{}) == .accepted);
    try std.testing.expectEqual(history_import.BeginAnswer{ .refused = .session_not_fresh }, try storage.beginHistoryImport(parent.slice(), source, 1, .{}));
}

fn sessionTakesMessagesOnlyOnceItsImportIsSealed(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configure(&storage, "import-busy");
    const import = try begun(try storage.beginHistoryImport(session.slice(), source, 1, .{}));

    const file = try tmp.dir.createFile(std.testing.io, "import-busy-message", .{ .read = true });
    try file.writeStreamingAll(std.testing.io, "hello");
    try file.sync(std.testing.io);
    var early = try store_testing.completeMessage("import-busy-message", session.slice(), file, "hello");
    defer early.removeTemporaryContent(std.testing.io) catch unreachable;
    const refused = storage.submitMessageWithModel(&early, null, .{});
    try std.testing.expect(refused == .rejected);
    try std.testing.expectEqual(protocol.MessageRejection.session_importing, refused.rejected.code);

    // No agent starts under it, since its ending would be input.
    var early_child = try childCommand("import-busy-child", session.slice());
    try std.testing.expectEqual(protocol.ConfigurationRejection.session_importing, (try storage.configure(&early_child, .{})).rejected.code);

    // Another Session's agent cannot message it either.
    var workspace: [protocol.max_workspace_bytes]u8 = undefined;
    var sender_config = try store_testing.completeConfiguration("import-busy-sender", "", try store_testing.canonicalCwd(std.testing.io, &workspace), "model-a");
    sender_config.configuration.tools = try .of(&.{"message_agent"});
    const sender = (try storage.configure(&sender_config, .{})).accepted.session;
    try store_testing.submitTestMessage(&storage, &tmp, "import-busy-sender-input", "import-busy-sender-input", sender.slice(), "send");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    var decoded_buffer: [96]u8 = undefined;
    const decoded = try std.fmt.bufPrint(&decoded_buffer, "{{\"id\":\"{s}\",\"text\":\"hello\"}}", .{session.slice()});
    var encoded_buffer: [128]u8 = undefined;
    const encoded = try std.fmt.bufPrint(&encoded_buffer, "{{\\\"id\\\":\\\"{s}\\\",\\\"text\\\":\\\"hello\\\"}}", .{session.slice()});
    const calls = [_]fixtures.TestingCall{
        .{ .item_id = "import-one", .name = "message_agent", .encoded_call_id = "import-one", .decoded_call_id = "import-one", .encoded_arguments = encoded, .decoded_arguments = decoded },
        .{ .item_id = "import-two", .name = "message_agent", .encoded_call_id = "import-two", .decoded_call_id = "import-two", .encoded_arguments = encoded, .decoded_arguments = decoded },
    };
    try fixtures.settleCallsForTesting(&storage, &tmp, model, "import-busy-calls", &calls);
    const blocked = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }) orelse return error.ExpectedCoreWork).action;
    try std.testing.expectEqual(command_domain.AgentDelivery.failed, try storage.deliverAgentMessage(blocked.binding, session.slice(), "blocked", .{}));

    try std.testing.expect(try storage.sealHistoryImport(import.import_id, 0, .{}) == .sealed);
    const fresh = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }) orelse return error.ExpectedCoreWork).action;
    try std.testing.expectEqual(command_domain.AgentDelivery.delivered, try storage.deliverAgentMessage(fresh.binding, session.slice(), "fresh", .{}));
    try store_testing.submitTestMessage(&storage, &tmp, "import-busy-later", "import-busy-later", session.slice(), "hello");
    var later_child = try childCommand("import-busy-later-child", session.slice());
    try std.testing.expect(try storage.configure(&later_child, .{}) == .accepted);
}

fn childCommand(key: []const u8, parent: []const u8) !wire_request.ConfigureCommand {
    var command: wire_request.ConfigureCommand = .{};
    try command.key.set(key);
    command.configuration = try fixtures.testingAgentSpec(&.{}, "ask");
    command.configuration.parent.state = .value;
    try command.configuration.parent.value.set(parent);
    return command;
}

test "a Session refuses Messages while its import runs and takes them once it is sealed" {
    try store_testing.forEachEngine(sessionTakesMessagesOnlyOnceItsImportIsSealed);
}

/// Marks `session` as importing the way an unfinished Append leaves it: Begin refuses a
/// Session that already holds input, so the test writes the record itself.
fn markImporting(storage: *Store, import_id: u64, session: []const u8) !void {
    try store_testing.exec(storage, "UPDATE session SET import_id=?1,import_source_system='pi-durable',import_source_version='1.6.0',import_source_id=?2,import_transcript_version=1,import_next_ordinal=0,import_lost_calls=0,import_dropped_reasoning=0,import_begun_at=1 WHERE session_ref=?2", .{ import_id, session });
}

fn noModelCallStartsWhileImporting(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;

    // Queued input waits.
    const queued = try configure(&storage, "import-queued");
    try store_testing.submitTestMessage(&storage, &tmp, "import-queued-input", "import-queued-input", queued.slice(), "start");
    try markImporting(&storage, 1, queued.slice());
    try std.testing.expectEqual(null, try storage.admitModelAttempt(.message, .{}));
    try std.testing.expectEqual(history_import.SealAnswer.sealed, try storage.sealHistoryImport(1, 0, .{}));
    const first = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;

    // A Turn whose calls all ended waits too, though it would otherwise continue.
    const calls = [_]fixtures.TestingCall{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
    try fixtures.settleCallsForTesting(&storage, &tmp, first, "import-continuation-output", &calls);
    try store_testing.exec(&storage, "UPDATE session SET import_sealed_at=NULL WHERE import_id=1", .{});
    try std.testing.expectEqual(null, try storage.admitModelAttempt(.tool_continuation, .{}));
    try std.testing.expectEqual(history_import.SealAnswer.sealed, try storage.sealHistoryImport(1, 0, .{}));
    try std.testing.expectEqual(first.turn_id, (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding.turn_id);

    // Input waiting for an open Turn waits.
    const open = try configure(&storage, "import-open");
    try store_testing.submitTestMessage(&storage, &tmp, "import-open-first", "import-open-first", open.slice(), "first");
    const opened = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
    try store_testing.submitTestMessage(&storage, &tmp, "import-open-second", "import-open-second", open.slice(), "second");
    try fixtures.settleMessagesForTesting(&storage, &tmp, opened, 1, false, null);
    try markImporting(&storage, 2, open.slice());
    try std.testing.expectEqual(null, try storage.admitModelAttempt(.open_turn_message, .{}));
    try std.testing.expectEqual(history_import.SealAnswer.sealed, try storage.sealHistoryImport(2, 0, .{}));
    try std.testing.expectEqual(opened.turn_id, (try storage.admitModelAttempt(.open_turn_message, .{})).?.permit.binding.turn_id);
}

test "no model call starts in a Session while its import runs" {
    try store_testing.forEachEngine(noModelCallStartsWhileImporting);
}

fn noRetryStartsWhileImporting(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;

    const retried = try configure(&storage, "import-retry");
    try store_testing.submitTestMessage(&storage, &tmp, "import-retry-input", "import-retry-input", retried.slice(), "retry me");
    const failed = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
    const policy: retry_policy.Input = .{ .waits_ms = .{ 1, 1, 1 }, .retry_after_ms = null, .retry_after_deadline_ms = std.math.maxInt(i64) };
    try storage.settleModelAttemptFailure(failed, .{ .uncorrelated = "provider_temporary_http_429" }, .{ .retryable = policy }, .{});
    try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=1 WHERE operation_id=?1", .{failed.operation_id});
    try markImporting(&storage, 1, retried.slice());
    try std.testing.expectEqual(null, try fixtures.admitRetryForTesting(&storage));
    try std.testing.expectEqual(history_import.SealAnswer.sealed, try storage.sealHistoryImport(1, 0, .{}));
    try std.testing.expectEqual(failed.operation_id, (try fixtures.admitRetryForTesting(&storage)).?.permit.binding.operation_id);
}

test "no model call is retried in a Session while its import runs" {
    try store_testing.forEachEngine(noRetryStartsWhileImporting);
}

fn importedMessage(tmp: *std.testing.TmpDir, name: []const u8, key: []const u8, session: []const u8, text: []const u8) !wire_request.MessageCommand {
    const file = try tmp.dir.createFile(std.testing.io, name, .{ .read = true });
    try file.writeStreamingAll(std.testing.io, text);
    try file.sync(std.testing.io);
    return store_testing.completeMessage(key, session, file, text);
}

/// One item of import `import_id`, by the ordinal that names its step.
fn stepAt(import_id: u64, ordinal: u64) history_import.Step {
    return .{ .import_id = import_id, .ordinal = ordinal };
}

fn landedCount(storage: *Store, session: []const u8) !u64 {
    return (try begun(try storage.beginHistoryImport(session, source, 1, .{}))).next_ordinal;
}

fn userItemsLandInOrderOnce(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configure(&storage, "import-user");
    const import = try begun(try storage.beginHistoryImport(session.slice(), source, 1, .{}));
    const first: history_import.Step = .{ .import_id = import.import_id, .ordinal = 0 };
    var key: [history_import.Step.max_key_bytes]u8 = undefined;

    var item = try importedMessage(&tmp, "import-user-0", first.key(&key), session.slice(), "hello");
    defer item.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect((try storage.appendImportedMessage(&item, null, first, .{})) == .accepted);
    try std.testing.expectEqual(@as(u64, 1), try landedCount(&storage, session.slice()));

    // The same item again replays: nothing lands twice.
    try std.testing.expect((try storage.appendImportedMessage(&item, null, first, .{})) == .accepted);
    try std.testing.expectEqual(@as(u64, 1), try landedCount(&storage, session.slice()));

    // An item out of order, or keyed as something else, is refused.
    const third: history_import.Step = .{ .import_id = import.import_id, .ordinal = 2 };
    var gap = try importedMessage(&tmp, "import-user-2", third.key(&key), session.slice(), "later");
    defer gap.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expectEqual(protocol.MessageRejection.session_importing, (try storage.appendImportedMessage(&gap, null, third, .{})).rejected.code);
    const second: history_import.Step = .{ .import_id = import.import_id, .ordinal = 1 };
    var miskeyed = try importedMessage(&tmp, "import-user-x", "import-user-x", session.slice(), "other");
    defer miskeyed.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expectEqual(protocol.MessageRejection.session_importing, (try storage.appendImportedMessage(&miskeyed, null, second, .{})).rejected.code);
    try std.testing.expectEqual(@as(u64, 1), try landedCount(&storage, session.slice()));

    // A refused item lands once it is next: its refusal was not saved under its key.
    var next = try importedMessage(&tmp, "import-user-1", second.key(&key), session.slice(), "next");
    defer next.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect((try storage.appendImportedMessage(&next, null, second, .{})) == .accepted);
    try std.testing.expect((try storage.appendImportedMessage(&gap, null, third, .{})) == .accepted);
    try std.testing.expectEqual(@as(u64, 3), try landedCount(&storage, session.slice()));

    // Once sealed, the import takes no more items.
    try std.testing.expectEqual(history_import.SealAnswer.sealed, try storage.sealHistoryImport(import.import_id, 3, .{}));
    const fourth: history_import.Step = .{ .import_id = import.import_id, .ordinal = 3 };
    var late = try importedMessage(&tmp, "import-user-3", fourth.key(&key), session.slice(), "late");
    defer late.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expectEqual(protocol.MessageRejection.session_importing, (try storage.appendImportedMessage(&late, null, fourth, .{})).rejected.code);
    try std.testing.expect(!storage.isFenced());
}

test "user items of an import land in order, once each, only while it is open" {
    try store_testing.forEachEngine(userItemsLandInOrderOnce);
}

fn importedInstructions(key: []const u8, session: []const u8, text: []const u8) !wire_request.ConfigureCommand {
    var command: wire_request.ConfigureCommand = .{};
    try command.key.set(key);
    try command.session.set(session);
    command.configuration.instructions = .{ .state = .value, .borrowed = text.ptr, .length = text.len, .digest = protocol.contentDigest(text) };
    return command;
}

/// Whether `text` is the system prompt the Session holds, by the content its head revision names.
fn holdsInstructions(storage: *Store, session: []const u8, text: []const u8) !bool {
    return 1 == try store_testing.queryU64(
        storage,
        "SELECT EXISTS(SELECT 1 FROM session s JOIN content c ON c.content_id=s.instructions_content_id WHERE s.session_ref=?1 AND c.digest=?2 AND c.byte_length=?3)",
        .{ session, store_testing.Blob{ .bytes = &protocol.contentDigest(text) }, text.len },
    );
}

/// How many entries of the Turn `turn` opened give the model `text` as its instructions.
fn projectedInstructions(storage: *Store, session: []const u8, turn: u64, text: []const u8) !u64 {
    return store_testing.queryU64(
        storage,
        "SELECT count(*) FROM conversation_entry e JOIN content c ON c.content_id=e.content_id WHERE e.session_ref=?1 AND e.entry_kind=2 AND e.turn_id=?2 AND c.digest=?3",
        .{ session, turn, store_testing.Blob{ .bytes = &protocol.contentDigest(text) } },
    );
}

fn revisionCount(storage: *Store, session: []const u8) !u64 {
    return store_testing.queryU64(storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1", .{session});
}

fn instructionItemsLandAsRevisions(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const tools = try importedSet(&storage);
    const session = try configure(&storage, "import-instructions");
    const s = session.slice();
    const import = try begun(try storage.beginHistoryImport(s, source, 1, .{}));
    const id = import.import_id;
    var key: [history_import.Step.max_key_bytes]u8 = undefined;
    // An instructions item is the Session's next instructions revision, and counts one item.
    var first = try importedInstructions(stepAt(id, 0).key(&key), s, "be brief");
    try std.testing.expect(try storage.configureImported(&first, stepAt(id, 0), .{}) == .accepted);
    try std.testing.expectEqual(@as(u64, 1), try landedCount(&storage, s));
    try std.testing.expect(try holdsInstructions(&storage, s, "be brief"));
    const revisions = try revisionCount(&storage, s);

    // The same item again replays: no second revision, and the count stays where it is.
    try std.testing.expect(try storage.configureImported(&first, stepAt(id, 0), .{}) == .accepted);
    try std.testing.expectEqual(revisions, try revisionCount(&storage, s));
    try std.testing.expectEqual(@as(u64, 1), try landedCount(&storage, s));

    // An item out of order, or keyed as something else, is refused; its refusal saves nothing.
    var second = try importedInstructions(stepAt(id, 2).key(&key), s, "be bold");
    try std.testing.expectEqual(protocol.ConfigurationRejection.session_importing, (try storage.configureImported(&second, stepAt(id, 2), .{})).rejected.code);
    var miskeyed = try importedInstructions("import-instructions-x", s, "be bold");
    try std.testing.expectEqual(protocol.ConfigurationRejection.session_importing, (try storage.configureImported(&miskeyed, stepAt(id, 1), .{})).rejected.code);

    // An ordinary configure waits for the seal: only the import's own next item configures it.
    var live = try importedInstructions("import-instructions-live", s, "mine");
    try std.testing.expectEqual(protocol.ConfigurationRejection.session_importing, (try storage.configure(&live, .{})).rejected.code);
    try std.testing.expectEqual(revisions, try revisionCount(&storage, s));
    try std.testing.expect(try holdsInstructions(&storage, s, "be brief"));

    // A question, then a second instructions item: the last one landed is what the Session holds.
    var question = try importedMessage(&tmp, "import-instructions-1", stepAt(id, 1).key(&key), s, "and now?");
    defer question.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect((try storage.appendImportedMessage(&question, null, stepAt(id, 1), .{})) == .accepted);
    try std.testing.expect(try storage.configureImported(&second, stepAt(id, 2), .{}) == .accepted);
    try std.testing.expect(try holdsInstructions(&storage, s, "be bold"));
    try std.testing.expectEqual(@as(u64, 3), try landedCount(&storage, s));
    // Each item is an ordinary instructions change, so the chat says where the prompt changed.
    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, store_testing.session_changes ++ "SELECT count(*) FROM session_change WHERE session_ref=?1 AND field='instructions'", .{s}));

    // The next assistant item opens over both revisions, so the model reads each of them where
    // the source's model read it.
    const opened = (try storage.openImportedOperation(s, stepAt(id, 3), tools, .{})).opened;
    try std.testing.expectEqual(@as(u64, 1), try projectedInstructions(&storage, s, opened.turn_id, "be brief"));
    try std.testing.expectEqual(@as(u64, 1), try projectedInstructions(&storage, s, opened.turn_id, "be bold"));
    try store_testing.settleImportedAnswerForTesting(&storage, &tmp, opened, "import-instructions-answer", &.{.{ .encoded = "hi", .decoded = "hi" }}, importedItem(s, id, 3, 0));
    try std.testing.expectEqual(@as(u64, 4), try landedCount(&storage, s));

    // Once sealed, the Session takes an ordinary configure again. The refused one keeps its
    // answer, as every refused command key does, so a caller sends a new one.
    try std.testing.expectEqual(history_import.SealAnswer.sealed, try storage.sealHistoryImport(id, 4, .{}));
    const replayed = try storage.configure(&live, .{});
    try std.testing.expectEqual(protocol.ConfigurationRejection.session_importing, replayed.rejected.code);
    try std.testing.expect(replayed.rejected.replayed);
    var later = try importedInstructions("import-instructions-later", s, "mine");
    try std.testing.expect(try storage.configure(&later, .{}) == .accepted);
    try std.testing.expect(try holdsInstructions(&storage, s, "mine"));
    try std.testing.expect(!storage.isFenced());
}

test "instructions items of an import land as its Session's own revisions, and ordinary configure waits for the seal" {
    try store_testing.forEachEngine(instructionItemsLandAsRevisions);
}

fn importedSet(storage: *Store) !u64 {
    const record: tool_record.Record = .{ .name = "read_file", .owner = .imported };
    const set: tool_record.HostToolSet = .{ .records = &.{record}, .digests = &.{tool_record.recordDigest(&record)} };
    const saved = try opening.saveImportedToolSet(storage, &set);
    try std.testing.expectEqual(saved, try opening.saveImportedToolSet(storage, &set));
    return saved;
}

fn assistantItemsOpenOneOperation(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const tools = try importedSet(&storage);

    // An assistant item with nothing before it has nothing to answer.
    const empty = try configure(&storage, "import-open-empty");
    const bare = try begun(try storage.beginHistoryImport(empty.slice(), .{ .system = "pi-durable", .version = pi_durable_release, .id = "maps/empty" }, 1, .{}));
    try std.testing.expectEqual(import_open.Answer{ .refused = .nothing_to_answer }, try storage.openImportedOperation(empty.slice(), .{ .import_id = bare.import_id, .ordinal = 0 }, tools, .{}));

    const session = try configure(&storage, "import-open");
    const import = try begun(try storage.beginHistoryImport(session.slice(), source, 1, .{}));
    const question: history_import.Step = .{ .import_id = import.import_id, .ordinal = 0 };
    var key: [history_import.Step.max_key_bytes]u8 = undefined;
    var item = try importedMessage(&tmp, "import-open-0", question.key(&key), session.slice(), "hello");
    defer item.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect((try storage.appendImportedMessage(&item, null, question, .{})) == .accepted);

    // Only the next item opens, once: the same item again finds the Operation a crash would leave.
    const answer: history_import.Step = .{ .import_id = import.import_id, .ordinal = 1 };
    try std.testing.expectEqual(import_open.Answer{ .refused = .not_next }, try storage.openImportedOperation(session.slice(), .{ .import_id = import.import_id, .ordinal = 2 }, tools, .{}));
    const opened = (try storage.openImportedOperation(session.slice(), answer, tools, .{})).opened;
    try std.testing.expectEqual(@as(u64, 1), opened.attempt_ordinal);
    try std.testing.expectEqual(import_open.Answer{ .opened = opened }, try storage.openImportedOperation(session.slice(), answer, tools, .{}));

    // The Operation took the queued Message and offers the imported records; the scheduler leaves it alone.
    try std.testing.expect((try storage.admitModelAttempt(.message, .{})) == null);
    try std.testing.expect((try fixtures.admitRetryForTesting(&storage)) == null);
    try std.testing.expectEqual(tools, try store_testing.queryU64(&storage, "SELECT tool_set_id FROM model_call WHERE operation_id=?1", .{opened.operation_id}));
    try std.testing.expectEqual(opened.turn_id, try store_testing.queryU64(&storage, "SELECT turn_id FROM admission WHERE session_ref=?1", .{session.slice()}));
    try std.testing.expect(!storage.isFenced());
}

test "an imported assistant item opens one Operation over the queued input, only as the next item" {
    try store_testing.forEachEngine(assistantItemsOpenOneOperation);
}

/// Stands in for an imported item's settlement: resolves the Operation as `resolution`, marks the
/// Turn a tool continuation when `continues`, and counts the item.
fn settleImportedForTesting(storage: *Store, opened: store_core.AttemptBinding, resolution: []const u8, continues: bool, import_id: u64, landed: u64) !void {
    try store_testing.exec(storage, "UPDATE model_call SET resolution_code=?2,retry_due_at_ms=NULL,attempt_at=NULL,resolved_at=1 WHERE operation_id=?1", .{ opened.operation_id, resolution });
    try store_testing.exec(storage, "UPDATE turn SET continuation_operation_id=CASE WHEN ?2=1 THEN operation_id ELSE NULL END WHERE turn_id=?1", .{ opened.turn_id, @as(u64, @intFromBool(continues)) });
    try store_testing.exec(storage, "UPDATE session SET import_next_ordinal=?2 WHERE import_id=?1", .{ import_id, landed });
}

fn latestAdmission(storage: *Store, session: []const u8) !u64 {
    return store_testing.queryU64(storage, "SELECT max(admission_id) FROM admission WHERE session_ref=?1", .{session});
}

fn assistantItemsContinueOnlyContinuableTurns(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const tools = try importedSet(&storage);
    const session = try configure(&storage, "import-turn");
    const import = try begun(try storage.beginHistoryImport(session.slice(), source, 1, .{}));
    var key: [history_import.Step.max_key_bytes]u8 = undefined;
    var question = try importedMessage(&tmp, "import-turn-0", stepAt(import.import_id, 0).key(&key), session.slice(), "hello");
    defer question.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect((try storage.appendImportedMessage(&question, null, stepAt(import.import_id, 0), .{})) == .accepted);

    // Only a set of imported records offers an imported Operation's tools.
    const live_tools = try store_testing.queryU64(&storage, "SELECT tool_set_id FROM session WHERE session_ref=?1", .{session.slice()});
    try std.testing.expectEqual(import_open.Answer{ .refused = .tools_not_imported }, try storage.openImportedOperation(session.slice(), stepAt(import.import_id, 1), live_tools, .{}));
    try std.testing.expectEqual(import_open.Answer{ .refused = .tools_not_imported }, try storage.openImportedOperation(session.slice(), stepAt(import.import_id, 1), tools + 1000, .{}));

    const first = (try storage.openImportedOperation(session.slice(), stepAt(import.import_id, 1), tools, .{})).opened;
    try settleImportedForTesting(&storage, first, "tool_proposals", false, import.import_id, 2);

    // Calls without results keep the Turn from another Operation, with or without queued input.
    try std.testing.expectEqual(import_open.Answer{ .refused = .nothing_to_answer }, try storage.openImportedOperation(session.slice(), stepAt(import.import_id, 2), tools, .{}));
    var follow_up = try importedMessage(&tmp, "import-turn-2", stepAt(import.import_id, 2).key(&key), session.slice(), "and then?");
    defer follow_up.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect((try storage.appendImportedMessage(&follow_up, null, stepAt(import.import_id, 2), .{})) == .accepted);
    const queued = try latestAdmission(&storage, session.slice());
    try std.testing.expectEqual(import_open.Answer{ .refused = .nothing_to_answer }, try storage.openImportedOperation(session.slice(), stepAt(import.import_id, 3), tools, .{}));

    // Once the Turn may continue, queued input joins it: the Operation binds exactly that input.
    try settleImportedForTesting(&storage, first, "answer", true, import.import_id, 3);
    const second = (try storage.openImportedOperation(session.slice(), stepAt(import.import_id, 3), tools, .{})).opened;
    try std.testing.expectEqual(first.turn_id, second.turn_id);
    try std.testing.expect(second.operation_id != first.operation_id);
    try std.testing.expectEqual(first.turn_id, try store_testing.queryU64(&storage, "SELECT turn_id FROM admission WHERE admission_id=?1", .{queued}));
    try std.testing.expectEqual(queued, try store_testing.queryU64(&storage, "SELECT input_cutoff FROM turn WHERE turn_id=?1", .{first.turn_id}));
    // A crash before its settlement finds the same Operation again.
    try std.testing.expectEqual(import_open.Answer{ .opened = second }, try storage.openImportedOperation(session.slice(), stepAt(import.import_id, 3), tools, .{}));

    // With nothing queued, a tool continuation takes the next Operation and binds no input.
    try settleImportedForTesting(&storage, second, "answer", true, import.import_id, 4);
    const third = (try storage.openImportedOperation(session.slice(), stepAt(import.import_id, 4), tools, .{})).opened;
    try std.testing.expectEqual(first.turn_id, third.turn_id);
    try std.testing.expectEqual(queued, try store_testing.queryU64(&storage, "SELECT input_cutoff FROM turn WHERE turn_id=?1", .{first.turn_id}));
    try std.testing.expectEqual(@as(u64, 3), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE turn_id=?1", .{first.turn_id}));
    try std.testing.expectEqual(queued, try latestAdmission(&storage, session.slice()));
    try std.testing.expect(!storage.isFenced());
}

test "an imported assistant item continues an open Turn only where a live Operation could" {
    try store_testing.forEachEngine(assistantItemsContinueOnlyContinuableTurns);
}

fn importedItem(session: []const u8, import_id: u64, ordinal: u64, dropped_reasoning: u64) model_settlement.ImportedItem {
    return .{ .session = session, .step = .{ .import_id = import_id, .ordinal = ordinal }, .dropped_reasoning = dropped_reasoning };
}

fn assistantItemsSettleOnceCounted(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const tools = try importedSet(&storage);
    var key: [history_import.Step.max_key_bytes]u8 = undefined;

    // An answer completes its Turn, marked imported, and counts the item.
    const answered = try configure(&storage, "import-settle-answer");
    const quiet = try begun(try storage.beginHistoryImport(answered.slice(), .{ .system = "pi-durable", .version = pi_durable_release, .id = "maps/answer" }, 1, .{}));
    const asked: history_import.Step = .{ .import_id = quiet.import_id, .ordinal = 0 };
    var question = try importedMessage(&tmp, "import-settle-0", asked.key(&key), answered.slice(), "hello");
    defer question.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect((try storage.appendImportedMessage(&question, null, asked, .{})) == .accepted);
    const answer = (try storage.openImportedOperation(answered.slice(), .{ .import_id = quiet.import_id, .ordinal = 1 }, tools, .{})).opened;
    try store_testing.settleImportedAnswerForTesting(&storage, &tmp, answer, "import-settle-answer", &.{.{ .encoded = "hi", .decoded = "hi" }}, importedItem(answered.slice(), quiet.import_id, 1, 2));
    try std.testing.expect(try store_testing.turnEndedForTesting(&storage, answer.turn_id, "completed"));
    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT import_next_ordinal FROM session WHERE import_id=?1", .{quiet.import_id}));
    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT import_dropped_reasoning FROM session WHERE import_id=?1", .{quiet.import_id}));
    try std.testing.expectEqual(quiet.import_id, try store_testing.queryU64(&storage, "SELECT s.import_id FROM turn t JOIN session s ON s.session_ref=t.session_ref WHERE t.turn_id=?1 AND t.imported=1", .{answer.turn_id}));
    // Settled once: the same item again finds no Operation in flight.
    try std.testing.expectError(error.StaleAttemptBinding, store_testing.settleImportedAnswerForTesting(&storage, &tmp, answer, "import-settle-again", &.{.{ .encoded = "hi", .decoded = "hi" }}, importedItem(answered.slice(), quiet.import_id, 1, 0)));
    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT import_next_ordinal FROM session WHERE import_id=?1", .{quiet.import_id}));

    // Calls to imported tools are recorded as authorized Actions that nothing runs or asks about.
    const session = try configure(&storage, "import-settle-calls");
    const import = try begun(try storage.beginHistoryImport(session.slice(), source, 1, .{}));
    const first: history_import.Step = .{ .import_id = import.import_id, .ordinal = 0 };
    var request = try importedMessage(&tmp, "import-calls-0", first.key(&key), session.slice(), "read it");
    defer request.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect((try storage.appendImportedMessage(&request, null, first, .{})) == .accepted);
    const opened = (try storage.openImportedOperation(session.slice(), .{ .import_id = import.import_id, .ordinal = 1 }, tools, .{})).opened;
    // Even where the Session asks before every call.
    try store_testing.exec(&storage, "UPDATE session SET permission_mode=0 WHERE session_ref=?1", .{session.slice()});
    const calls = [_]fixtures.TestingCall{.{
        .item_id = "item-1",
        .name = "read_file",
        .encoded_call_id = "call-1",
        .decoded_call_id = "call-1",
        .encoded_arguments = "{\\\"path\\\":\\\"notes.md\\\"}",
        .decoded_arguments = "{\"path\":\"notes.md\"}",
    }};
    // Only as the import's next item, in its own Session, and never as a live Operation.
    try std.testing.expectError(error.StaleAttemptBinding, fixtures.settleCallsForTesting(&storage, &tmp, opened, "import-calls-live", &calls));
    try std.testing.expectError(error.StaleAttemptBinding, fixtures.settleImportedCallsForTesting(&storage, &tmp, opened, "import-calls-late", &calls, importedItem(session.slice(), import.import_id, 2, 0)));
    try std.testing.expectError(error.StaleAttemptBinding, fixtures.settleImportedCallsForTesting(&storage, &tmp, opened, "import-calls-elsewhere", &calls, importedItem(answered.slice(), import.import_id, 1, 0)));
    try std.testing.expectEqual(@as(u64, 1), try landedCount(&storage, session.slice()));
    // Its call waits for its result, so the item is not counted yet; what the Host dropped from it is.
    try fixtures.settleImportedCallsForTesting(&storage, &tmp, opened, "import-calls", &calls, importedItem(session.slice(), import.import_id, 1, 3));
    try std.testing.expectEqual(@as(u64, 1), try landedCount(&storage, session.slice()));
    try std.testing.expectEqual(@as(u64, 3), try store_testing.queryU64(&storage, "SELECT import_dropped_reasoning FROM session WHERE import_id=?1", .{import.import_id}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE operation_id=?1 AND call_ordinal IS NOT NULL AND rejection_code IS NULL", .{opened.operation_id}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE parent_operation_id=?1 AND authorized=1", .{opened.operation_id}));
    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_link WHERE target_ref=?1", .{session.slice()}));
    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE app_wait_ms IS NOT NULL", .{}));
    try std.testing.expect((try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })) == null);
    try std.testing.expect((try storage.admitModelAttempt(.tool_continuation, .{})) == null);
    // Its call reads back with a line: the tool's name.
    const page = try store_core.activityPageForTesting(&storage, .{ .session = session });
    const lines = page.aggregates.?.call_activity;
    try std.testing.expectEqual(@as(usize, 1), lines.count);
    try std.testing.expectEqualStrings("read_file", lines.entries[0].presentation.line.?.words.slice());
    // Its calls have no results yet, so the item re-sent after a crash opens no second Operation.
    try std.testing.expectEqual(import_open.Answer{ .refused = .nothing_to_answer }, try storage.openImportedOperation(session.slice(), .{ .import_id = import.import_id, .ordinal = 1 }, tools, .{}));
    try std.testing.expect(!storage.isFenced());
}

test "an imported assistant item settles once, as the next item, and its calls never run" {
    try store_testing.forEachEngine(assistantItemsSettleOnceCounted);
}

fn resolve(storage: *Store, session: []const u8, import_id: u64, ordinal: u64, call_id: []const u8, recorded: Store.ImportedResult) !import_result.Answer {
    return storage.resolveImportedCall(session, .{ .import_id = import_id, .ordinal = ordinal }, call_id, recorded, .{});
}

fn toolResultsResolveImportedCalls(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const tools = try importedSet(&storage);
    const session = try configure(&storage, "import-result");
    const import = try begun(try storage.beginHistoryImport(session.slice(), source, 1, .{}));
    const id = import.import_id;
    const first: history_import.Step = .{ .import_id = id, .ordinal = 0 };
    var key: [history_import.Step.max_key_bytes]u8 = undefined;
    var request = try importedMessage(&tmp, "import-result-0", first.key(&key), session.slice(), "read them");
    defer request.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect((try storage.appendImportedMessage(&request, null, first, .{})) == .accepted);
    const opened = (try storage.openImportedOperation(session.slice(), .{ .import_id = id, .ordinal = 1 }, tools, .{})).opened;
    const calls = [_]fixtures.TestingCall{
        .{ .item_id = "item-1", .name = "read_file", .encoded_call_id = "call-1", .decoded_call_id = "call-1", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        .{ .item_id = "item-2", .name = "read_file", .encoded_call_id = "call-2", .decoded_call_id = "call-2", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        .{ .item_id = "item-3", .name = "read_file", .encoded_call_id = "call-3", .decoded_call_id = "call-3", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    };
    const s = session.slice();
    // The item's opening, settlement and results all land at its step, which stays next until its last result.
    try std.testing.expectEqual(@as(u64, 1), try landedCount(&storage, s));
    try fixtures.settleImportedCallsForTesting(&storage, &tmp, opened, "import-result-calls", &calls, importedItem(s, id, 1, 0));
    try std.testing.expectEqual(@as(u64, 1), try landedCount(&storage, s));

    // A result lands only at its item's step, on an unresolved imported call of its Session; a refusal saves nothing.
    try std.testing.expectEqual(import_result.Answer{ .refused = .not_next }, try resolve(&storage, s, id, 2, "call-2", .{ .failed = .{ .text = "no such file" } }));
    try std.testing.expectEqual(import_result.Answer{ .refused = .unknown_call }, try resolve(&storage, s, id, 1, "call-9", .{ .succeeded = .{ .text = "notes" } }));
    try std.testing.expectEqual(@as(u64, 1), try landedCount(&storage, s));

    try std.testing.expectEqual(import_result.Answer.resolved, try resolve(&storage, s, id, 1, "call-1", .{ .succeeded = .{ .text = "notes" } }));
    try std.testing.expectEqual(@as(u64, 1), try landedCount(&storage, s));
    // The item re-sent after a crash: its opening finds the Turn waiting on calls, and a result that landed finds its call resolved.
    try std.testing.expectEqual(import_open.Answer{ .refused = .nothing_to_answer }, try storage.openImportedOperation(s, .{ .import_id = id, .ordinal = 1 }, tools, .{}));
    try std.testing.expectEqual(import_result.Answer{ .refused = .unknown_call }, try resolve(&storage, s, id, 1, "call-1", .{ .succeeded = .{ .text = "notes" } }));

    // A lost result counts a lost call though the item goes on; the last call's result counts the item.
    try std.testing.expectEqual(import_result.Answer.resolved, try resolve(&storage, s, id, 1, "call-3", .lost));
    try std.testing.expectEqual(@as(u64, 1), try landedCount(&storage, s));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT import_lost_calls FROM session WHERE import_id=?1", .{id}));
    try std.testing.expectEqual(import_result.Answer.resolved, try resolve(&storage, s, id, 1, "call-2", .{ .failed = .{ .text = "no such file" } }));
    try std.testing.expectEqual(@as(u64, 2), try landedCount(&storage, s));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT import_lost_calls FROM session WHERE import_id=?1", .{id}));
    try std.testing.expectEqual(import_result.Answer{ .refused = .not_next }, try resolve(&storage, s, id, 1, "call-2", .{ .failed = .{ .text = "no such file" } }));

    // Each call reads back with its outcome and the text its result recorded: a lost call's is the imported runner's.
    const page = try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = .initOne(.tool_result) });
    const expected = [_]struct { code: tool_presentation.ToolPresentation.Code, text: []const u8 }{
        .{ .code = .succeeded, .text = "notes" },
        .{ .code = .failed, .text = "no such file" },
        .{ .code = .indeterminate, .text = tool_record.Runner.imported.indeterminateText() },
    };
    try std.testing.expectEqual(expected.len, page.count);
    for (expected, page.items[0..page.count]) |want, item| {
        const result = item.value.tool_result;
        try std.testing.expectEqual(want.code, result.presentation.code);
        const content = result.content.value.text;
        try std.testing.expectEqual(want.text.len, content.length);
        try std.testing.expectEqualSlices(u8, &content_string.digest(want.text), &content.digest);
    }

    // Every call has its result, so the Turn continues: the next assistant item opens in it. Nothing ran any call.
    const next = (try storage.openImportedOperation(s, .{ .import_id = id, .ordinal = 2 }, tools, .{})).opened;
    try std.testing.expectEqual(opened.turn_id, next.turn_id);
    try std.testing.expect((try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })) == null);
    try std.testing.expect(!storage.isFenced());
}

test "an imported tool result resolves its call once at its item step, and the last result counts the item" {
    try store_testing.forEachEngine(toolResultsResolveImportedCalls);
}

/// What an imported input's parts read back as, so the assertions name the parts and not the rows.
const ExpectedPart = struct { bytes: []const u8, image: ?input_media.Metadata = null };

/// The parts `owner` holds, read through the door every reader of a part list uses, so an imported
/// Message and an imported result are checked the same way.
fn expectParts(storage: *Store, session: []const u8, owner: content_value.Owner, expected: []const ExpectedPart) !void {
    var owner_session: protocol.Bounded(protocol.max_session_bytes) = .{};
    try owner_session.set(session);
    var reader = try public_parts.Reader.init(owner_session, owner);
    defer reader.deinit();
    var ordinal: u32 = 0;
    var certified = false;
    while (true) switch (try storage.readPublicParts(&reader)) {
        .pending => {},
        .certified => |value| {
            try std.testing.expect(std.meta.eql(owner, value.owner));
            certified = true;
        },
        .part => |part| {
            const want = expected[ordinal];
            try std.testing.expectEqual(ordinal, part.ordinal);
            try std.testing.expectEqual(@as(u64, want.bytes.len), part.reference.length);
            try std.testing.expectEqualSlices(u8, &content_string.digest(want.bytes), &part.reference.digest);
            if (want.image) |media| {
                try std.testing.expectEqual(media, part.kind.image.media);
                try std.testing.expectEqual(@as(?input_parts.Name, null), part.kind.image.name);
            } else try std.testing.expect(part.kind == .text);
            ordinal += 1;
        },
        .done => break,
    };
    try std.testing.expect(certified);
    try std.testing.expectEqual(expected.len, ordinal);
}

fn importedResultsHoldTheirImages(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const tools = try importedSet(&storage);
    const session = try configure(&storage, "import-result-image");
    const s = session.slice();
    const import = try begun(try storage.beginHistoryImport(s, source, 1, .{}));
    const id = import.import_id;
    const first: history_import.Step = .{ .import_id = id, .ordinal = 0 };
    var key: [history_import.Step.max_key_bytes]u8 = undefined;
    var request = try importedMessage(&tmp, "import-image-0", first.key(&key), s, "show me");
    defer request.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect((try storage.appendImportedMessage(&request, null, first, .{})) == .accepted);
    const opened = (try storage.openImportedOperation(s, .{ .import_id = id, .ordinal = 1 }, tools, .{})).opened;
    const calls = [_]fixtures.TestingCall{
        .{ .item_id = "item-1", .name = "read_file", .encoded_call_id = "call-1", .decoded_call_id = "call-1", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    };
    try fixtures.settleImportedCallsForTesting(&storage, &tmp, opened, "import-image-calls", &calls, importedItem(s, id, 1, 0));

    // The result the source recorded is one text part and one image, as a live result's parts are.
    var used: std.atomic.Value(u64) = .init(0);
    var capture: InputCapture = undefined;
    const recorded = [_]store_testing.MessagePart{
        .{ .bytes = "look" },
        .{ .bytes = png, .kind = .{ .image = .{ .assertion = .png } } },
    };
    const loan = try store_testing.captureTestParts(&tmp, &capture, &used, &recorded);
    defer capture.close();
    try std.testing.expectEqual(import_result.Answer.resolved, try resolve(&storage, s, id, 1, "call-1", .{ .succeeded = .{ .parts = loan } }));
    // Its result was the item's last, so the item is counted and the Turn may continue.
    try std.testing.expectEqual(@as(u64, 2), try landedCount(&storage, s));

    const action_id = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1", .{opened.operation_id});
    const content_id = try store_testing.queryU64(&storage, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1", .{action_id});
    // One part-list content row, one content_part row per part: the rows a native result writes.
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT form FROM content WHERE content_id=?1", .{content_id}));
    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM content_part WHERE content_id=?1", .{content_id}));

    // The feed reads it back as a part list its own Action owns, and the parts keep their identities.
    const page = try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = .initOne(.tool_result) });
    try std.testing.expectEqual(@as(usize, 1), page.count);
    const value = page.items[0].value.tool_result.content.value;
    try std.testing.expectEqualDeep(content_value.Owner{ .action = action_id }, value.parts.owner);
    try expectParts(&storage, s, .{ .action = action_id }, &.{
        .{ .bytes = "look" },
        .{ .bytes = png, .image = .{ .format = .png, .width = 1, .height = 1 } },
    });
    try std.testing.expect(!storage.isFenced());
}

test "an imported tool result keeps its images, stored as a live result's parts are" {
    try store_testing.forEachEngine(importedResultsHoldTheirImages);
}

fn importedMessagesHoldTheirImages(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const tools = try importedSet(&storage);
    const session = try configure(&storage, "import-message-image");
    const s = session.slice();
    const import = try begun(try storage.beginHistoryImport(s, source, 1, .{}));
    const first: history_import.Step = .{ .import_id = import.import_id, .ordinal = 0 };
    var key: [history_import.Step.max_key_bytes]u8 = undefined;
    var command: wire_request.MessageCommand = .{};
    try command.key.set(first.key(&key));
    try command.session.set(s);

    // The item the source recorded was only an image, so the Message carries no text value at all.
    var used: std.atomic.Value(u64) = .init(0);
    var capture: InputCapture = undefined;
    const pictured = [_]store_testing.MessagePart{.{ .bytes = png, .kind = .{ .image = .{ .assertion = .png } } }};
    const loan = try store_testing.captureTestParts(&tmp, &capture, &used, &pictured);
    defer capture.close();
    try std.testing.expect((try storage.appendImportedMessage(&command, loan, first, .{})) == .accepted);
    try std.testing.expectEqual(@as(u64, 1), try landedCount(&storage, s));

    // The same item again replays the Message its step already keyed: nothing lands twice.
    try std.testing.expect((try storage.appendImportedMessage(&command, loan, first, .{})).accepted.replayed);
    try std.testing.expectEqual(@as(u64, 1), try landedCount(&storage, s));

    // One part-list content row, one content_part row per part: the rows a native Message writes.
    const admission_id = try latestAdmission(&storage, s);
    const content_id = try store_testing.queryU64(&storage, "SELECT content_id FROM admission WHERE admission_id=?1", .{admission_id});
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT form FROM content WHERE content_id=?1", .{content_id}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM content_part WHERE content_id=?1", .{content_id}));

    // Another part list under the same step is other input under a key that landed: a conflict,
    // as another text under a landed step is, and the Message it already holds stands.
    var other_capture: InputCapture = undefined;
    const other = [_]store_testing.MessagePart{ .{ .bytes = "look" }, .{ .bytes = png, .kind = .{ .image = .{ .assertion = .png } } } };
    const other_loan = try store_testing.captureTestParts(&tmp, &other_capture, &used, &other);
    defer other_capture.close();
    try std.testing.expect((try storage.appendImportedMessage(&command, other_loan, first, .{})) == .conflict);
    try std.testing.expectEqual(@as(u64, 1), try landedCount(&storage, s));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM content_part WHERE content_id=?1", .{content_id}));

    // The next item's Operation projects the Message into the history, where the feed reads it
    // back as a part list its own Message owns, and the image keeps the identity it was captured
    // with.
    _ = (try storage.openImportedOperation(s, .{ .import_id = import.import_id, .ordinal = 1 }, tools, .{})).opened;
    const page = try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = .initOne(.user) });
    try std.testing.expectEqual(@as(usize, 1), page.count);
    const message = page.items[0].value.user;
    try std.testing.expectEqualStrings(first.key(&key), message.key.slice());
    try std.testing.expectEqualDeep(content_value.Owner{ .message = admission_id }, message.content.value.parts.owner);
    try expectParts(&storage, s, .{ .message = admission_id }, &.{.{ .bytes = png, .image = .{ .format = .png, .width = 1, .height = 1 } }});
    try std.testing.expect(!storage.isFenced());
}

test "an imported user Message keeps its images, stored as a live Message's parts are" {
    try store_testing.forEachEngine(importedMessagesHoldTheirImages);
}

fn rejectedCallsLeaveNothingToWaitOn(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const tools = try importedSet(&storage);
    var key: [history_import.Step.max_key_bytes]u8 = undefined;
    const rejected: fixtures.TestingCall = .{ .item_id = "item-r", .name = "write_file", .encoded_call_id = "call-r", .decoded_call_id = "call-r", .encoded_arguments = "{}", .decoded_arguments = "{}" };
    const also_rejected: fixtures.TestingCall = .{ .item_id = "item-q", .name = "write_file", .encoded_call_id = "call-q", .decoded_call_id = "call-q", .encoded_arguments = "{}", .decoded_arguments = "{}" };
    const kept: fixtures.TestingCall = .{ .item_id = "item-k", .name = "read_file", .encoded_call_id = "call-k", .decoded_call_id = "call-k", .encoded_arguments = "{}", .decoded_arguments = "{}" };
    // Each case: the item's calls, and whether its settlement already counts it.
    const cases = [_]struct { name: []const u8, message: []const u8, calls: []const fixtures.TestingCall, counted: bool }{
        .{ .name = "import-all-rejected", .message = "import-all-rejected-0", .calls = &.{ rejected, also_rejected }, .counted = true },
        .{ .name = "import-some-rejected", .message = "import-some-rejected-0", .calls = &.{ rejected, kept }, .counted = false },
    };
    for (cases) |item| {
        const session = try configure(&storage, item.name);
        const s = session.slice();
        const import = try begun(try storage.beginHistoryImport(s, .{ .system = "pi-durable", .version = pi_durable_release, .id = item.name }, 1, .{}));
        const first: history_import.Step = .{ .import_id = import.import_id, .ordinal = 0 };
        var request = try importedMessage(&tmp, item.message, first.key(&key), s, "go");
        defer request.removeTemporaryContent(std.testing.io) catch unreachable;
        try std.testing.expect((try storage.appendImportedMessage(&request, null, first, .{})) == .accepted);
        const opened = (try storage.openImportedOperation(s, .{ .import_id = import.import_id, .ordinal = 1 }, tools, .{})).opened;
        try fixtures.settleImportedCallsForTesting(&storage, &tmp, opened, item.name, item.calls, importedItem(s, import.import_id, 1, 0));
        // A call the import's tools do not name is rejected at settlement, so nothing waits on its result.
        try std.testing.expectEqual(@as(u64, if (item.counted) 2 else 1), try store_testing.queryU64(&storage, "SELECT import_next_ordinal FROM session WHERE import_id=?1", .{import.import_id}));
        if (item.counted) continue;
        try std.testing.expectEqual(import_result.Answer{ .refused = .unknown_call }, try resolve(&storage, s, import.import_id, 1, "call-r", .{ .succeeded = .{ .text = "done" } }));
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT import_next_ordinal FROM session WHERE import_id=?1", .{import.import_id}));
        try std.testing.expectEqual(import_result.Answer.resolved, try resolve(&storage, s, import.import_id, 1, "call-k", .{ .succeeded = .{ .text = "notes" } }));
        try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT import_next_ordinal FROM session WHERE import_id=?1", .{import.import_id}));
    }
    try std.testing.expect(!storage.isFenced());
}

test "an imported item counts once none of its calls waits on a result, rejected calls included" {
    try store_testing.forEachEngine(rejectedCallsLeaveNothingToWaitOn);
}

const host_wrote_sql = std.fmt.comptimePrint("SELECT {s} FROM model_call o WHERE o.operation_id=?1", .{compaction_writer.hostWroteSql("o")});

/// Whether the compaction writer rule reads the Host as the writer of `operation`'s compaction.
fn hostWrote(storage: *Store, operation: u64) !bool {
    return 0 != try store_testing.queryU64(storage, host_wrote_sql, .{operation});
}

fn importedOperationsNameTheItemThatWroteThem(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const tools = try importedSet(&storage);
    const session = try configure(&storage, "import-ordinal");
    const s = session.slice();
    const import = try begun(try storage.beginHistoryImport(s, source, 1, .{}));
    var key: [history_import.Step.max_key_bytes]u8 = undefined;
    var question = try importedMessage(&tmp, "import-ordinal-0", stepAt(import.import_id, 0).key(&key), s, "hello");
    defer question.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect((try storage.appendImportedMessage(&question, null, stepAt(import.import_id, 0), .{})) == .accepted);
    const imported = (try storage.openImportedOperation(s, stepAt(import.import_id, 1), tools, .{})).opened;

    // The Operation carries its own item's ordinal, not the one of the item it answers, and the writer rule reads
    // the Host out of it.
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT import_ordinal FROM model_call WHERE operation_id=?1", .{imported.operation_id}));
    try std.testing.expect(try hostWrote(&storage, imported.operation_id));

    // A live Operation carries no ordinal, and its Session's instructions alone say who writes its compaction.
    const plain = try configure(&storage, "live-ordinal");
    try store_testing.submitTestMessage(&storage, &tmp, "live-ordinal", "live-ordinal-message", plain.slice(), "hello");
    const live = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT import_ordinal IS NULL FROM model_call WHERE operation_id=?1", .{live.operation_id}));
    try std.testing.expect(!try hostWrote(&storage, live.operation_id));

    const instructed = try configure(&storage, "live-instructed");
    var update: wire_request.ConfigureCommand = .{};
    try update.key.set("live-instructed-instructions");
    try update.session.set(instructed.slice());
    update.configuration.compaction_instructions = try fixtures.testingBytesContent(&tmp, "live-instructed-text", "Keep the ledger.");
    defer update.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
    try store_testing.submitTestMessage(&storage, &tmp, "live-instructed", "live-instructed-message", instructed.slice(), "hello");
    const writing = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT import_ordinal IS NULL FROM model_call WHERE operation_id=?1", .{writing.operation_id}));
    try std.testing.expect(try hostWrote(&storage, writing.operation_id));
    try std.testing.expect(!storage.isFenced());
}

test "an imported Operation names the item that wrote it, a live one names none, and the writer rule reads both" {
    try store_testing.forEachEngine(importedOperationsNameTheItemThatWroteThem);
}

/// The set a head offers: imported and empty, since a head names no call.
fn emptyImportedSet(storage: *Store) !u64 {
    const set: tool_record.HostToolSet = .{ .records = &.{}, .digests = &.{} };
    return opening.saveImportedToolSet(storage, &set);
}

/// Settles the summary of the head `opened` as its Host summary, which resolves it `compacted`.
fn settleSummary(storage: *Store, tmp: *std.testing.TmpDir, opened: store_core.AttemptBinding, comptime name: []const u8, text: []const u8, item: model_settlement.ImportedItem) !void {
    try store_testing.settleImportedAnswerForTesting(storage, tmp, opened, name, &.{.{ .encoded = text, .decoded = text }}, item);
}

fn headItemsOpenOneFlooredCompaction(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const tools = try importedSet(&storage);
    const empty = try emptyImportedSet(&storage);
    var key: [history_import.Step.max_key_bytes]u8 = undefined;

    // A head is a Turn's compaction, and a Turn names an admission: before the Session has one,
    // nothing can pin the head's Turn.
    const bare = try configure(&storage, "import-head-bare");
    const unfed = try begun(try storage.beginHistoryImport(bare.slice(), .{ .system = "pi-durable", .version = pi_durable_release, .id = "maps/bare" }, 1, .{}));
    try std.testing.expectEqual(import_open.Answer{ .refused = .head_before_input }, try storage.openImportedHead(bare.slice(), stepAt(unfed.import_id, 0), empty, 0, .{}));

    const session = try configure(&storage, "import-head");
    const s = session.slice();
    const import = try begun(try storage.beginHistoryImport(s, source, 1, .{}));
    const id = import.import_id;
    var question = try importedMessage(&tmp, "import-head-0", stepAt(id, 0).key(&key), s, "hello");
    defer question.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect((try storage.appendImportedMessage(&question, null, stepAt(id, 0), .{})) == .accepted);
    const answer = (try storage.openImportedOperation(s, stepAt(id, 1), tools, .{})).opened;
    try settleSummary(&storage, &tmp, answer, "import-head-answer", "hi", importedItem(s, id, 1, 0));
    const asked = try latestAdmission(&storage, s);

    // The same rules the assistant door holds: only the next item, and only an imported set.
    try std.testing.expectEqual(import_open.Answer{ .refused = .not_next }, try storage.openImportedHead(s, stepAt(id, 3), empty, 0, .{}));
    const live_tools = try store_testing.queryU64(&storage, "SELECT tool_set_id FROM session WHERE session_ref=?1", .{s});
    try std.testing.expectEqual(import_open.Answer{ .refused = .tools_not_imported }, try storage.openImportedHead(s, stepAt(id, 2), live_tools, 0, .{}));

    // The answer completed its Turn, so this head opens one of its own, pinned to the admission
    // that Turn already took, binding and projecting nothing.
    const head = (try storage.openImportedHead(s, stepAt(id, 2), empty, 2, .{})).opened;
    try std.testing.expect(head.turn_id != answer.turn_id);
    try std.testing.expectEqual(asked, try store_testing.queryU64(&storage, "SELECT first_admission_id FROM turn WHERE turn_id=?1 AND input_cutoff=first_admission_id AND imported=1", .{head.turn_id}));
    try std.testing.expectEqual(answer.turn_id, try store_testing.queryU64(&storage, "SELECT turn_id FROM admission WHERE admission_id=?1", .{asked}));
    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE session_ref=?1 AND turn_id=?2", .{ s, head.turn_id }));

    // It is a compaction the Host wrote, floored below its own position, since it keeps nothing
    // before itself; a crash before its settlement finds the same Operation again.
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT purpose FROM model_call WHERE operation_id=?1 AND history_level IS NULL AND history_dropped IS NULL", .{head.operation_id}));
    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT import_ordinal FROM model_call WHERE operation_id=?1 AND tool_set_id=?2", .{ head.operation_id, empty }));
    try std.testing.expect(try hostWrote(&storage, head.operation_id));
    const floor = try store_testing.queryU64(&storage, "SELECT history_floor FROM model_call WHERE operation_id=?1", .{head.operation_id});
    try std.testing.expectEqual(try store_testing.queryU64(&storage, "SELECT admission_position-1 FROM model_call WHERE operation_id=?1", .{head.operation_id}), floor);
    try std.testing.expectEqual(import_open.Answer{ .opened = head }, try storage.openImportedHead(s, stepAt(id, 2), empty, 2, .{}));

    // Its summary settles as the Host's plain message, which leaves the Turn open and counts the item.
    try settleSummary(&storage, &tmp, head, "import-head-summary", "earlier: we said hello", importedItem(s, id, 2, 0));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND resolution_code='compacted'", .{head.operation_id}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE operation_id=?1 AND item_kind=2", .{head.operation_id}));
    try std.testing.expect(!try store_testing.turnEndedForTesting(&storage, head.turn_id, "completed"));
    try std.testing.expectEqual(@as(u64, 3), try landedCount(&storage, s));

    // A head after it joins that open Turn instead of opening a second one, and floors the history
    // at the item it keeps from: the Message of item 0, which the answer projected.
    const joined = (try storage.openImportedHead(s, stepAt(id, 3), empty, 0, .{})).opened;
    try std.testing.expectEqual(head.turn_id, joined.turn_id);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(
        &storage,
        "SELECT count(*) FROM model_call o JOIN conversation_entry e ON e.session_ref=o.session_ref AND e.source_admission_id=?2 WHERE o.operation_id=?1 AND o.history_floor=e.session_position-1",
        .{ joined.operation_id, asked },
    ));
    try std.testing.expect(!storage.isFenced());
}

test "an imported head opens one floored compaction, in the open Turn or in one pinned to the import's newest admission" {
    try store_testing.forEachEngine(headItemsOpenOneFlooredCompaction);
}

fn theRequestAfterAnImportedHeadStartsAtItsSummary(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const tools = try importedSet(&storage);
    const empty = try emptyImportedSet(&storage);
    const session = try configure(&storage, "import-head-request");
    const s = session.slice();
    const import = try begun(try storage.beginHistoryImport(s, source, 1, .{}));
    const id = import.import_id;
    var key: [history_import.Step.max_key_bytes]u8 = undefined;

    // Two turns the source recorded, then an instructions item, then a head that keeps the second
    // turn: what the source's model saw last is that summary and that turn.
    const turns = [_]struct { ask: []const u8, said: []const u8, file: []const u8, settlement: []const u8 }{
        .{ .ask = "the first question", .said = "the first answer", .file = "import-request-0", .settlement = "import-request-answer-0" },
        .{ .ask = "the second question", .said = "the second answer", .file = "import-request-2", .settlement = "import-request-answer-1" },
    };
    inline for (turns, 0..) |turn, index| {
        const ordinal = 2 * index;
        var item = try importedMessage(&tmp, turn.file, stepAt(id, ordinal).key(&key), s, turn.ask);
        defer item.removeTemporaryContent(std.testing.io) catch unreachable;
        try std.testing.expect((try storage.appendImportedMessage(&item, null, stepAt(id, ordinal), .{})) == .accepted);
        const opened = (try storage.openImportedOperation(s, stepAt(id, ordinal + 1), tools, .{})).opened;
        try settleSummary(&storage, &tmp, opened, turn.settlement, turn.said, importedItem(s, id, ordinal + 1, 0));
    }
    var instructions = try importedInstructions(stepAt(id, 4).key(&key), s, "be brief");
    try std.testing.expect(try storage.configureImported(&instructions, stepAt(id, 4), .{}) == .accepted);

    const head = (try storage.openImportedHead(s, stepAt(id, 5), empty, 2, .{})).opened;
    try settleSummary(&storage, &tmp, head, "import-request-summary", "earlier: the first turn", importedItem(s, id, 5, 0));
    try std.testing.expectEqual(history_import.SealAnswer.sealed, try storage.sealHistoryImport(id, 6, .{}));

    // The page the Session's own next request reads holds the history that head left: the first
    // Message, which a floor never drops, the Message and the answer the head kept, its summary
    // where the head itself sits, and the new Message. The first turn's answer is below the floor,
    // so no reader of this page sees it again. What the model is sent is a narrower view of this
    // page: the Host leaves out every output item before the base's own summary, which is what the
    // summary stands in place of (`src/model_adapter.zig`, and CFM-7 in the conformance suite).
    try store_testing.submitTestMessage(&storage, &tmp, "import-request-live", "import-request-live", s, "and now?");
    const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    var rendered: [8192]u8 = undefined;
    try std.testing.expectEqualStrings(
        ";the first question;the second question;message{\"id\":\"m\"}|content.output_text=the second answer" ++
            ";message{\"id\":\"m\"}|content.output_text=earlier: the first turn;and now?;be brief",
        try fixtures.renderTestingRequest(&storage, next, &rendered),
    );

    // An imported base costs the Session neither the instructions revision the head left pending
    // nor the tool declaration the request replays: the head's own set is empty, this one is not.
    try std.testing.expectEqual(@as(u64, 1), try projectedInstructions(&storage, s, next.turn_id, "be brief"));
    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT member_count FROM tool_set WHERE tool_set_id=?1", .{empty}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(
        &storage,
        "SELECT count(*) FROM model_call o JOIN tool_set t ON t.tool_set_id=o.tool_set_id WHERE o.operation_id=?1 AND t.member_count>0",
        .{next.operation_id},
    ));
    try std.testing.expect(!storage.isFenced());
}

test "the request after an imported head reads the history that head left, with the Session's instructions and tools still declared" {
    try store_testing.forEachEngine(theRequestAfterAnImportedHeadStartsAtItsSummary);
}

/// One case of what an imported head covers: the Messages the source left unanswered between its
/// one answered turn and its head, the head's own `first_kept`, and the page the Session's next
/// request reads once the import is sealed. Item 0 is the answered Message and item 1 its answer,
/// so `queued` starts at item 2 and the head's own ordinal is `2 + queued.len`.
const HeadCase = struct {
    name: []const u8,
    queued: []const []const u8,
    first_kept: u64,
    page: []const u8,
};

/// How much of `session`'s input still waits for a Turn.
fn queuedInput(storage: *Store, session: []const u8) !u64 {
    return store_testing.queryU64(storage, "SELECT count(*) FROM admission WHERE session_ref=?1 AND turn_id IS NULL", .{session});
}

/// How many of `case.queued` the head's summary replaced: the ones that landed before `first_kept`.
fn coveredBy(case: HeadCase) u64 {
    if (case.first_kept < 2) return 0;
    return @min(case.first_kept - 2, case.queued.len);
}

fn headsCoverTheMessagesTheirSummaryReplaced(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const tools = try importedSet(&storage);
    const empty = try emptyImportedSet(&storage);
    const answer = ";message{\"id\":\"m\"}|content.output_text=we got going";
    const summary = ";message{\"id\":\"m\"}|content.output_text=earlier: we got going";
    const kept_page = ";first" ++ summary ++ ";kept;and now?";

    // The head's whole domain: the item it keeps from is placed already or still queued, with
    // none, one or several queued Messages before it, and a source's reset heads the head itself.
    const cases = [_]HeadCase{
        .{ .name = "placed", .queued = &.{}, .first_kept = 0, .page = ";first" ++ answer ++ summary ++ ";and now?" },
        .{ .name = "nothing", .queued = &.{}, .first_kept = 2, .page = ";first" ++ summary ++ ";and now?" },
        .{ .name = "queued", .queued = &.{"kept"}, .first_kept = 2, .page = kept_page },
        .{ .name = "one", .queued = &.{ "replaced", "kept" }, .first_kept = 3, .page = kept_page },
        .{ .name = "several", .queued = &.{ "early", "later", "kept" }, .first_kept = 4, .page = kept_page },
        .{ .name = "reset", .queued = &.{ "early", "later" }, .first_kept = 4, .page = ";first" ++ summary ++ ";and now?" },
    };
    inline for (cases) |item| {
        const covered = coveredBy(item);
        const head_ordinal = 2 + item.queued.len;
        const session = try configure(&storage, "import-cover-" ++ item.name);
        const s = session.slice();
        const import = try begun(try storage.beginHistoryImport(s, .{ .system = "pi-durable", .version = pi_durable_release, .id = "maps/cover-" ++ item.name }, 1, .{}));
        const id = import.import_id;
        var key: [history_import.Step.max_key_bytes]u8 = undefined;

        // One answered turn, so the Session holds a Message a floor never drops and an answer one does.
        var first = try importedMessage(&tmp, "import-cover-" ++ item.name ++ "-0", stepAt(id, 0).key(&key), s, "first");
        defer first.removeTemporaryContent(std.testing.io) catch unreachable;
        try std.testing.expect((try storage.appendImportedMessage(&first, null, stepAt(id, 0), .{})) == .accepted);
        const answered = (try storage.openImportedOperation(s, stepAt(id, 1), tools, .{})).opened;
        try settleSummary(&storage, &tmp, answered, "import-cover-" ++ item.name ++ "-answer", "we got going", importedItem(s, id, 1, 0));

        // Then the Messages the source never answered, which stay queued until an item takes them.
        inline for (item.queued, 0..) |text, index| {
            var unanswered = try importedMessage(&tmp, "import-cover-" ++ item.name ++ "-q" ++ std.fmt.comptimePrint("{d}", .{index}), stepAt(id, 2 + index).key(&key), s, text);
            defer unanswered.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect((try storage.appendImportedMessage(&unanswered, null, stepAt(id, 2 + index), .{})) == .accepted);
        }
        try std.testing.expectEqual(@as(u64, item.queued.len), try queuedInput(&storage, s));

        const head = (try storage.openImportedHead(s, stepAt(id, head_ordinal), empty, item.first_kept, .{})).opened;
        try settleSummary(&storage, &tmp, head, "import-cover-" ++ item.name ++ "-summary", "earlier: we got going", importedItem(s, id, head_ordinal, 0));

        // Every Message the summary replaced is in the chat, in the head's own Turn and at or
        // below its floor; every Message the head keeps is still queued for the item after it.
        const floor = try store_testing.queryU64(&storage, "SELECT coalesce(history_floor,0) FROM model_call WHERE operation_id=?1", .{head.operation_id});
        if (item.first_kept != 0) try std.testing.expectEqual(floor, try store_testing.queryU64(
            &storage,
            "SELECT admission_position-1 FROM model_call WHERE operation_id=?1",
            .{head.operation_id},
        ));
        try std.testing.expectEqual(covered, try store_testing.queryU64(
            &storage,
            "SELECT count(*) FROM conversation_entry e WHERE e.session_ref=?1 AND e.entry_kind=1 AND e.turn_id=?2 AND e.session_position<=?3",
            .{ s, head.turn_id, floor },
        ));
        try std.testing.expectEqual(@as(u64, item.queued.len) - covered, try queuedInput(&storage, s));

        // So the request after the import reads the summary, the Messages above the floor and the
        // first Message a floor never drops, and never a Message the source summarised away.
        try std.testing.expectEqual(history_import.SealAnswer.sealed, try storage.sealHistoryImport(id, head_ordinal + 1, .{}));
        try store_testing.submitTestMessage(&storage, &tmp, "import-cover-" ++ item.name ++ "-live", "import-cover-" ++ item.name ++ "-live", s, "and now?");
        const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        var rendered: [8192]u8 = undefined;
        try std.testing.expectEqualStrings(item.page, try fixtures.renderTestingRequest(&storage, next, &rendered));
    }
    try std.testing.expect(!storage.isFenced());
}

test "an imported head covers the Messages its summary replaced and keeps the ones above its floor" {
    try store_testing.forEachEngine(headsCoverTheMessagesTheirSummaryReplaced);
}
