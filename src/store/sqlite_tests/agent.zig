const shared_fixtures = @import("../sqlite_tests.zig");
const tests = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const tool_defs = @import("../../tools.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const command_domain = @import("../domain/command.zig");
const content_domain = @import("../domain/content.zig");
const store_testing = @import("../testing.zig");
const configureTestSession = store_testing.configureTestSession;
const settleItemsForTesting = store_testing.settleItemsForTesting;
const submitTestMessage = store_testing.submitTestMessage;
const TestingCall = tests.TestingCall;
const completeSessionStop = tests.completeSessionStop;
const expectContent = tests.expectContent;
const settleCallsForTesting = tests.settleCallsForTesting;
const testingContentReference = tests.testingContentReference;
const testingSessionReportWithProfile = tests.testingSessionReportWithProfile;
const testingStore = store_testing.testingSqliteStore;
const expectDenseSessionPositions = shared_fixtures.expectDenseSessionPositions;

fn configureMessagingSession(storage: *Store, key: []const u8) !protocol.Bounded(protocol.max_session_bytes) {
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try store_testing.canonicalCwd(std.testing.io, &workspace_buffer);
    var command = try store_testing.completeConfiguration(key, "", workspace, "model-a");
    command.configuration.tools.state = .value;
    command.configuration.tools = try .of(&.{"message_agent"});
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set("ask");
    const reply = try storage.configure(&command, .{});
    try std.testing.expect(reply == .accepted);
    return reply.accepted.session;
}

fn callText(storage: *Store, request: protocol.ActivityPage, ordinal: u64, out: *[64]u8) ![]const u8 {
    const page = try store_core.activityPageForTesting(storage, request);
    for (page.items[0..page.count]) |item| switch (item.value) {
        .call => |call| if (call.call_ordinal == ordinal) {
            const text = call.description.?.slice();
            @memcpy(out[0..text.len], text);
            return out[0..text.len];
        },
        else => {},
    };
    return error.TestUnexpectedResult;
}

test "a message_agent call claims, admits from its Session and resolves on acknowledgement" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;

    const caller = try configureMessagingSession(&storage, "agent-caller");
    const receiver = try configureTestSession(&storage, "agent-receiver");
    try submitTestMessage(&storage, &tmp, "agent-task", "agent-task", caller.slice(), "ask the receiver");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    var arguments_buffer: [96]u8 = undefined;
    const arguments = try std.fmt.bufPrint(&arguments_buffer, "{{\"id\":\"{s}\",\"text\":\"report back\"}}", .{receiver.slice()});
    var encoded_buffer: [128]u8 = undefined;
    const encoded = try std.fmt.bufPrint(&encoded_buffer, "{{\\\"id\\\":\\\"{s}\\\",\\\"text\\\":\\\"report back\\\"}}", .{receiver.slice()});
    const calls = [_]TestingCall{
        .{ .item_id = "agent-item", .name = "message_agent", .encoded_call_id = "agent-call", .decoded_call_id = "agent-call", .encoded_arguments = encoded, .decoded_arguments = arguments },
        .{ .item_id = "agent-missing-item", .name = "message_agent", .encoded_call_id = "agent-missing", .decoded_call_id = "agent-missing", .encoded_arguments = "{\\\"id\\\":\\\"zzzzzz\\\",\\\"text\\\":\\\"hi\\\"}", .decoded_arguments = "{\"id\":\"zzzzzz\",\"text\":\"hi\"}" },
    };
    try settleCallsForTesting(&storage, &tmp, model, "agent-metadata", &calls);

    try std.testing.expectEqual(@as(u64, 2), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE authorized=1 AND approval_position IS NULL", .{}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE call_subject=?1 AND call_label IS NULL", .{receiver.slice()}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE call_subject='zzzzzz' AND call_label IS NULL", .{}));
    var seen: [64]u8 = undefined;
    var request: protocol.ActivityPage = .{};
    try request.session.set(caller.slice());
    const before = try callText(&storage, request, 0, &seen);
    var expected_buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected_buffer, "Message {s}", .{receiver.slice()}), before);
    try store_testing.sqlite_only.exec(&storage, "UPDATE session SET label='Review the WAL' WHERE session_ref=?1", .{receiver.slice()});
    try std.testing.expectEqualStrings("Message Review the WAL", try callText(&storage, request, 0, &seen));
    try std.testing.expectEqualStrings("Message zzzzzz", try callText(&storage, request, 1, &seen));
    try std.testing.expect(try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{}) == null);

    const first = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    try std.testing.expectEqualStrings(caller.slice(), first.session.slice());
    const bound: @import("../domain/skills.zig").MessageCapture = .{ .bound = .{ .skills = &.{.{ .name = "demo", .bytes = "demo body" }} } };
    try std.testing.expect(try store_testing.sendMessage(&storage, first.binding, receiver.slice(), &bound));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM context_capture k JOIN admission m ON m.admission_id=k.admission_id WHERE m.session_ref=?1 AND k.position=1 AND k.name='demo'", .{receiver.slice()}));
    const second = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    try std.testing.expect(second.binding.action_id != first.binding.action_id);
    try std.testing.expect(try storage.sendAgentMessage(second.binding, "zzzzzz", .{}) == .failed);
    try std.testing.expect(try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }) == null);
    try std.testing.expectError(error.StaleActionAttemptBinding, storage.sendAgentMessage(first.binding, receiver.slice(), .{}));

    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM admission m WHERE m.session_ref=?1 AND m.sender_session_ref=?2 AND m.turn_id IS NULL", .{ receiver.slice(), caller.slice() }));
    const text_id = try store_testing.sqlite_only.queryU64(&storage, "SELECT content_id FROM admission WHERE session_ref=?1", .{receiver.slice()});
    try expectContent(&storage, try testingContentReference(&storage, text_id), "report back");
    var delivered_buffer: [32]u8 = undefined;
    for ([_]struct { []const u8, []const u8 }{
        .{ "succeeded", try std.fmt.bufPrint(&delivered_buffer, "Delivered to {s}.", .{receiver.slice()}) },
        .{ "failed", "No Session zzzzzz in this Store; nothing was sent." },
    }) |case| {
        const result_id = try store_testing.sqlite_only.queryU64(&storage, "SELECT resolution_content_id FROM action_operation WHERE resolution_code=?1", .{case[0]});
        try expectContent(&storage, try testingContentReference(&storage, result_id), case[1]);
    }
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session_state WHERE session_ref=?1 AND turn_continues=1", .{caller.slice()}));
    try expectDenseSessionPositions(&storage, caller.slice());
    try expectDenseSessionPositions(&storage, receiver.slice());
}

test "a message_agent call of the longest escaped text is read back past one content window and delivered whole" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    storage.testing_legacy_mail = true;
    defer storage.close() catch unreachable;

    const caller = try configureMessagingSession(&storage, "long-caller");
    const receiver = try configureTestSession(&storage, "long-receiver");
    try submitTestMessage(&storage, &tmp, "long-task", "long-task", caller.slice(), "send it all");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const gpa = std.testing.allocator;
    const text = try gpa.alloc(u8, tool_defs.core_tools.message_agent_max_text_bytes);
    defer gpa.free(text);
    @memset(text, '"');
    var decoded: std.ArrayList(u8) = .empty;
    defer decoded.deinit(gpa);
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(gpa);
    try decoded.print(gpa, "{{\"id\":\"{s}\",\"text\":\"", .{receiver.slice()});
    try encoded.print(gpa, "{{\\\"id\\\":\\\"{s}\\\",\\\"text\\\":\\\"", .{receiver.slice()});
    for (text) |_| {
        try decoded.appendSlice(gpa, "\\\"");
        try encoded.appendSlice(gpa, "\\\\\\\"");
    }
    try decoded.appendSlice(gpa, "\"}");
    try encoded.appendSlice(gpa, "\\\"}");
    try std.testing.expect(decoded.items.len > content_domain.ContentReader.content_window_bytes);
    const calls = [_]TestingCall{.{ .item_id = "long-item", .name = "message_agent", .encoded_call_id = "long-call", .decoded_call_id = "long-call", .encoded_arguments = encoded.items, .decoded_arguments = decoded.items }};
    try settleCallsForTesting(&storage, &tmp, model, "long-metadata", &calls);

    const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    const bytes = try gpa.alloc(u8, @intCast(input.arguments.reference.length));
    defer gpa.free(bytes);
    try storage.readCoreArguments(&input, bytes);
    try std.testing.expectEqualStrings(decoded.items, bytes);
    _ = try storage.sendAgentMessage(input.binding, receiver.slice(), .{});
    try storage.close();
    try testingStore(&storage, &tmp, std.testing.io);
    storage.testing_legacy_mail = true;
    try store_testing.drainPeerMail(&storage);
    const text_id = try store_testing.sqlite_only.queryU64(&storage, "SELECT content_id FROM admission WHERE session_ref=?1", .{receiver.slice()});
    var reader: content_domain.ContentReader = undefined;
    reader.open(try storage.openContent(try testingContentReference(&storage, text_id)));
    defer reader.close();
    const delivered = try gpa.alloc(u8, text.len + 1);
    defer gpa.free(delivered);
    var count: usize = 0;
    while (true) {
        const read = try reader.read(count, delivered[count..@min(delivered.len, count + content_domain.ContentReader.content_window_bytes)]);
        if (read == 0) break;
        count += read;
    }
    try std.testing.expectEqualStrings(text, delivered[0..count]);
}

fn expectTreeStopsApplied(storage: *Store, cause: []const u8, position: u64, sessions: []const []const u8) !void {
    for (sessions) |session| {
        const mail = (try storage.nextDelivery()).?;
        try std.testing.expectEqualStrings(session, mail.target());
        try std.testing.expectEqualStrings(cause, mail.row.origin_ref.slice());
        try std.testing.expectEqual(position, mail.row.cause_position.get());
        try store_testing.deliverStop(storage, &mail);
    }
}

test "stop and context full propagate through idle children with the original cause" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    storage.testing_legacy_mail = true;
    defer storage.close() catch unreachable;

    const parent = try configureTestSession(&storage, "tree-parent");
    const child = try configureTestSession(&storage, "tree-child");
    const grandchild = try configureTestSession(&storage, "tree-grandchild");
    const standalone = try configureTestSession(&storage, "tree-standalone");
    try store_testing.attach(&storage, parent.slice(), child.slice());
    try store_testing.attach(&storage, child.slice(), grandchild.slice());
    try submitTestMessage(&storage, &tmp, "tree-child-task", "tree-child-task", child.slice(), "work");
    try std.testing.expect(try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }) == null);

    var stop = try completeSessionStop("tree-stop", parent.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    const stop_position = try store_testing.sqlite_only.queryU64(&storage, "SELECT stop_position FROM command WHERE command_key='tree-stop'", .{});
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    try expectTreeStopsApplied(&storage, parent.slice(), stop_position, &.{ child.slice(), grandchild.slice() });
    try std.testing.expect(try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }) == null);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM command WHERE session_ref=?1", .{child.slice()}));
    try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM command WHERE session_ref=?1", .{standalone.slice()}));
    try std.testing.expect(try storage.admitNextModelAttempt(.{}) == null);
    try expectDenseSessionPositions(&storage, child.slice());
    try expectDenseSessionPositions(&storage, grandchild.slice());

    try submitTestMessage(&storage, &tmp, "tree-parent-task", "tree-parent-task", parent.slice(), "too long");
    const attempt = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try storage.settleModelAttemptFailure(attempt, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
    const compaction = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try storage.settleModelAttemptFailure(compaction, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM turn WHERE session_ref=?1 AND outcome_code='ResourceExceeded'", .{parent.slice()}));
    const close_position = try store_testing.sqlite_only.queryU64(&storage, "SELECT outcome_position FROM turn WHERE session_ref=?1", .{parent.slice()});
    try expectTreeStopsApplied(&storage, parent.slice(), close_position, &.{child.slice()});
    const below = (try storage.nextDelivery()).?;
    try std.testing.expectEqualStrings(grandchild.slice(), below.target());
    try store_testing.deliverStop(&storage, &below);
    try std.testing.expect(try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }) == null);
    try expectDenseSessionPositions(&storage, parent.slice());
}

fn expectNoDeliveryWork(storage: *Store) !void {
    try std.testing.expect(try storage.nextDelivery() == null);
    try std.testing.expect(try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }) == null);
}

test "child endings deliver once with their answer and sender; standalone endings owe nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    storage.testing_legacy_mail = true;
    defer storage.close() catch unreachable;
    const parent = try configureTestSession(&storage, "ending-parent");
    const child = try configureTestSession(&storage, "ending-child");
    try store_testing.attach(&storage, parent.slice(), child.slice());
    try submitTestMessage(&storage, &tmp, "ending-task", "ending-task", child.slice(), "answer");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const item = "{\"type\":\"message\",\"id\":\"ending-answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"hello\"}]}";
    try settleItemsForTesting(&storage, &tmp, model, &.{item}, "hello");
    const mail = (try storage.nextDelivery()).?;
    try std.testing.expectEqual(.ending, mail.row.kind);
    try std.testing.expectEqual(model.turn_id, mail.row.cause_position.get());
    try std.testing.expectEqualStrings(parent.slice(), mail.target());
    try std.testing.expectEqual(.applied, try storage.receiveEnding(&mail, null, .{}));
    try std.testing.expectEqual(.replayed, try storage.receiveEnding(&mail, null, .{}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1 AND sender_session_ref=?2 AND command_key=?3", .{ parent.slice(), child.slice(), mail.local_key.slice() }));
    const answer = try store_testing.sqlite_only.queryU64(&storage, "SELECT content_id FROM admission WHERE session_ref=?1", .{parent.slice()});
    try expectContent(&storage, try testingContentReference(&storage, answer), "hello");
    try std.testing.expectEqual(try store_testing.sqlite_only.queryU64(&storage, "SELECT outcome_content_id FROM turn WHERE turn_id=?1", .{model.turn_id}), answer);
    try std.testing.expect(try storage.acknowledgeDelivery(&mail, .{}));
    try expectNoDeliveryWork(&storage);
    const solo = try configureTestSession(&storage, "ending-solo");
    try submitTestMessage(&storage, &tmp, "solo-task", "solo-task", solo.slice(), "answer");
    while (try storage.admitNextModelAttempt(.{})) |attempt| {
        try settleItemsForTesting(&storage, &tmp, attempt.permit.binding, &.{item}, "hello");
    }
    try expectNoDeliveryWork(&storage);
}

test "a child receives two distinct parent stops" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    storage.testing_legacy_mail = true;
    defer storage.close() catch unreachable;

    const parent = try configureTestSession(&storage, "repeat-stop-parent");
    const child = try configureTestSession(&storage, "repeat-stop-child");
    try store_testing.attach(&storage, parent.slice(), child.slice());

    for ([_][]const u8{ "repeat-stop-first", "repeat-stop-second" }, 0..) |key, index| {
        if (index != 0) {
            try submitTestMessage(&storage, &tmp, "repeat-stop-message", "repeat-stop-message", parent.slice(), "work again");
        }
        var stop = try completeSessionStop(key, parent.slice());
        try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
        try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
        try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE target_ref=?1 AND answer IS NULL", .{child.slice()}));
        try std.testing.expectEqual(@as(u64, index), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE target_ref=?1 AND answer=1", .{child.slice()}));

        const owed = (try storage.nextDelivery()).?;
        try std.testing.expectEqualStrings(child.slice(), owed.target());
        try store_testing.deliverStop(&storage, &owed);
        try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE target_ref=?1 AND answer IS NULL", .{child.slice()}));
        try std.testing.expectEqual(@as(u64, index + 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE target_ref=?1 AND answer=1", .{child.slice()}));
        try std.testing.expect(try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }) == null);
    }
    try std.testing.expectEqual(@as(u64, 2), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE target_ref=?1", .{child.slice()}));
    try std.testing.expectEqual(@as(u64, 2), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM command WHERE session_ref=?1", .{child.slice()}));
    try std.testing.expect(!storage.isFenced());
}

fn expectStoppedEnding(storage: *Store, parent: protocol.Bounded(protocol.max_session_bytes), turn_id: u64) !void {
    try std.testing.expect(try store_testing.deliverChildEnding(storage, turn_id, .{}));
    const page = try store_core.activityPageForTesting(storage, .{ .session = parent, .kinds = .initOne(.turn_ended) });
    try std.testing.expectEqual(@as(usize, 1), page.count);
    try std.testing.expectEqual(protocol.TurnEnding.stopped, page.items[0].value.turn_ended.ending);
}

test "a client stopped child wakes its parent with a stopped ending" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const parent = try configureTestSession(&storage, "client-ending-parent");
    const child = try configureTestSession(&storage, "client-ending-child");
    try store_testing.attach(&storage, parent.slice(), child.slice());
    try submitTestMessage(&storage, &tmp, "client-ending-task", "client-ending-task", child.slice(), "work");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    var stop = try completeSessionStop("client-ending-stop", child.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    try expectStoppedEnding(&storage, parent, model.turn_id);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1 AND sender_session_ref=?2", .{ parent.slice(), child.slice() }));
}

test "a child's core call selected before its parent stopped can deliver before stop receipt" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    storage.testing_legacy_mail = true;
    defer storage.close() catch unreachable;

    const parent = try configureTestSession(&storage, "priority-parent");
    const child = try configureMessagingSession(&storage, "priority-child");
    try store_testing.attach(&storage, parent.slice(), child.slice());
    try submitTestMessage(&storage, &tmp, "priority-task", "priority-task", child.slice(), "message your parent");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    var arguments_buffer: [96]u8 = undefined;
    const arguments = try std.fmt.bufPrint(&arguments_buffer, "{{\"id\":\"{s}\",\"text\":\"late\"}}", .{parent.slice()});
    var encoded_buffer: [128]u8 = undefined;
    const encoded = try std.fmt.bufPrint(&encoded_buffer, "{{\\\"id\\\":\\\"{s}\\\",\\\"text\\\":\\\"late\\\"}}", .{parent.slice()});
    const calls = [_]TestingCall{.{ .item_id = "priority-item", .name = "message_agent", .encoded_call_id = "priority-call", .decoded_call_id = "priority-call", .encoded_arguments = encoded, .decoded_arguments = arguments }};
    try settleCallsForTesting(&storage, &tmp, model, "priority-metadata", &calls);
    const selected = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;

    var stop = try completeSessionStop("priority-stop", parent.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    try std.testing.expect(try store_testing.sendMessage(&storage, selected.binding, parent.slice(), null));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{parent.slice()}));
    const owed = (try storage.nextDelivery()).?;
    try store_testing.deliverStop(&storage, &owed);
    try expectStoppedEnding(&storage, parent, model.turn_id);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{parent.slice()}));
    try expectNoDeliveryWork(&storage);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='succeeded'", .{}));
}

test "a child's start_agent call selected before its parent stopped is cancelled at receipt" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    storage.testing_legacy_mail = true;
    defer storage.close() catch unreachable;

    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try store_testing.canonicalCwd(std.testing.io, &workspace_buffer);
    const parent = try configureTestSession(&storage, "start-priority-parent");
    var create = try store_testing.completeConfiguration("start-priority-child", "", workspace, "model-a");
    create.configuration.tools = try .of(&.{"start_agent"});
    const child = (try storage.configure(&create, .{})).accepted.session;
    try store_testing.attach(&storage, parent.slice(), child.slice());
    try submitTestMessage(&storage, &tmp, "start-priority-task", "start-priority-task", child.slice(), "start a grandchild");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const arguments = "{\"task\":\"read\",\"attached\":true,\"spec\":{\"model\":\"model-a\",\"effort\":null,\"compactAt\":100000,\"tools\":[],\"permissionMode\":\"ask\"}}";
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const encoded = try std.json.Stringify.valueAlloc(arena.allocator(), arguments, .{});
    const calls = [_]TestingCall{.{ .item_id = "start-priority-item", .name = "start_agent", .encoded_call_id = "start-priority-call", .decoded_call_id = "start-priority-call", .encoded_arguments = encoded[1 .. encoded.len - 1], .decoded_arguments = arguments }};
    try settleCallsForTesting(&storage, &tmp, model, "start-priority-metadata", &calls);
    const selected = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;

    var stop = try completeSessionStop("start-priority-stop", parent.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    const mail = (try storage.nextDelivery()).?;
    try store_testing.deliverStop(&storage, &mail);
    const core_tools = @import("../../core_tools.zig");
    const start = try arena.allocator().create(core_tools.StartAgent);
    try std.testing.expect(try core_tools.checkStartAgent(arena.allocator(), arguments, start) == .accepted);
    try std.testing.expectError(error.StaleActionAttemptBinding, storage.startAgent(selected.binding, child.slice(), start.task, start.attached, &start.configuration, null, .{}));
    try std.testing.expectEqual(@as(u64, 2), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session", .{}));
    try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NULL", .{selected.binding.action_id}));
}

test "a local stop does not consume mail and stale replay cannot select new work" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    storage.testing_legacy_mail = true;
    defer storage.close() catch unreachable;

    const parent = try configureTestSession(&storage, "stale-parent");
    const child = try configureTestSession(&storage, "stale-child");
    try store_testing.attach(&storage, parent.slice(), child.slice());
    var stop = try completeSessionStop("stale-stop", parent.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    const selected = (try storage.nextDelivery()).?;

    var client = try completeSessionStop("stale-client-stop", child.slice());
    try std.testing.expect(storage.stopSession(&client, .{}) == .accepted);
    try submitTestMessage(&storage, &tmp, "stale-after", "stale-after", child.slice(), "after the stop");
    try store_testing.deliverStop(&storage, &selected);
    try std.testing.expectEqual(@as(u64, 2), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM command WHERE session_ref=?1", .{child.slice()}));
    try std.testing.expect(try storage.admitNextModelAttempt(.{}) == null);
    try submitTestMessage(&storage, &tmp, "stale-new", "stale-new", child.slice(), "fresh");
    try store_testing.deliverStop(&storage, &selected);
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;

    var again = try completeSessionStop("stale-stop-again", parent.slice());
    try std.testing.expect(storage.stopSession(&again, .{}) == .accepted);
    const newer = (try storage.nextDelivery()).?;
    try std.testing.expect(!std.mem.eql(u8, newer.key.slice(), selected.key.slice()));
    try store_testing.deliverStop(&storage, &selected);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE answer IS NULL", .{}));
    try store_testing.deliverStop(&storage, &newer);
    try expectStoppedEnding(&storage, parent, model.turn_id);
    try std.testing.expect(try storage.admitNextModelAttempt(.{}) == null);
    try expectNoDeliveryWork(&storage);
    try std.testing.expect(!storage.isFenced());
}

test "a stop that selects a message_agent call's Turn cancels it before it runs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;

    const caller = try configureMessagingSession(&storage, "stopped-caller");
    try submitTestMessage(&storage, &tmp, "stopped-task", "stopped-task", caller.slice(), "message yourself");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    var arguments_buffer: [96]u8 = undefined;
    const arguments = try std.fmt.bufPrint(&arguments_buffer, "{{\"id\":\"{s}\",\"text\":\"later\"}}", .{caller.slice()});
    var encoded_buffer: [128]u8 = undefined;
    const encoded = try std.fmt.bufPrint(&encoded_buffer, "{{\\\"id\\\":\\\"{s}\\\",\\\"text\\\":\\\"later\\\"}}", .{caller.slice()});
    const calls = [_]TestingCall{.{ .item_id = "stopped-item", .name = "message_agent", .encoded_call_id = "stopped-call", .decoded_call_id = "stopped-call", .encoded_arguments = encoded, .decoded_arguments = arguments }};
    try settleCallsForTesting(&storage, &tmp, model, "stopped-metadata", &calls);
    const pending = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    var stop = try completeSessionStop("stopped-stop", caller.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    try std.testing.expect(try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }) == null);
    try std.testing.expectError(error.StaleActionAttemptBinding, storage.sendAgentMessage(pending.binding, caller.slice(), .{}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='cancelled'", .{}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{caller.slice()}));
}

test "child creation inherits ordered parent tools and permission across scans" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var create = try store_testing.completeConfiguration("inherit-parent", "", try store_testing.canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
    create.configuration.tools = try .of(&.{ "bash", "find_tools", "start_agent" });
    create.configuration.loaded_tools = try .of(&.{ "find_tools", "start_agent" });
    try create.configuration.permission_mode.value.set("ask");
    const parent = (try storage.configure(&create, .{})).accepted.session;
    try store_testing.sqlite_only.exec(&storage, "PRAGMA reverse_unordered_selects=ON", .{});
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT (SELECT group_concat(tool.name) FROM tool_set_member member JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE member.tool_set_id=parent.tool_set_id)='start_agent,find_tools,bash' AND " ++
        "(SELECT group_concat(tool.name) FROM tool_set_member member JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE member.tool_set_id=parent.loaded_tool_set_id)='start_agent,find_tools' FROM session parent WHERE parent.session_ref=?1", .{parent.slice()}));
    var child: wire_request.ConfigureCommand = .{};
    try child.key.set("inherit-child");
    child.configuration.parent.state = .value;
    try child.configuration.parent.value.set(parent.slice());
    child.configuration.model.state = .value;
    try child.configuration.model.value.set("model-a");
    const result = try storage.configure(&child, .{});
    try std.testing.expect(result == .accepted);
    const reference = result.accepted.session;
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session child JOIN session parent ON parent.session_ref=child.parent_ref WHERE child.session_ref=?1 AND child.tool_set_id=parent.tool_set_id AND child.loaded_tool_set_id=parent.loaded_tool_set_id AND child.permission_mode=parent.permission_mode", .{reference.slice()}));
    try child.key.set("inherit-reachable-child");
    child.configuration.tools = try .of(&.{ "bash", "find_tools" });
    const reachable = (try storage.configure(&child, .{})).accepted.session;
    const reachable_settings = try storage.inspectSessionForTesting(reachable.slice());
    try tests.expectToolSetNames(&storage, reachable_settings.tool_set_id, &.{ "bash", "find_tools" });
    const reachable_loaded = try store_testing.queryU64(&storage, "SELECT loaded_tool_set_id FROM session WHERE session_ref=?1", .{reachable.slice()});
    try tests.expectToolSetNames(&storage, reachable_loaded, &.{"find_tools"});

    try child.key.set("inherit-narrowed-child");
    child.configuration.tools = try .of(&.{ "bash", "start_agent" });
    const narrowed = (try storage.configure(&child, .{})).accepted.session;
    const narrowed_settings = try storage.inspectSessionForTesting(narrowed.slice());
    try tests.expectToolSetNames(&storage, narrowed_settings.tool_set_id, &.{ "bash", "start_agent" });
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT loaded_tool_set_id IS NULL FROM session WHERE session_ref=?1", .{narrowed.slice()}));

    try child.key.set("inherit-empty-child");
    child.configuration.tools = try .of(&.{});
    const empty = (try storage.configure(&child, .{})).accepted.session;
    const empty_settings = try storage.inspectSessionForTesting(empty.slice());
    try tests.expectToolSetNames(&storage, empty_settings.tool_set_id, &.{});
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT loaded_tool_set_id IS NULL FROM session WHERE session_ref=?1", .{empty.slice()}));

    try child.key.set("inherit-empty-parent");
    try child.configuration.parent.value.set(empty.slice());
    child.configuration.tools = .{};
    const inherited_empty = (try storage.configure(&child, .{})).accepted.session;
    const inherited_empty_settings = try storage.inspectSessionForTesting(inherited_empty.slice());
    try tests.expectToolSetNames(&storage, inherited_empty_settings.tool_set_id, &.{});
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT loaded_tool_set_id IS NULL FROM session WHERE session_ref=?1", .{inherited_empty.slice()}));
}

test "a start_agent call creates its agent where its caller works, with the task from the caller, and may only narrow" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;

    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try store_testing.canonicalCwd(std.testing.io, &workspace_buffer);
    var command = try store_testing.completeConfiguration("starting-caller", "", workspace, "model-a");
    command.configuration.tools.state = .value;
    command.configuration.tools = try .of(&.{ "message_agent", "start_agent" });
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set("ask");
    const caller = (try storage.configure(&command, .{})).accepted.session;
    try submitTestMessage(&storage, &tmp, "start-task", "start-task", caller.slice(), "split the work");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const calls = [_]TestingCall{
        .{ .item_id = "attached-item", .name = "start_agent", .encoded_call_id = "attached", .decoded_call_id = "attached", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        .{ .item_id = "standalone-item", .name = "start_agent", .encoded_call_id = "standalone", .decoded_call_id = "standalone", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        .{ .item_id = "wider-item", .name = "start_agent", .encoded_call_id = "wider", .decoded_call_id = "wider", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        .{ .item_id = "bypass-item", .name = "start_agent", .encoded_call_id = "bypass", .decoded_call_id = "bypass", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    };
    try settleCallsForTesting(&storage, &tmp, model, "start-metadata", &calls);
    try std.testing.expectEqual(@as(u64, 4), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE authorized=1 AND approval_position IS NULL", .{}));
    try std.testing.expect(try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{}) == null);

    const attached = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    try std.testing.expect(attached.tool == .start_agent);
    var spec = try tests.testingAgentSpec(&.{"message_agent"}, "ask");
    try std.testing.expectEqual(command_domain.AgentStart.started, try storage.startAgent(attached.binding, caller.slice(), "read the tests", true, &spec, null, .{}));
    const standalone = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    spec = try tests.testingAgentSpec(&.{}, "ask");
    try std.testing.expectEqual(command_domain.AgentStart.started, try storage.startAgent(standalone.binding, caller.slice(), "read the docs", false, &spec, null, .{}));
    const wider = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    spec = try tests.testingAgentSpec(&.{"bash"}, "ask");
    try std.testing.expectEqual(command_domain.AgentStart.failed, try storage.startAgent(wider.binding, caller.slice(), "run things", true, &spec, null, .{}));
    const bypass = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    spec = try tests.testingAgentSpec(&.{"message_agent"}, "bypass");
    try std.testing.expectEqual(command_domain.AgentStart.failed, try storage.startAgent(bypass.binding, caller.slice(), "run freely", true, &spec, null, .{}));
    try std.testing.expect(try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }) == null);

    try std.testing.expectEqual(@as(u64, 2), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref<>?1 AND workspace=?2 AND provider=(SELECT provider FROM session WHERE session_ref=?1)", .{ caller.slice(), workspace }));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session WHERE parent_ref=?1", .{caller.slice()}));
    {
        var used = std.atomic.Value(u64).init(0);
        const bytes = try tests.testingSessionList(&storage, &tmp, .{}, &used, 77);
        defer std.testing.allocator.free(bytes);
        const listed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
        defer listed.deinit();
        const rows = listed.value.object.get("sessions").?.array.items;
        try std.testing.expectEqual(@as(usize, 3), rows.len);
        var children: usize = 0;
        for (rows) |row| {
            const reference = row.object.get("reference").?.string;
            const first = row.object.get("first_message").?;
            const attached_child = !std.mem.eql(u8, reference, caller.slice()) and
                std.mem.eql(u8, first.object.get("content").?.object.get("bytes").?.string, "14");
            const parent = row.object.get("parent").?;
            if (attached_child) {
                try std.testing.expect(parent == .string);
                try std.testing.expectEqualStrings(caller.slice(), parent.string);
                children += 1;
            } else try std.testing.expect(parent == .null);
            for ([_]protocol.ReportProfile{ .current, .full }) |profile| {
                const report = try testingSessionReportWithProfile(&storage, &tmp, reference, 1024 * 1024, profile);
                defer std.testing.allocator.free(report);
                const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, report, .{});
                defer parsed.deinit();
                const reported_parent = parsed.value.object.get("session").?.object.get("parent").?;
                if (attached_child) {
                    try std.testing.expect(reported_parent == .string);
                    try std.testing.expectEqualStrings(caller.slice(), reported_parent.string);
                } else try std.testing.expect(reported_parent == .null);
            }
        }
        try std.testing.expectEqual(@as(usize, 1), children);
    }
    try std.testing.expectEqual(@as(u64, 2), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM admission m WHERE m.sender_session_ref=?1 AND m.admission_position=1 AND m.command_key LIKE 'rui.core/start_agent/%'", .{caller.slice()}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM admission m JOIN session s ON s.session_ref=m.session_ref JOIN content c ON c.content_id=m.content_id WHERE s.parent_ref=?1 AND c.byte_length=14", .{caller.slice()}));
    try std.testing.expectEqual(@as(u64, 2), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='succeeded'", .{}));
    try std.testing.expectEqual(@as(u64, 2), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='failed'", .{}));
    try std.testing.expectEqual(@as(u64, 2), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE CAST(c.payload AS TEXT) LIKE 'Started %'", .{}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE CAST(c.payload AS TEXT) LIKE 'spec.tools: bash is not one of your tools.%'", .{}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE CAST(c.payload AS TEXT) LIKE 'spec.permissionMode:%'", .{}));
}

test "outbox completion abandons the whole write if either exact guard loses" {
    const sqlite = @import("../sqlite.zig");
    const count = store_testing.sqlite_only.queryU64;
    for ([_]bool{ true, false }) |miss_answer| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        storage.testing_legacy_mail = true;
        defer storage.close() catch unreachable;
        const session = try tests.configurePeerSender(&storage, "claim-race");
        const binding = try tests.proposeMessageAgent(&storage, &tmp, session.slice(), session.slice(), "hello");
        try tests.ClaimedMail.seed(&storage, binding, 1);
        const mail = (try storage.nextDelivery()).?;
        const receipt = try tests.ClaimedMail.reply(&mail, true);
        const position = try count(&storage, "SELECT next_position FROM session_state", .{});
        const contents = try count(&storage, "SELECT count(*) FROM content", .{});
        if (miss_answer) {
            try sqlite.exec(storage.sqliteDatabase(), "CREATE TEMP TRIGGER lose_guard BEFORE UPDATE OF answer ON main.session_outbox BEGIN SELECT RAISE(IGNORE); END");
            try std.testing.expect(try storage.recordReceipt(receipt, .{}));
        } else {
            try sqlite.exec(storage.sqliteDatabase(), "CREATE TEMP TRIGGER lose_guard BEFORE UPDATE OF resolution_code ON main.action_operation BEGIN SELECT RAISE(IGNORE); END");
            try std.testing.expectError(error.CorruptStore, storage.recordReceipt(receipt, .{}));
        }
        try std.testing.expectEqual(position, try count(&storage, "SELECT next_position FROM session_state", .{}));
        try std.testing.expectEqual(contents, try count(&storage, "SELECT count(*) FROM content", .{}));
        try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_outbox WHERE answer IS NULL AND reply_code IS NULL", .{}));
        try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM action_operation WHERE peer_outbox_id=1 AND resolution_code IS NULL", .{}));
    }
}

test "message_agent stops before and after apply keep the real answer and close only a stopped Turn" {
    for ([_]bool{ false, true }) |session_stop| {
        for ([_]bool{ false, true }) |after_apply| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testingStore(&storage, &tmp, std.testing.io);
            storage.testing_legacy_mail = true;
            defer storage.close() catch unreachable;
            const caller = try configureMessagingSession(&storage, "stop-caller");
            const target = try configureTestSession(&storage, "stop-target");
            const binding = try tests.proposeMessageAgent(&storage, &tmp, caller.slice(), target.slice(), "finish");
            const sent = try storage.sendAgentMessage(binding, target.slice(), .{});
            const mail = (try storage.nextDeliveryOnPair(sent.queued)).?;
            if (after_apply) try std.testing.expectEqual(.applied, try store_testing.applyMessage(&storage, &mail, null, .{}));
            if (session_stop) {
                var stop = try completeSessionStop("session-stop", caller.slice());
                try std.testing.expectEqual(.pending, storage.stopSession(&stop, .{}).accepted.completion);
            } else {
                var stop: @import("../../command_input.zig").ActionStopCommand = .{ .action_id = binding.action_id };
                try stop.session.set(caller.slice());
                try stop.key.set("action-stop");
                try std.testing.expect(storage.requestActionStop(&stop, .{}).accepted.resolution == null);
            }
            const count = store_testing.sqlite_only.queryU64;
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code IS NULL AND peer_outbox_id IS NOT NULL", .{}));
            try store_testing.drainPeerMail(&storage);
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='succeeded'", .{}));
            try std.testing.expectEqual(@as(u64, @intFromBool(session_stop)), try count(&storage, "SELECT count(*) FROM turn WHERE outcome_code='cancelled'", .{}));
            try std.testing.expectEqual(@as(u64, @intFromBool(!session_stop)), try count(&storage, "SELECT turn_continues FROM session_state WHERE session_ref=?1", .{caller.slice()}));
        }
    }
}

test "message_agent refuses a replaced target and replays the refusal after its birth changes back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    storage.testing_legacy_mail = true;
    defer storage.close() catch unreachable;
    const caller = try configureMessagingSession(&storage, "birth-caller");
    const target = try configureTestSession(&storage, "birth-target");
    const binding = try tests.proposeMessageAgent(&storage, &tmp, caller.slice(), target.slice(), "old target");
    const sent = try storage.sendAgentMessage(binding, target.slice(), .{});
    const mail = (try storage.nextDeliveryOnPair(sent.queued)).?;
    const change_birth = "UPDATE session SET birth_id=?1 WHERE session_ref=?2";
    try store_testing.sqlite_only.exec(&storage, change_birth, .{ sent.queued.target_seq + 100, target.slice() });
    try std.testing.expectEqual(.applied, try store_testing.applyMessage(&storage, &mail, null, .{}));
    try store_testing.sqlite_only.exec(&storage, change_birth, .{ sent.queued.target_seq, target.slice() });
    try std.testing.expectEqual(.replayed, try store_testing.applyMessage(&storage, &mail, null, .{}));
    try std.testing.expect(try storage.acknowledgeDelivery(&mail, .{}));
    const count = store_testing.sqlite_only.queryU64;
    try std.testing.expectEqual(0, try count(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{target.slice()}));
    try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_outbox WHERE answer=0 AND reply_code='unknown_session'", .{}));
    const api = @import("../../diagnostic_read.zig");
    var request: api.Request = .{ .selector = .{ .one = .{ .action = .{ .id = binding.action_id, .occurrence = 1, .edge = .attempted } } } };
    try request.session.set(caller.slice());
    var page: api.Page = undefined;
    try storage.readDiagnostics(&request, &page);
    try std.testing.expectEqual(1, page.count);
    try std.testing.expectEqual(.answered, page.rows[0].evidence.?.primary.effect);
    try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='failed' AND outcome_text IS NULL", .{}));
}

test "message_agent requires its argument content only until a durable target decision" {
    for ([_]bool{ false, true }) |applied| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        storage.testing_legacy_mail = true;
        defer storage.close() catch unreachable;
        const caller = try configureMessagingSession(&storage, "loss-caller");
        const binding = try tests.proposeMessageAgent(&storage, &tmp, caller.slice(), caller.slice(), "self");
        const sent = try storage.sendAgentMessage(binding, caller.slice(), .{});
        const mail = (try storage.nextDeliveryOnPair(sent.queued)).?;
        if (applied) try std.testing.expectEqual(.applied, try store_testing.applyMessage(&storage, &mail, null, .{}));
        try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{mail.arguments.?.content_id});
        const pending = (try storage.nextDelivery()).?;
        try std.testing.expect(pending.arguments == null);
        if (applied) {
            try store_testing.drainPeerMail(&storage);
            try std.testing.expect(try storage.nextDelivery() == null);
        } else {
            try std.testing.expectError(error.CorruptStore, store_testing.drainPeerMail(&storage));
            try std.testing.expect(!try storage.acknowledgeDelivery(&pending, .{}));
        }
        try std.testing.expectEqual(@as(u64, @intFromBool(applied)), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM admission WHERE sender_session_ref=?1", .{caller.slice()}));
    }
}

test "creation delivery rolls back abort retirement when the answer guard loses" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    storage.testing_legacy_mail = true;
    defer storage.close() catch unreachable;
    const mail = try @import("../tests/creation.zig").postConfigure(&storage);
    try std.testing.expectEqual(.aborted, storage.abortCreate(try command_domain.CreateIdentity.mailKey(&mail), .{}));
    try @import("../sqlite.zig").exec(storage.sqliteDatabase(), "CREATE TEMP TRIGGER lose_guard BEFORE UPDATE OF answer ON main.session_outbox BEGIN SELECT RAISE(IGNORE); END");
    try std.testing.expectError(error.CorruptStore, storage.acknowledgeDelivery(&mail, .{}));
    try std.testing.expect(storage.isFenced());
    try std.testing.expectEqual(1, try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session_child WHERE retired=0", .{}));
    try std.testing.expectEqual(1, try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE answer IS NULL AND reply_code IS NULL", .{}));
}
