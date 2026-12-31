const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const named_scratch = @import("../../named_scratch.zig");
const output_decode = @import("../../output_decode.zig");
const packed_parts = @import("../../packed_parts.zig");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const command_domain = @import("../domain/command.zig");
const content_domain = @import("../domain/content.zig");
const model_settlement_domain = @import("../domain/model_settlement.zig");
const store_testing = @import("../testing.zig");
const mysql_testing = @import("../mysql_testing.zig");
const AttemptBinding = store_core.AttemptBinding;
const action_domain = @import("../domain/action.zig");
const ContentReader = content_domain.ContentReader;
const TestingPage = store_testing.TestingPage;
const ModelFailure = model_settlement_domain.ModelFailure;
const PermissionDecisionReply = command_domain.PermissionDecisionReply;
const completeConfiguration = store_testing.completeConfiguration;
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;
const OutputMetadataWriter = store_testing.OutputMetadataWriter;
const testing_absent_model_evidence = store_testing.testing_absent_model_evidence;
const RoundMeter = shared_fixtures.RoundMeter;
const settleMessagesForTesting = shared_fixtures.settleMessagesForTesting;
const TestingCall = shared_fixtures.TestingCall;
const TestingSessionReport = shared_fixtures.TestingSessionReport;
const admitRetryForTesting = shared_fixtures.admitRetryForTesting;
const configureTestSessionAsk = shared_fixtures.configureTestSessionAsk;
const expectActivityOutcome = shared_fixtures.expectActivityOutcome;
const settleCallsForTesting = shared_fixtures.settleCallsForTesting;
const testingSessionReport = shared_fixtures.testingSessionReport;
const testingSessionReportWithProfile = shared_fixtures.testingSessionReportWithProfile;

test "response-stage model failures require their provenance" {
    inline for (.{ ModelFailure.Correlated, ModelFailure.Rejected }) |Stage| {
        const fields = @typeInfo(Stage).@"struct";
        inline for (fields.field_names, fields.field_attrs) |name, attrs| {
            if (comptime std.mem.eql(u8, name, "evidence")) continue;
            try std.testing.expect(attrs.default_value_ptr == null);
        }
    }
    try std.testing.expect(@hasField(ModelFailure.Correlated, "request_id"));
    try std.testing.expect(@hasField(ModelFailure.Rejected, "request_id"));
    try std.testing.expect(@hasField(ModelFailure.Rejected, "diagnostic"));
    try std.testing.expect(@FieldType(ModelFailure.Rejected, "diagnostic") == []const u8);
}

test "a Bash call the Operation did not offer is rejected and keeps its description" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            var command = try completeConfiguration("unoffered-config", "", "model-a");
            command.configuration.tools.state = .value;
            command.configuration.tools = try .of(&.{});
            const reply = try storage.configure(&command, .{});
            try std.testing.expect(reply == .accepted);
            const session = reply.accepted.session;
            try submitTestMessage(&storage, &tmp, "unoffered-message", "unoffered-message", session.slice(), "classify");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const calls = [_]TestingCall{
                .{ .item_id = "item-1", .name = "shell", .encoded_call_id = "call-1", .decoded_call_id = "call-1", .encoded_arguments = "{\\\"operation\\\":\\\"run\\\",\\\"id\\\":\\\"0123456789abcdef0123456789abcdef\\\",\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"one\\\"}", .decoded_arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run\",\"cmd\":\"one\"}" },
            };
            try settleCallsForTesting(&storage, &tmp, binding, "unoffered-metadata", &calls);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE call_ordinal=0 AND rejection_code='unknown_tool' AND call_label='Run'", .{}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation", .{}));
        }
    }.run);
}

test "terminal call-result import and read failures preserve canonical authority" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var import_tmp = std.testing.tmpDir(.{});
            defer import_tmp.cleanup();
            var import_store: Store = undefined;
            try store_testing.testingStore(case, &import_store, &import_tmp, std.testing.io);
            defer import_store.close() catch unreachable;
            const allocated_session_0 = try configureTestSessionAsk(&import_store, "result-import-config");
            try submitTestMessage(&import_store, &import_tmp, "result-import-message", "result-import-message", allocated_session_0.slice(), "call");
            const import_binding = (try import_store.admitNextModelAttempt(.{})).?.permit.binding;
            const valid_call = [_]TestingCall{.{ .item_id = "import-item", .name = "shell", .encoded_call_id = "import-call", .decoded_call_id = "import-call", .encoded_arguments = "{\\\"operation\\\":\\\"run\\\",\\\"id\\\":\\\"0123456789abcdef0123456789abcdef\\\",\\\"description\\\":\\\"Run no-op command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null}" }};
            try settleCallsForTesting(&import_store, &import_tmp, import_binding, "result-import-metadata", &valid_call);
            var deny: protocol.PermissionDecisionCommand = .{ .action_id = try store_testing.queryU64(&import_store, "SELECT action_id FROM action_operation", .{}) };
            try deny.key.set("result-import-deny");
            try deny.session.set(allocated_session_0.slice());
            try std.testing.expectEqual(PermissionDecisionReply.infrastructure_failure, import_store.decidePermission(&deny, .{ .content_import = true }));
            try std.testing.expect(import_store.isFenced());
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&import_store, "SELECT count(*) FROM command WHERE command_key='result-import-deny'", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&import_store, "SELECT count(*) FROM action_operation WHERE resolution_code IS NULL", .{}));

            var read_tmp = std.testing.tmpDir(.{});
            defer read_tmp.cleanup();
            var read_store: Store = undefined;
            try store_testing.testingStore(case, &read_store, &read_tmp, std.testing.io);
            defer read_store.close() catch unreachable;
            const allocated_session_1 = try configureTestSession(&read_store, "result-read-config");
            try submitTestMessage(&read_store, &read_tmp, "result-read-message", "result-read-message", allocated_session_1.slice(), "call");
            const read_binding = (try read_store.admitNextModelAttempt(.{})).?.permit.binding;
            const rejected_call = [_]TestingCall{.{ .item_id = "read-item", .name = "unknown", .encoded_call_id = "read-call", .decoded_call_id = "read-call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
            try settleCallsForTesting(&read_store, &read_tmp, read_binding, "result-read-metadata", &rejected_call);
            const continuation = (try read_store.admitNextModelAttempt(.{})).?.permit.binding;
            try store_testing.exec(&read_store, "UPDATE content SET private=1 WHERE content_id=(SELECT rejection_content_id FROM model_output_item WHERE call_ordinal IS NOT NULL)", .{});
            var view: TestingPage = undefined;
            view.open(&read_store, continuation);
            defer view.close();
            var position: u64 = 0;
            while (true) {
                const entry = view.nextEntry(position) catch |err| {
                    try std.testing.expectEqual(error.SessionDamaged, err);
                    break;
                } orelse return error.MissingCorruptionFailure;
                position = entry.position;
                if (entry.kind == .tool_results) while (view.nextToolResult() catch |err| {
                    try std.testing.expectEqual(error.SessionDamaged, err);
                    break;
                }) |_| {} else continue;
                break;
            }
            try std.testing.expect(!read_store.isFenced());
        }
    }.run);
}

test "call classification uses the proposing Operation frozen tool set" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            const session = try configureTestSession(&storage, "frozen-call-config");
            var remove_bash: wire_request.ConfigureCommand = .{};
            try remove_bash.key.set("frozen-call-no-tools");
            try remove_bash.session.set(session.slice());
            remove_bash.configuration.tools.state = .value;
            remove_bash.configuration.tools.count = 0;
            try std.testing.expect(try storage.configure(&remove_bash, .{}) == .accepted);
            try submitTestMessage(&storage, &tmp, "frozen-call-message", "frozen-call-message", session.slice(), "classify");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;

            var add_bash: wire_request.ConfigureCommand = .{};
            try add_bash.key.set("frozen-call-add-bash");
            try add_bash.session.set(session.slice());
            add_bash.configuration.tools.state = .value;
            add_bash.configuration.tools = try .of(&.{"shell"});
            try std.testing.expect(try storage.configure(&add_bash, .{}) == .accepted);
            const calls = [_]TestingCall{.{
                .item_id = "frozen-item",
                .name = "shell",
                .encoded_call_id = "frozen-call",
                .decoded_call_id = "frozen-call",
                .encoded_arguments = "{\\\"operation\\\":\\\"run\\\",\\\"id\\\":\\\"0123456789abcdef0123456789abcdef\\\",\\\"description\\\":\\\"Print frozen marker\\\",\\\"cmd\\\":\\\"echo frozen\\\",\\\"timeout_ms\\\":null}",
                .decoded_arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Print frozen marker\",\"cmd\":\"echo frozen\",\"timeout_ms\":null}",
            }};
            try settleCallsForTesting(&storage, &tmp, binding, "frozen-call-metadata", &calls);
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE rejection_code='unknown_tool'", .{}));
        }
    }.run);
}

test "a frozen local call cannot launch inline after the installation is withdrawn during retry" {
    if (!@import("build_options").bundled_tools) return error.SkipZigTest;
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "retry-local-config");
            try submitTestMessage(&storage, &tmp, "retry-input", "retry-message", session.slice(), "retry");
            const original = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(original, .{ .unanswered = .{
                .code = "provider_transport_failure",
                .report = .ofMessage("connection refused"),
            } }, .{ .retryable = .{ .waits_ms = .{ 1, 1, 1 } } }, .{});
            try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=1 WHERE retry_due_at_ms IS NOT NULL", .{});
            try store_testing.exec(&storage, "UPDATE store SET host_tool_set_id=NULL", .{});
            const retry = (try admitRetryForTesting(&storage)).?.permit.binding;
            try std.testing.expectEqual(original.operation_id, retry.operation_id);
            try std.testing.expectEqual(original.attempt_ordinal + 1, retry.attempt_ordinal);
            const capacity = action_domain.Capacity.fromFree(1, false);
            storage.testingLane().ready.distrust();
            _ = try storage.dispatchWork(false, capacity);
            var input: action_domain.ActionExecutionInput = undefined;
            try std.testing.expect(try shared_fixtures.settleLaunchCall(&storage, &tmp, retry, capacity, .{}, &input, false) == null);
            try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation", .{}));
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item item JOIN content args ON args.content_id=item.arguments_content_id JOIN content refusal ON refusal.content_id=item.rejection_content_id " ++
                "WHERE item.rejection_code='unknown_tool' AND item.call_label='Run' AND args.digest=?1 AND refusal.digest=?2", .{ store_testing.Blob{ .bytes = &protocol.contentDigest(shared_fixtures.launch_arguments) }, store_testing.Blob{ .bytes = &protocol.contentDigest(@import("../../call_classification.zig").removed_tool_result) } }));
        }
    }.run);
}

test "a frozen local with a changed or unregistered identity leaves its sibling intact" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_][]const u8{ "bash", "former_tool", "read_image" }) |name| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                const tool_record = @import("../../tool_record.zig");
                const records = store_testing.hostToolRecordsWith(&.{
                    .{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Read a page.", .input_schema = "{\"type\":\"object\"}" },
                    .{ .name = "inspect_page", .owner = .mcp, .server = "docs", .description = "Read a page.", .input_schema = "{\"type\":\"object\"}" },
                });
                var digests: [records.len][32]u8 = undefined;
                for (&records, &digests) |*record, *digest| digest.* = tool_record.recordDigest(record);
                const host: tool_record.HostToolSet = .{ .records = &records, .digests = &digests };
                var storage: Store = undefined;
                try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host });
                defer storage.close() catch unreachable;
                var command = try completeConfiguration("old-config", "", "model-a");
                command.configuration.tools = try .of(&.{ "fetch_page", "inspect_page" });
                const session = (try storage.configure(&command, .{})).accepted.session;
                try submitTestMessage(&storage, &tmp, "old-input", "old-message", session.slice(), "classify");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try store_testing.exec(&storage, "UPDATE tool_record SET name=?1,owner='rui',server='' WHERE name='fetch_page'", .{name});
                var detail: [128]u8 = undefined;
                try store_testing.exec(&storage, "UPDATE tool_set SET detail=?1 WHERE tool_set_id=(SELECT tool_set_id FROM model_call WHERE operation_id=?2)", .{ try std.fmt.bufPrint(&detail, "{{\"rui\":[\"{s}\"],\"mcp\":[\"inspect_page\"]}}", .{name}), model.operation_id });
                const calls = [_]TestingCall{
                    .{ .item_id = "old-item", .name = name, .encoded_call_id = "old", .decoded_call_id = "old", .encoded_arguments = "{\\\"cmd\\\":\\\"true\\\"}", .decoded_arguments = "{\"cmd\":\"true\"}" },
                    .{ .item_id = "valid-item", .name = "inspect_page", .encoded_call_id = "valid", .decoded_call_id = "valid", .encoded_arguments = "{}", .decoded_arguments = "{}" },
                };
                try settleCallsForTesting(&storage, &tmp, model, "old-output", &calls);
                try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item item JOIN content refusal ON refusal.content_id=item.rejection_content_id WHERE item.call_ordinal=0 AND item.rejection_code='unknown_tool' AND refusal.digest=?1", .{store_testing.Blob{ .bytes = &protocol.contentDigest(@import("../../call_classification.zig").removed_tool_result) }}));
                try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE call_ordinal=1", .{}));
                try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation", .{}));
            }
        }
    }.run);
}

test "a frozen local name cannot borrow another installed handler's metadata" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var command = try completeConfiguration("mix-config", "", "model-a");
            command.configuration.tools = try .of(&.{ "read_image", "read_transcript" });
            const configured = try storage.configure(&command, .{});
            if (!@import("build_options").bundled_tools) return std.testing.expectEqual(protocol.ConfigurationRejection.unknown_tool, configured.rejected.code);
            const session = configured.accepted.session;
            try submitTestMessage(&storage, &tmp, "mix-input", "mix-message", session.slice(), "classify");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const description = try store_testing.queryU64(&storage, "SELECT description_content_id FROM tool_record WHERE name='read_transcript'", .{});
            const schema = try store_testing.queryU64(&storage, "SELECT input_schema_content_id FROM tool_record WHERE name='read_transcript'", .{});
            try store_testing.exec(&storage, "UPDATE tool_record SET description_content_id=?1,input_schema_content_id=?2 WHERE name='read_image'", .{ description, schema });
            const calls = [_]TestingCall{
                .{ .item_id = "image", .name = "read_image", .encoded_call_id = "bad", .decoded_call_id = "bad", .encoded_arguments = "{\\\"path\\\":\\\"/image.png\\\"}", .decoded_arguments = "{\"path\":\"/image.png\"}" },
                .{ .item_id = "history", .name = "read_transcript", .encoded_call_id = "valid", .decoded_call_id = "valid", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            };
            try settleCallsForTesting(&storage, &tmp, model, "mixed-output", &calls);
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE call_ordinal=0 AND rejection_code='unknown_tool'", .{}));
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation", .{}));
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE call_ordinal=1", .{}));
        }
    }.run);
}

test "a frozen local clock is callable only for a saved codec requiring the private read" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            const Route = struct { provider: protocol.Provider, route: protocol.Route, change: enum { none, before_settlement, before_reopen } = .none };
            for ([_]Route{
                .{ .provider = .codex, .route = .chatgpt_device },
                .{ .provider = .chatgpt, .route = .chatgpt_plan },
                .{ .provider = .codex, .route = .chatgpt_device, .change = .before_settlement },
                .{ .provider = .codex, .route = .chatgpt_device, .change = .before_reopen },
            }) |case| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                var served: protocol.Served = .{};
                try served.put(protocol.servedEntry(case.provider, case.route));
                try store_testing.testingStoreWith(engine, &storage, &tmp, std.testing.io, .{ .served = served });
                var opened = true;
                defer if (opened) storage.close() catch unreachable;
                var command = try completeConfiguration("clock-config", "", "gpt-6.3-astra");
                try command.configuration.provider.value.set(@tagName(case.provider));
                command.configuration.reasoning_effort.state = .value;
                try command.configuration.reasoning_effort.value.set("persistent");
                command.configuration.tools = try .of(&.{});
                const configured = try storage.configure(&command, .{});
                if (!@import("build_options").bundled_tools) {
                    try std.testing.expectEqual(protocol.ConfigurationRejection.connection_unserved, configured.rejected.code);
                    try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
                    continue;
                }
                const session = configured.accepted.session;
                try submitTestMessage(&storage, &tmp, "clock-input", "clock-message", session.slice(), "time");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                if (case.change == .before_settlement) try store_testing.exec(&storage, "UPDATE session_revision SET codec='openai-responses/1'", .{});
                const call: TestingCall = .{ .item_id = "clock", .name = "curr_time", .encoded_call_id = "time", .decoded_call_id = "time", .encoded_arguments = "{}", .decoded_arguments = "{}" };
                try settleCallsForTesting(&storage, &tmp, model, "clock-output", &.{call});
                try std.testing.expectEqual(@as(u64, @intFromBool(case.change != .before_settlement)), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation", .{}));
                try std.testing.expectEqual(@as(u64, @intFromBool(case.change == .before_settlement)), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE rejection_code='unknown_tool'", .{}));
                if (case.change == .before_settlement) continue;
                if (case.change == .before_reopen) try store_testing.exec(&storage, "UPDATE session_revision SET codec='openai-responses/1'", .{});
                try storage.close();
                opened = false;
                try store_testing.testingStoreWith(engine, &storage, &tmp, std.testing.io, .{ .served = served });
                opened = true;
                try @import("../opening.zig").retireUnavailable(&storage);
                const work = try storage.nextCoreWork(.fromFree(1, false));
                if (case.change == .before_reopen) {
                    try std.testing.expect(work == null);
                    try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='failed' AND attempt_at IS NULL", .{}));
                } else {
                    try std.testing.expectEqual(.curr_time, work.?.action.tool);
                    try std.testing.expectEqual(model.operation_id, work.?.action.binding.parent_operation_id);
                }
            }
        }
    }.run);
}

test "duplicate trustworthy call identity rolls back every imported consequence" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            const session = try configureTestSession(&storage, "duplicate-call-config");
            try submitTestMessage(&storage, &tmp, "duplicate-call-message", "duplicate-call-message", session.slice(), "duplicate");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const calls = [_]TestingCall{
                .{ .item_id = "duplicate-item-1", .name = "shell", .encoded_call_id = "same-call", .decoded_call_id = "same-call", .encoded_arguments = "{\\\"operation\\\":\\\"run\\\",\\\"id\\\":\\\"0123456789abcdef0123456789abcdef\\\",\\\"description\\\":\\\"Run first command\\\",\\\"cmd\\\":\\\"one\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run first command\",\"cmd\":\"one\",\"timeout_ms\":null}" },
                .{ .item_id = "duplicate-item-2", .name = "shell", .encoded_call_id = "same-call", .decoded_call_id = "same-call", .encoded_arguments = "{\\\"operation\\\":\\\"run\\\",\\\"id\\\":\\\"0123456789abcdef0123456789abcdef\\\",\\\"description\\\":\\\"Run second command\\\",\\\"cmd\\\":\\\"two\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run second command\",\"cmd\":\"two\",\"timeout_ms\":null}" },
            };
            try std.testing.expectError(
                error.InvalidProviderEnvelope,
                settleCallsForTesting(&storage, &tmp, binding, "duplicate-call-metadata", &calls),
            );
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE call_ordinal IS NOT NULL", .{}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE call_ordinal IS NOT NULL", .{}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation", .{}));
        }
    }.run);
}

test "a call id repeated in a later call batch fails the settlement" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "repeat-call-config");
            try submitTestMessage(&storage, &tmp, "repeat-call-input", "repeat-call-key", session.slice(), "repeat");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var item_ids: [65][16]u8 = undefined;
            var call_ids: [65][16]u8 = undefined;
            var calls: [65]TestingCall = undefined;
            for (&calls, &item_ids, &call_ids, 0..) |*call, *item_id, *call_id, index| {
                const id = try std.fmt.bufPrint(call_id, "call-{d}", .{if (index == 64) 0 else index});
                call.* = .{
                    .item_id = try std.fmt.bufPrint(item_id, "item-{d}", .{index}),
                    .name = "shell",
                    .encoded_call_id = id,
                    .decoded_call_id = id,
                    .encoded_arguments = "{\\\"operation\\\":\\\"run\\\",\\\"id\\\":\\\"0123456789abcdef0123456789abcdef\\\",\\\"description\\\":\\\"Run it\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}",
                    .decoded_arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run it\",\"cmd\":\"true\",\"timeout_ms\":null}",
                };
            }
            try std.testing.expectError(error.InvalidProviderEnvelope, settleCallsForTesting(&storage, &tmp, binding, "repeat-call", &calls));
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE call_ordinal IS NOT NULL", .{}));
        }
    }.run);
}

fn chatChunk(comptime delta: []const u8, comptime finish_reason: []const u8) []const u8 {
    return "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"created\":1,\"model\":\"provider-model\",\"choices\":[{\"index\":0,\"delta\":" ++ delta ++ ",\"finish_reason\":" ++ finish_reason ++ "}],\"usage\":null}\n\n";
}

const chat_end = "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"created\":1,\"model\":\"provider-model\",\"choices\":[],\"usage\":{\"prompt_tokens\":20,\"completion_tokens\":9,\"total_tokens\":29}}\n\n" ++
    "data: [DONE]\n\n";

fn messagesEvents(comptime events: []const []const u8) []const u8 {
    comptime var stream: []const u8 = "";
    inline for (events) |event| stream = stream ++ "data: " ++ event ++ "\n\n";
    return stream;
}

fn responsesCalls(comptime first_id: []const u8, comptime second_id: []const u8) []const u8 {
    return "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"" ++ first_id ++ "\",\"status\":\"completed\",\"name\":\"lookup\",\"call_id\":\"call-a\",\"arguments\":\"{}\"}}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"function_call\",\"id\":\"" ++ second_id ++ "\",\"status\":\"completed\",\"name\":\"lookup\",\"call_id\":\"call-b\",\"arguments\":\"{}\"}}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"response-1\",\"status\":\"completed\",\"output\":[]}}\n\n";
}

fn settleStreamForTesting(storage: *Store, tmp: *std.testing.TmpDir, binding: AttemptBinding, codec: protocol.Codec, bytes: []const u8) !void {
    const source = try tmp.dir.createFile(std.testing.io, "stream-response", .{ .read = true });
    defer source.close(std.testing.io);
    try source.writeStreamingAll(std.testing.io, bytes);
    var root: [protocol.max_store_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root);
    var used: std.atomic.Value(u64) = .init(0);
    var retained: ?named_scratch.Owner = null;
    var metadata = try OutputMetadataWriter.init(std.testing.io, root[0..root_length], "stream-metadata", .{ .used = &used, .limit = bytes.len + (1 << 20) }, .{}, &retained);
    defer metadata.deinit();
    var event_data: output_decode.EventData = undefined;
    try event_data.init(std.testing.io, root[0..root_length], "stream-event-data", .{ .used = &used, .limit = bytes.len + (1 << 20) }, false, &retained);
    defer event_data.deinit();
    var interpreted: output_decode.Interpretation = undefined;
    output_decode.interpret(output_decode.testingInterpret(), codec, std.testing.io, source, bytes.len, &metadata, &event_data, .assistant_response, .{}, output_decode.testingProviderFailure(), &interpreted);
    const accepted = switch (interpreted) {
        .accepted => |*accepted| accepted,
        .rejected => |rejected| return rejected.reason,
    };
    const validated = &accepted.output;
    try storage.settleModelSuccess(binding, &.{
        .source = validated.source,
        .source_length = validated.source_length,
        .metadata = metadata.file,
        .item_count = validated.item_count,
        .call_count = validated.call_count,
        .returned_effort = validated.returned_effort,
        .answer_item_ordinal = validated.answer_item_ordinal,
        .answer_length = validated.answer_length,
        .answer_digest = validated.answer_digest,
        .ending = validated.ending,
        .model_evidence = accepted.model_evidence,
        .request_id = .{},
    }, .{});
}

const StreamItems = struct {
    codec: protocol.Codec,
    stream: []const u8,
    expect: union(enum) { settled: u64, refused },
};

const stream_item_cases = [_]StreamItems{
    .{ .codec = .@"openai-chat-completions/1", .expect = .{ .settled = 2 }, .stream = chatChunk("{\"role\":\"assistant\",\"content\":\"Looking.\"}", "null") ++
        chatChunk("{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{}\"}}]}", "null") ++
        chatChunk("{}", "\"tool_calls\"") ++ chat_end },
    .{ .codec = .@"openai-chat-completions/1", .expect = .{ .settled = 2 }, .stream = chatChunk("{\"role\":\"assistant\",\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{}\"}},{\"index\":1,\"id\":\"call_2\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}", "null") ++
        chatChunk("{}", "\"tool_calls\"") ++ chat_end },
    .{ .codec = .@"anthropic-messages/1", .expect = .{ .settled = 2 }, .stream = messagesEvents(&.{
        "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"provider-model\",\"content\":[],\"stop_reason\":null,\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}}",
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Looking.\"}}",
        "{\"type\":\"content_block_stop\",\"index\":0}",
        "{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"lookup\",\"input\":{}}}",
        "{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{}\"}}",
        "{\"type\":\"content_block_stop\",\"index\":1}",
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":4}}",
        "{\"type\":\"message_stop\"}",
    }) },
    .{ .codec = .@"openai-responses/1", .expect = .{ .settled = 2 }, .stream = responsesCalls("item-1", "item-2") },
    .{ .codec = .@"openai-responses/1", .expect = .refused, .stream = responsesCalls("item-1", "item-1") },
};

test "every item of a recorded stream settles under its own identity, and a provider's repeated item id is refused" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for (stream_item_cases, 0..) |stream_case, at| {
                errdefer std.debug.print("case {d}\n", .{at});
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "stream-item-config");
                try submitTestMessage(&storage, &tmp, "stream-item-input", "stream-item-key", session.slice(), "look");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const settled = settleStreamForTesting(&storage, &tmp, binding, stream_case.codec, stream_case.stream);
                const items = "SELECT count(DISTINCT item_id_digest) FROM model_output_item WHERE operation_id=?1";
                switch (stream_case.expect) {
                    .settled => |count| {
                        try settled;
                        try std.testing.expectEqual(count, try store_testing.queryU64(&storage, items, .{binding.operation_id}));
                        try std.testing.expectEqual(count, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE operation_id=?1", .{binding.operation_id}));
                    },
                    .refused => {
                        try std.testing.expectError(error.InvalidProviderEnvelope, settled);
                        try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item", .{}));
                    },
                }
            }
        }
    }.run);
}

const OversizedItem = struct {
    const Item = union(enum) {
        reasoning: usize,
        message: struct { parts: usize, blank: bool = false },
        find_in_page,
        failed_search,
        done,
    };
    const parts = 300;
    const usage_json = "{\"input_tokens\":400,\"output_tokens\":7,\"input_tokens_details\":{\"cached_tokens\":100}}";

    items: []const Item = &.{ .{ .reasoning = parts }, .done },
    answer: u64 = 1,
    empty_answer: bool = false,
    usage: bool = false,
    bytes: [8][]u8 = undefined,
    built: usize = 0,

    fn text(index: usize, buffer: *[16]u8) []const u8 {
        const shown: usize = switch (index) {
            280 => 3,
            290 => 285,
            else => index,
        };
        return std.fmt.bufPrint(buffer, "summary {d}", .{shown}) catch unreachable;
    }

    fn messageText(index: usize, blank: bool, buffer: *[16]u8) []const u8 {
        if (blank) return " ";
        return std.fmt.bufPrint(buffer, "w{d} ", .{index}) catch unreachable;
    }

    fn build(output: *OversizedItem) !void {
        errdefer output.deinit();
        for (output.items, 0..) |item, ordinal| {
            var json: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer json.deinit();
            const writer = &json.writer;
            switch (item) {
                .reasoning => |count| {
                    try writer.print("{{\"type\":\"reasoning\",\"id\":\"item{d}\",\"summary\":[", .{ordinal});
                    for (0..count) |index| {
                        var buffer: [16]u8 = undefined;
                        try writer.print("{s}{{\"type\":\"summary_text\",\"text\":\"{s}\"}}", .{ if (index == 0) "" else ",", text(index, &buffer) });
                    }
                    try writer.writeAll("],\"encrypted_content\":\"opaque\"}");
                },
                .message => |message| {
                    try writer.print("{{\"type\":\"message\",\"id\":\"item{d}\",\"role\":\"assistant\",\"content\":[", .{ordinal});
                    for (0..message.parts) |index| {
                        var buffer: [16]u8 = undefined;
                        try writer.print("{s}{{\"type\":\"output_text\",\"text\":\"{s}\",\"n\":{d}}}", .{ if (index == 0) "" else ",", messageText(index, message.blank, &buffer), index });
                    }
                    try writer.writeAll("]}");
                },
                .find_in_page => try writer.print("{{\"type\":\"web_search_call\",\"id\":\"item{d}\",\"action\":{{\"type\":\"find_in_page\",\"url\":\"ziglang.org\",\"pattern\":\"Io\"}}}}", .{ordinal}),
                .failed_search => try writer.print("{{\"type\":\"web_search_call\",\"id\":\"item{d}\",\"status\":\"failed\",\"action\":{{\"type\":\"search\",\"query\":\"zig\"}}}}", .{ordinal}),
                .done => try writer.writeAll("{\"type\":\"message\",\"id\":\"answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}"),
            }
            output.bytes[ordinal] = try json.toOwnedSlice();
            output.built += 1;
        }
    }

    fn deinit(output: *OversizedItem) void {
        for (output.bytes[0..output.built]) |bytes| std.testing.allocator.free(bytes);
        output.built = 0;
    }

    fn wholeText(item: Item, writer: *std.Io.Writer) !void {
        switch (item) {
            .message => |message| for (0..message.parts) |index| {
                var buffer: [16]u8 = undefined;
                try writer.writeAll(messageText(index, message.blank, &buffer));
            },
            .done => try writer.writeAll("done"),
            .reasoning, .find_in_page, .failed_search => unreachable,
        }
    }

    fn settle(output: *const OversizedItem, storage: *Store, tmp: *std.testing.TmpDir, binding: AttemptBinding, changed: ?usize) !void {
        const source = try tmp.dir.createFile(std.testing.io, "oversized-output", .{ .read = true, .truncate = true });
        defer source.close(std.testing.io);
        var root: [protocol.max_store_bytes]u8 = undefined;
        const root_length = try tmp.dir.realPath(std.testing.io, &root);
        var used: std.atomic.Value(u64) = .init(0);
        var retained: ?named_scratch.Owner = null;
        var metadata = try OutputMetadataWriter.init(std.testing.io, root[0..root_length], "oversized-metadata", .{ .used = &used, .limit = 1 << 21 }, .{}, &retained);
        defer metadata.deinit();
        var offset: u64 = 0;
        for (output.bytes[0..output.built], 0..) |bytes, ordinal| {
            try source.writeStreamingAll(std.testing.io, bytes);
            try source.sync(std.testing.io);
            _ = try output_decode.recordItemForTesting(&metadata, source, offset, bytes.len, ordinal, .assistant_response);
            offset += bytes.len;
        }
        if (output.usage) {
            try source.writeStreamingAll(std.testing.io, usage_json);
            try source.sync(std.testing.io);
            try metadata.append(&.{
                .tag = .usage,
                .start = offset,
                .length = usage_json.len,
                .content_digest = protocol.contentDigest(usage_json),
                .usage = try output_decode.readUsageForTesting(std.testing.io, source, offset, usage_json.len),
            });
            offset += usage_json.len;
        }
        try metadata.sealForRead();
        if (changed) |index| {
            var buffer: [16]u8 = undefined;
            var needle: [24]u8 = undefined;
            const quoted = try std.fmt.bufPrint(&needle, "\"{s}\"", .{text(index, &buffer)});
            const at = std.mem.find(u8, output.bytes[0], quoted).?;
            try source.writePositionalAll(std.testing.io, "#", at + 1);
            try source.sync(std.testing.io);
        }
        var answer: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer answer.deinit();
        if (!output.empty_answer) try wholeText(output.items[output.answer], &answer.writer);
        try storage.settleModelSuccess(binding, &.{
            .source = source,
            .source_length = offset,
            .metadata = metadata.file,
            .item_count = output.built,
            .call_count = 0,
            .answer_item_ordinal = output.answer,
            .answer_length = answer.written().len,
            .answer_digest = protocol.contentDigest(answer.written()),
            .ending = .whole,
            .model_evidence = testing_absent_model_evidence,
            .request_id = .{},
        }, .{});
    }

    fn contentId(storage: *Store, bytes: []const u8, private: bool) !u64 {
        return store_testing.queryU64(storage, "SELECT content_id FROM content WHERE digest=?1 AND byte_length=?2 AND private=?3", .{ store_testing.Blob{ .bytes = &protocol.contentDigest(bytes) }, bytes.len, @intFromBool(private) });
    }

    fn expectSaved(output: *const OversizedItem, storage: *Store, operation: u64) !void {
        var overflow: usize = 0;
        var messages: usize = 0;
        for (output.items, 0..) |item, ordinal| {
            const part_count: usize = switch (item) {
                .reasoning => |count| count,
                .message => |message| message.parts,
                .done => 1,
                .find_in_page, .failed_search => 0,
            };
            const count = if (item == .find_in_page or item == .failed_search) 1 else part_count;
            const empty_bag = if (item == .reasoning or item == .done) try contentId(storage, "", true) else 0;
            var summaries: std.AutoHashMapUnmanaged(u64, void) = .empty;
            defer summaries.deinit(std.testing.allocator);
            var page: [packed_parts.capacity]packed_parts.Part = undefined;
            var expected_bytes: usize = 0;
            for (0..count) |index| {
                var buffer: [16]u8 = undefined;
                const slot = index % page.len;
                page[slot] = switch (item) {
                    .reasoning => blk: {
                        const summary = text(index, &buffer);
                        expected_bytes += summary.len;
                        const id = try contentId(storage, summary, false);
                        try summaries.put(std.testing.allocator, id, {});
                        break :blk .{ .ordinal = index, .array = 2, .kind = 3, .text_content_id = id, .extras_content_id = empty_bag };
                    },
                    .message => |message| blk: {
                        const length = messageText(index, message.blank, &buffer).len;
                        const bag = try std.fmt.bufPrint(&buffer, "\"n\":{d}", .{index});
                        expected_bytes += length + bag.len;
                        break :blk .{ .ordinal = index, .array = 1, .kind = 1, .text_length = length, .extras_content_id = try contentId(storage, bag, true) };
                    },
                    .done => .{ .ordinal = 0, .array = 1, .kind = 1, .text_length = 4, .extras_content_id = empty_bag },
                    .find_in_page, .failed_search => .{ .ordinal = 0, .array = 3, .kind = 0, .extras_content_id = try contentId(storage, if (item == .find_in_page) "ziglang.org" else "zig", false) },
                };
                if (slot + 1 != page.len and index + 1 != count) continue;
                var bytes: [packed_parts.max_bytes]u8 = undefined;
                const expected = try packed_parts.encode(packed_parts.pageIndex(index), page[0 .. slot + 1], &bytes);
                if (index < page.len) {
                    try std.testing.expectEqual(1, try store_testing.queryU64(storage, "SELECT count(*) FROM conversation_entry WHERE source_operation_id=?1 AND source_item_ordinal=?2 AND item_parts=?3", .{ operation, ordinal, expected }));
                } else {
                    overflow += 1;
                    try std.testing.expectEqual(1, try store_testing.queryU64(storage, "SELECT count(*) FROM model_output_page WHERE operation_id=?1 AND item_ordinal=?2 AND first_ordinal=?3 AND item_parts=?4", .{ operation, ordinal, index - slot, expected }));
                }
            }
            if (item == .done) expected_bytes = 4;
            try std.testing.expectEqual(expected_bytes, try store_testing.queryU64(storage, "SELECT item_part_bytes FROM conversation_entry WHERE source_operation_id=?1 AND source_item_ordinal=?2", .{ operation, ordinal }));
            if (item == .reasoning and count == parts) try std.testing.expectEqual(parts - 2, summaries.count());
            switch (item) {
                .reasoning => try std.testing.expectEqual(1, try store_testing.queryU64(storage, "SELECT count(*) FROM model_output_item i JOIN content b ON b.content_id=i.extras_content_id " ++
                    "WHERE i.operation_id=?1 AND i.item_ordinal=?2 AND i.message_content_id IS NULL AND i.hosted_action IS NULL AND b.private=1", .{ operation, ordinal })),
                .find_in_page, .failed_search => {
                    try std.testing.expectEqual(1, try store_testing.queryU64(storage, "SELECT count(*) FROM model_output_item i JOIN content b ON b.content_id=i.extras_content_id " ++
                        "WHERE i.operation_id=?1 AND i.item_ordinal=?2 AND i.message_content_id IS NULL AND i.hosted_action=?3 AND i.call_failed=?4 AND b.private=1", .{
                        operation,
                        ordinal,
                        @as(u64, if (item == .find_in_page) 3 else 1),
                        @intFromBool(item == .failed_search),
                    }));
                    const pattern_digest = protocol.contentDigest("Io");
                    try std.testing.expectEqual(@as(u64, if (item == .find_in_page) 1 else 0), try store_testing.queryU64(storage, "SELECT count(*) FROM model_output_item i JOIN content c ON c.content_id=i.hosted_pattern_content_id " ++
                        "WHERE i.operation_id=?1 AND i.item_ordinal=?2 AND c.private=0 AND c.digest=?3", .{ operation, ordinal, store_testing.Blob{ .bytes = &pattern_digest } }));
                },
                .message, .done => {
                    messages += 1;
                    var whole: std.Io.Writer.Allocating = .init(std.testing.allocator);
                    defer whole.deinit();
                    try wholeText(item, &whole.writer);
                    const digest = protocol.contentDigest(whole.written());
                    try std.testing.expectEqual(1, try store_testing.queryU64(storage, "SELECT count(*) FROM model_output_item i JOIN content c ON c.content_id=i.message_content_id JOIN content b ON b.content_id=i.extras_content_id " ++
                        "WHERE i.operation_id=?1 AND i.item_ordinal=?2 AND c.digest=?3 AND c.byte_length=?4 AND c.private=0 AND b.private=1", .{ operation, ordinal, store_testing.Blob{ .bytes = &digest }, whole.written().len }));
                    var reader: ContentReader = undefined;
                    reader.open(try storage.openContent(storage.bind(), .{ .digest = digest, .length = whole.written().len }));
                    defer reader.close();
                    var saved: [4096]u8 = undefined;
                    var length: usize = 0;
                    while (length < whole.written().len) {
                        const read = try reader.read(length, saved[length..]);
                        if (read == 0) break;
                        length += read;
                    }
                    try std.testing.expectEqualStrings(whole.written(), saved[0..length]);
                },
            }
        }
        try std.testing.expectEqual(overflow, try store_testing.queryU64(storage, "SELECT count(*) FROM model_output_page WHERE operation_id=?1", .{operation}));
        try std.testing.expectEqual(output.items.len, try store_testing.queryU64(storage, "SELECT count(*) FROM model_output_item WHERE operation_id=?1 AND " ++
            "session_position-item_ordinal=(SELECT min(session_position) FROM model_output_item WHERE operation_id=?1)", .{operation}));
        try std.testing.expectEqual(output.items.len, try store_testing.queryU64(storage, "SELECT count(*) FROM model_output_item WHERE operation_id=?1", .{operation}));
        try std.testing.expectEqual(messages, try store_testing.queryU64(storage, "SELECT count(*) FROM conversation_entry e JOIN model_output_item i ON i.operation_id=e.source_operation_id AND i.item_ordinal=e.source_item_ordinal " ++
            "WHERE e.source_operation_id=?1 AND e.content_id IS NULL AND i.message_content_id IS NOT NULL AND e.session_position=i.session_position", .{operation}));
        try std.testing.expectEqual(messages, try store_testing.queryU64(storage, "SELECT count(*) FROM conversation_entry WHERE source_operation_id=?1 AND entry_kind=3", .{operation}));
        try std.testing.expectEqual(output.items.len, try store_testing.queryU64(storage, "SELECT count(*) FROM conversation_entry e JOIN model_output_item i ON i.operation_id=e.source_operation_id " ++
            "AND i.item_ordinal=e.source_item_ordinal AND i.session_position=e.session_position WHERE e.source_operation_id=?1", .{operation}));
        var answer: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer answer.deinit();
        if (!output.empty_answer) try wholeText(output.items[output.answer], &answer.writer);
        try std.testing.expectEqual(1, try store_testing.queryU64(storage, "SELECT count(*) FROM model_call o JOIN content c ON c.content_id=o.resolution_content_id " ++
            "WHERE o.operation_id=?1 AND o.output_item_count=?2 AND c.digest=?3 AND c.byte_length=?4", .{ operation, output.items.len, store_testing.Blob{ .bytes = &protocol.contentDigest(answer.written()) }, answer.written().len }));
        if (output.usage) {
            try std.testing.expectEqual(1, try store_testing.queryU64(storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND usage_uncached_tokens=300 AND usage_cache_read_tokens=100 AND usage_cache_write_tokens=0 AND usage_output_tokens=7", .{operation}));
        } else try std.testing.expectEqual(1, try store_testing.queryU64(storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND usage_output_tokens IS NULL", .{operation}));
        try std.testing.expect(!storage.isFenced());
    }
};

test "an item with more content than a batch holds saves each part's own text, and shares repeated ones" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "oversized-config");
            try submitTestMessage(&storage, &tmp, "oversized-input", "oversized-key", session.slice(), "wide");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var item: OversizedItem = .{};
            try item.build();
            defer item.deinit();
            const contents = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
            const rounds = storage.testing_content_work.rounds;
            try item.settle(&storage, &tmp, binding, null);
            try std.testing.expectEqual(4, storage.testing_content_work.rounds - rounds);
            const operation = binding.operation_id;
            try item.expectSaved(&storage, operation);
            for (0..OversizedItem.parts) |index| {
                var buffer: [16]u8 = undefined;
                const text = OversizedItem.text(index, &buffer);
                const digest = protocol.contentDigest(text);
                var reader: ContentReader = undefined;
                reader.open(try storage.openContent(storage.bind(), .{ .digest = digest, .length = text.len }));
                defer reader.close();
                var bytes: [16]u8 = undefined;
                try std.testing.expectEqualStrings(text, bytes[0..try reader.read(0, &bytes)]);
            }
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry e JOIN model_output_item i ON i.operation_id=e.source_operation_id AND i.item_ordinal=e.source_item_ordinal " ++
                "WHERE e.source_operation_id=?1 AND e.source_item_ordinal=1 AND i.session_position=e.session_position", .{operation}));
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND resolution_code IS NOT NULL AND output_item_count=2", .{operation}));
            try std.testing.expectEqual(contents + 302, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "an item with more content than a batch holds saves nothing when a part after the batch's own fails" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "oversized-fail-config");
            try submitTestMessage(&storage, &tmp, "oversized-fail-input", "oversized-fail-key", session.slice(), "wide");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var item: OversizedItem = .{};
            try item.build();
            defer item.deinit();
            const contents = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
            try std.testing.expectError(error.OutputSourceChanged, item.settle(&storage, &tmp, binding, 295));
            try std.testing.expect(storage.isFenced());
            try std.testing.expectEqual(contents, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
            try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_page", .{}));
            try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE source_operation_id=?1 AND item_parts IS NOT NULL", .{binding.operation_id}));
            try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE call_ordinal IS NOT NULL", .{}));
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND resolution_code IS NULL", .{binding.operation_id}));
        }
    }.run);
}

test "an item cut across settlement batches saves what the same output saves whole" {
    const Case = struct { name: []const u8, output: OversizedItem, rounds: u16 };
    const cases = [_]Case{
        .{ .name = "an answer cut twice", .output = .{ .items = &.{.{ .message = .{ .parts = 600 } }}, .answer = 0 }, .rounds = 4 },
        .{ .name = "an empty answer cut twice", .output = .{ .items = &.{.{ .message = .{ .parts = 600, .blank = true } }}, .answer = 0, .empty_answer = true }, .rounds = 4 },
        .{ .name = "an empty answer cut only for its empty text", .output = .{ .items = &.{.{ .message = .{ .parts = 255, .blank = true } }}, .answer = 0, .empty_answer = true }, .rounds = 3 },
        .{ .name = "web search calls around a later reasoning item, then usage", .output = .{ .items = &.{ .find_in_page, .{ .reasoning = OversizedItem.parts }, .failed_search, .done }, .answer = 3, .usage = true }, .rounds = 5 },
        .{ .name = "reasoning cut twice", .output = .{ .items = &.{ .{ .reasoning = 600 }, .done }, .answer = 1 }, .rounds = 5 },
        .{ .name = "a later answer cut once, then a web search call and usage", .output = .{ .items = &.{ .{ .reasoning = 5 }, .{ .message = .{ .parts = OversizedItem.parts } }, .find_in_page }, .answer = 1, .usage = true }, .rounds = 5 },
    };
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for (cases) |entry| {
                errdefer std.debug.print("case: {s}\n", .{entry.name});
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "cut-config");
                try submitTestMessage(&storage, &tmp, "cut-input", "cut-key", session.slice(), "wide");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                var output = entry.output;
                try output.build();
                defer output.deinit();
                const rounds = storage.testing_content_work.rounds;
                try output.settle(&storage, &tmp, binding, null);
                try std.testing.expectEqual(entry.rounds, storage.testing_content_work.rounds - rounds);
                try output.expectSaved(&storage, binding.operation_id);
            }
        }
    }.run);
}

test "valid and rejected call populations grow independently" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const population = 128;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            var valid_item_storage: [population][24]u8 = undefined;
            var valid_call_storage: [population][24]u8 = undefined;
            var rejected_item_storage: [population][24]u8 = undefined;
            var rejected_call_storage: [population][24]u8 = undefined;
            var valid_calls: [population]TestingCall = undefined;
            var rejected_calls: [population]TestingCall = undefined;
            for (0..population) |index| {
                const valid_item = try std.fmt.bufPrint(&valid_item_storage[index], "valid-item-{d}", .{index});
                const valid_call = try std.fmt.bufPrint(&valid_call_storage[index], "valid-call-{d}", .{index});
                valid_calls[index] = .{
                    .item_id = valid_item,
                    .name = "shell",
                    .encoded_call_id = valid_call,
                    .decoded_call_id = valid_call,
                    .encoded_arguments = "{\\\"operation\\\":\\\"run\\\",\\\"id\\\":\\\"0123456789abcdef0123456789abcdef\\\",\\\"description\\\":\\\"Run no-op command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}",
                    .decoded_arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null}",
                };
                const rejected_item = try std.fmt.bufPrint(&rejected_item_storage[index], "rejected-item-{d}", .{index});
                const rejected_call = try std.fmt.bufPrint(&rejected_call_storage[index], "rejected-call-{d}", .{index});
                rejected_calls[index] = .{
                    .item_id = rejected_item,
                    .name = "unknown",
                    .encoded_call_id = rejected_call,
                    .decoded_call_id = rejected_call,
                    .encoded_arguments = "{}",
                    .decoded_arguments = "{}",
                };
            }

            const allocated_session_0 = try configureTestSession(&storage, "valid-growth-config");
            try submitTestMessage(&storage, &tmp, "valid-growth-message", "valid-growth-message", allocated_session_0.slice(), "valid");
            const valid_binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, valid_binding, "valid-growth-metadata", &valid_calls);
            try std.testing.expectEqual(@as(u64, population), (try storage.inspectSessionForTesting(allocated_session_0.slice())).action_count);
            const valid_report_bytes = try testingSessionReport(&storage, &tmp, allocated_session_0.slice(), 1024 * 1024);
            defer std.testing.allocator.free(valid_report_bytes);
            const valid_report = try std.json.parseFromSlice(TestingSessionReport, std.testing.allocator, valid_report_bytes, .{ .ignore_unknown_fields = true });
            defer valid_report.deinit();
            try std.testing.expectEqual(@as(usize, population), valid_report.value.actions.unresolved.len);

            const allocated_session_1 = try configureTestSession(&storage, "rejected-growth-config");
            try submitTestMessage(&storage, &tmp, "rejected-growth-message", "rejected-growth-message", allocated_session_1.slice(), "rejected");
            const rejected_binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, rejected_binding, "rejected-growth-metadata", &rejected_calls);
            const rejected = try storage.inspectSessionForTesting(allocated_session_1.slice());
            try std.testing.expectEqual(@as(u64, 0), rejected.action_count);
            try std.testing.expectEqual(@as(u64, population), rejected.rejected_call_count);
            const rejected_report_bytes = try testingSessionReport(&storage, &tmp, allocated_session_1.slice(), 1024 * 1024);
            defer std.testing.allocator.free(rejected_report_bytes);
            const rejected_report = try std.json.parseFromSlice(TestingSessionReport, std.testing.allocator, rejected_report_bytes, .{ .ignore_unknown_fields = true });
            defer rejected_report.deinit();
            try std.testing.expectEqual(@as(usize, population), rejected_report.value.rejected_calls.items.len);
        }
    }.run);
}

test "settlement after reopen closes only the current call and leaves a later Turn untouched" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            const first = initial: {
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "settle-config");
                try submitTestMessage(&storage, &tmp, "settle-first", "first-message", session.slice(), "first");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try expectOpenCall(&storage, binding);
                break :initial .{ .session = session, .binding = binding };
            };
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            try expectOpenCall(&storage, first.binding);
            try settleMessagesForTesting(&storage, &tmp, first.binding, 1, false, null);
            try submitTestMessage(&storage, &tmp, "settle-second", "second-message", first.session.slice(), "second");
            const second = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expect(second.turn_id != first.binding.turn_id);
            try std.testing.expectError(error.StaleAttemptBinding, settleMessagesForTesting(&storage, &tmp, first.binding, 1, false, null));
            try expectOpenCall(&storage, second);
            try storage.settleModelAttemptFailure(second, .{ .uncorrelated = "provider_http_422" }, .ordinary, .{});
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_state WHERE open_operation_id IS NOT NULL OR open_turn_id IS NOT NULL", .{}));
            try std.testing.expect(!storage.isFenced());
        }

        fn expectOpenCall(storage: *Store, binding: AttemptBinding) !void {
            const matches = try store_testing.queryU64(storage, "SELECT count(*) FROM model_call o JOIN session_state s_state ON s_state.session_ref=o.session_ref " ++
                "WHERE o.operation_id=?1 AND o.turn_id=?2 AND s_state.open_turn_id=o.turn_id AND s_state.open_operation_id=o.operation_id " ++
                "AND EXISTS(SELECT 1 FROM turn t WHERE t.turn_id=o.turn_id AND t.outcome_code IS NULL AND t.operation_id=o.operation_id)", .{ binding.operation_id, binding.turn_id });
            try std.testing.expectEqual(@as(u64, 1), matches);
        }
    }.run);
}

test "model rejection diagnostic is atomic Attempt-bound provenance not Turn output" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Fault = enum { stale, import, commit };
            for ([_]Fault{ .stale, .import, .commit }) |fault| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                const detail = "{\"reason\":\"UnsupportedMessagePhase\",\"stage\":\"item\",\"byte_offset\":\"37\",\"output_index\":1}";
                const request_id = if (fault == .import) "" else "request-\"quoted\"\\path";
                var failure: ModelFailure = .{ .rejected = .{ .code = "unsupported_provider_output", .diagnostic = detail, .request_id = .{}, .report = .ofMessage("provider words") } };
                try failure.rejected.request_id.set(request_id);
                failure = failure.withEvidence(.{ .primary = .{ .cause = .{ .provider = .unsupported_output }, .effect = .answered, .status = 200 }, .capture = .partial });
                var binding: AttemptBinding = undefined;
                var session: protocol.Bounded(protocol.max_session_bytes) = undefined;
                var original_content: u64 = 0;
                {
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    session = try configureTestSession(&storage, "diagnostic-config");
                    try submitTestMessage(&storage, &tmp, "diagnostic-input", "diagnostic-message", session.slice(), "input");
                    binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    original_content = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
                    var delivered = binding;
                    if (fault == .stale) delivered.attempt_ordinal += 1;
                    try std.testing.expectError(switch (fault) {
                        .stale => error.StaleAttemptBinding,
                        .import => error.InjectedContentImportFailure,
                        .commit => error.InjectedCommitFailure,
                    }, storage.settleModelAttemptFailure(delivered, failure, .ordinary, .{
                        .content_import = fault == .import,
                        .before_commit = fault == .commit,
                    }));
                }
                {
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM failure_fact", .{}));
                    try std.testing.expectEqual(original_content, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
                    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE resolution_code IS NOT NULL OR resolution_content_id IS NOT NULL OR request_id IS NOT NULL", .{}));
                    try storage.settleModelAttemptFailure(binding, failure, .ordinary, .{});
                }
                {
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    const api = @import("../../diagnostic_read.zig");
                    var request: api.Request = .{};
                    try request.session.set(session.slice());
                    var page: api.Page = undefined;
                    try storage.readDiagnostics(&request, &page);
                    try std.testing.expectEqual(1, page.count);
                    const row = page.rows[0];
                    try std.testing.expect(row.settled and !row.claimed and row.retry_due_ms == null);
                    try std.testing.expectEqualDeep(failure.evidence(), row.evidence.?);
                    const activity = try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = .initOne(.turn_ended) });
                    const presentation = @import("../../failure_presentation.zig");
                    var buffer: [1024]u8 = undefined;
                    var writer = std.Io.Writer.fixed(&buffer);
                    for ([_]api.Row{ row, activity.items[0].value.turn_ended.diagnostic.? }) |observed| {
                        writer.end = 0;
                        try presentation.describe(observed, .{}).writeCopy(&writer, session.bytes[0..6].*);
                        try std.testing.expect(std.mem.startsWith(u8, writer.buffered(), "Rui doesn't support this reply format (UnsupportedMessagePhase)."));
                    }
                    try std.testing.expectEqual(binding.operation_id, row.subject.model.operation);
                    try std.testing.expectEqual(binding.attempt_ordinal, row.subject.model.attempt);
                    const bytes = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 64 * 1024, .full);
                    defer std.testing.allocator.free(bytes);
                    var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                    defer report.deinit();
                    const full = report.value.object.get("full").?.object;
                    const operation = full.get("model_operations").?.array.items[0].object;
                    const resolution = operation.get("resolution").?.object;
                    try std.testing.expect(operation.contains("request_id"));
                    if (request_id.len == 0) {
                        try std.testing.expect(operation.get("request_id").? == .null);
                    } else {
                        try std.testing.expectEqualStrings(request_id, operation.get("request_id").?.string);
                    }
                    try std.testing.expectEqualStrings("unsupported_provider_output", resolution.get("code").?.string);
                    try std.testing.expectEqualStrings(detail, resolution.get("content").?.object.get("text").?.string);
                    try std.testing.expect(full.get("turns").?.array.items[0].object.get("outcome").?.object.get("content").? == .null);
                    try std.testing.expectEqual(@as(u64, if (request_id.len == 0) 0 else 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE request_id IS NOT NULL", .{}));
                    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE call_ordinal IS NOT NULL", .{}));
                    try expectActivityOutcome(&storage, session.slice(), binding, .failed, "unsupported_provider_output");
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM turn WHERE outcome_report=?1 AND outcome_content_id IS NULL", .{"{\"v\":1,\"message\":\"provider words\"}"}));
                }
            }
        }
    }.run);
}

test "model rejection diagnostic cannot masquerade as assistant content" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Route = enum { conversation_content, activity, activity_content };
            for ([_]Route{ .conversation_content, .activity, .activity_content }) |route| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "diagnostic-config");
                try submitTestMessage(&storage, &tmp, "diagnostic-input", "diagnostic-message", session.slice(), "input");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try storage.settleModelAttemptFailure(binding, .{ .rejected = .{
                    .code = "unsupported_provider_output",
                    .diagnostic = "{\"reason\":\"UnsupportedMessagePhase\"}",
                    .request_id = .{},
                    .report = .empty,
                } }, .ordinary, .{});
                const healthy = try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = .initMany(&.{ .user, .assistant }) });
                try std.testing.expectEqual(@as(usize, 1), healthy.count);
                try std.testing.expect(healthy.items[0].value == .user);
                const position = try store_testing.queryU64(&storage, "SELECT next_position FROM session_state", .{});
                try store_testing.withoutForeignKeys(&storage, "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_operation_id,source_item_ordinal,recorded_at,item_omits_reasoning_text,item_part_count) " ++
                    "SELECT o.session_ref,2,s.next_position,3,o.turn_id,o.operation_id,0,1,0,0 " ++
                    "FROM model_call o JOIN session_state s ON s.session_ref=o.session_ref", .{});
                try store_testing.exec(&storage, "UPDATE session_state SET next_position=next_position+1", .{});
                const result: anyerror!void = switch (route) {
                    .activity => if (store_core.activityPageForTesting(&storage, .{ .session = session })) |_| {} else |err| err,
                    .conversation_content => if (storage.openActivityContent(&.{ .session = session, .position = position })) |value| blk: {
                        var reader: ContentReader = undefined;
                        reader.open(value);
                        reader.close();
                        break :blk {};
                    } else |err| err,
                    .activity_content => if (storage.openActivityContent(&.{ .session = session, .position = position })) |value| blk: {
                        var reader: ContentReader = undefined;
                        reader.open(value);
                        reader.close();
                        break :blk {};
                    } else |err| err,
                };
                try std.testing.expectError(error.SessionDamaged, result);
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "retryable stream rejections retain only the settling Attempt diagnostic through reopen" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const diagnostic = "{\"reason\":\"TemporaryProviderFailure\",\"stage\":\"event\",\"byte_offset\":\"6\",\"output_index\":null}";
            var session: protocol.Bounded(protocol.max_session_bytes) = undefined;
            {
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                session = try configureTestSession(&storage, "stream-retry-config");
                try submitTestMessage(&storage, &tmp, "stream-input", "stream-message", session.slice(), "retry");
                var binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                for (1..5) |ordinal| {
                    try std.testing.expectEqual(@as(u64, ordinal), binding.attempt_ordinal);
                    var request_id: protocol.Bounded(256) = .{};
                    try request_id.set(if (ordinal == 4) "last-request" else "earlier-request");
                    try storage.settleModelAttemptFailure(binding, .{ .rejected = .{
                        .code = "provider_temporary_error",
                        .diagnostic = if (ordinal == 4) diagnostic else "earlier diagnostic",
                        .request_id = request_id,
                        .report = .ofMessage(if (ordinal == 4) "server_is_overloaded: Try again later." else "earlier words"),
                    } }, .{ .retryable = .{ .waits_ms = .{ 1, 1, 1 } } }, .{});
                    if (ordinal < 4) {
                        try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE resolution_content_id IS NOT NULL OR request_id IS NOT NULL", .{}));
                        try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=1 WHERE retry_due_at_ms IS NOT NULL", .{});
                        binding = (try admitRetryForTesting(&storage)).?.permit.binding;
                    }
                }
            }
            var reopened: Store = undefined;
            try store_testing.testingStore(case, &reopened, &tmp, std.testing.io);
            defer reopened.close() catch unreachable;
            const bytes = try testingSessionReportWithProfile(&reopened, &tmp, session.slice(), 64 * 1024, .full);
            defer std.testing.allocator.free(bytes);
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
            defer parsed.deinit();
            const operation = parsed.value.object.get("full").?.object.get("model_operations").?.array.items[0].object;
            try std.testing.expectEqualStrings("last-request", operation.get("request_id").?.string);
            const resolution = operation.get("resolution").?.object;
            try std.testing.expectEqualStrings("retry_exhausted", resolution.get("code").?.string);
            try std.testing.expectEqualStrings(diagnostic, resolution.get("content").?.object.get("text").?.string);
            const outcome = parsed.value.object.get("full").?.object.get("turns").?.array.items[0].object.get("outcome").?.object;
            try std.testing.expectEqualStrings("retry_exhausted", outcome.get("code").?.string);
            try std.testing.expect(outcome.get("content").? == .null);
        }
    }.run);
}

test "retries that never reached the provider end the Turn with the last attempt's transport cause" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "unanswered-config");
            try submitTestMessage(&storage, &tmp, "unanswered-input", "unanswered-message", session.slice(), "retry");
            var binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            for (1..5) |ordinal| {
                try storage.settleModelAttemptFailure(binding, .{ .unanswered = .{
                    .code = "provider_transport_failure",
                    .report = .ofMessage(if (ordinal == 4) "connection refused" else "name not found"),
                } }, .{ .retryable = .{ .waits_ms = .{ 1, 1, 1 } } }, .{});
                if (ordinal < 4) {
                    try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=1 WHERE retry_due_at_ms IS NOT NULL", .{});
                    binding = (try admitRetryForTesting(&storage)).?.permit.binding;
                }
            }
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM turn WHERE outcome_code='retry_exhausted' AND outcome_report=?1", .{"{\"v\":1,\"message\":\"connection refused\"}"}));
        }
    }.run);
}

test "model output pages generated extras and decoded text across MySQL queue and packet boundaries" {
    const chunk: usize = @import("../schema.zig").content_chunk_bytes;
    const queue = @import("../pass_plan.zig").capacity(.write) * chunk;
    const packet = @import("../wire/mysql_connection.zig").batch_bytes / 2;
    const allocator = std.testing.allocator;
    for ([_]usize{ queue - 1, queue + 1, packet - 4096, packet + 1 }) |length| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try @import("../mysql_testing.zig").openLive(&storage, &tmp);
        defer storage.close() catch unreachable;
        const session = try configureTestSession(&storage, "wide-model");
        try submitTestMessage(&storage, &tmp, "source", "message", session.slice(), "answer");
        const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        const text = try allocator.alloc(u8, length);
        defer allocator.free(text);
        @memset(text, 'x');
        const stream = try std.fmt.allocPrint(allocator, "data: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{{\"type\":\"message\",\"id\":\"large\",\"role\":\"assistant\",\"content\":[{{\"type\":\"output_text\",\"text\":\"{s}\",\"extra\":\"{s}\"}},{{\"type\":\"output_text\",\"text\":\"\\u0078\"}}]}}}}\n\n" ++
            "data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"response-1\",\"status\":\"completed\",\"output\":[]}}}}\n\n", .{ text[0 .. length - 1], text });
        defer allocator.free(stream);
        try settleStreamForTesting(&storage, &tmp, binding, .@"openai-responses/1", stream);
        try @import("content.zig").expectStoredBytes(&storage, text);
        try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM content WHERE private=1 AND byte_length>?1", .{length}));
    }
}

fn admitMessageBinding(storage: *Store, tmp: *std.testing.TmpDir, name: []const u8) !AttemptBinding {
    var command = try completeConfiguration(name, "", "model-a");
    const reply = try storage.configure(&command, .{});
    try std.testing.expect(reply == .accepted);
    try submitTestMessage(storage, tmp, "run-message", "run-message", reply.accepted.session.slice(), "run");
    return (try storage.admitNextModelAttempt(.{})).?.permit.binding;
}

fn admitBashBinding(storage: *Store, tmp: *std.testing.TmpDir, name: []const u8) !AttemptBinding {
    const session = try shared_fixtures.configureTestSessionWithMode(storage, name, "bypass");
    try submitTestMessage(storage, tmp, "run-message", "run-message", session.slice(), "run");
    return (try storage.admitNextModelAttempt(.{})).?.permit.binding;
}

const bash_call: TestingCall = .{ .item_id = "item-1", .name = "shell", .encoded_call_id = "call-1", .decoded_call_id = "call-1", .encoded_arguments = "{\\\"operation\\\":\\\"run\\\",\\\"id\\\":\\\"0123456789abcdef0123456789abcdef\\\",\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"true\\\"}", .decoded_arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run\",\"cmd\":\"true\"}" };

fn settleModelUnit(storage: *Store, item: Store.SettleItem) !?action_domain.ActionAttemptAdmission {
    const lane = storage.bindTo(&item.binding.session);
    var unit: @import("../lane_unit.zig").Unit = .{ .lane = lane };
    var wake = try @import("../../DispatchWake.zig").init();
    defer wake.deinit();
    const attached = storage.lanes().len > 1;
    if (attached) unit.attach(wake.sender());
    defer if (attached) {
        unit.stop();
        unit.detach();
    };
    try unit.settleModel(item, false);
    while (!unit.advance()) unit.awaitForTesting();
    return unit.completion().model.result;
}

test "a lane unit settles a model output as the single settlement does" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var single_tmp = std.testing.tmpDir(.{});
            defer single_tmp.cleanup();
            var single: Store = undefined;
            try store_testing.testingStore(case, &single, &single_tmp, std.testing.io);
            defer single.close() catch unreachable;
            var unit_tmp = std.testing.tmpDir(.{});
            defer unit_tmp.cleanup();
            var independent: Store = undefined;
            try store_testing.testingStore(case, &independent, &unit_tmp, std.testing.io);
            defer independent.close() catch unreachable;

            const single_binding = try admitMessageBinding(&single, &single_tmp, "independent-one");
            var single_output: shared_fixtures.TestOutput = .{};
            try single_output.openMessage(&single_tmp, "single-output", "t0");
            defer single_output.close();
            try single.settleModelSuccess(single_binding, &single_output.output, .{});

            const unit_binding = try admitMessageBinding(&independent, &unit_tmp, "independent-one");
            var unit_output: shared_fixtures.TestOutput = .{};
            try unit_output.openMessage(&unit_tmp, "independent-output", "t0");
            defer unit_output.close();
            const result = settleModelUnit(&independent, .{ .binding = unit_binding, .output = &unit_output.output, .faults = .{} });
            try std.testing.expect((try result) == null);

            const stored = "SELECT count(*) FROM model_output_item";
            const single_count = try store_testing.queryU64(&single, stored, .{});
            try std.testing.expect(single_count >= 1);
            try std.testing.expectEqual(single_count, try store_testing.queryU64(&independent, stored, .{}));
        }
    }.run);
}

test "a lane unit admits the same Bash call as the single Bash settlement" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const capacity = action_domain.Capacity.fromFree(1, false);

            var single_tmp = std.testing.tmpDir(.{});
            defer single_tmp.cleanup();
            var single: Store = undefined;
            try store_testing.testingStore(case, &single, &single_tmp, std.testing.io);
            defer single.close() catch unreachable;
            const single_binding = try admitBashBinding(&single, &single_tmp, "bash-one");
            var single_output: shared_fixtures.TestOutput = .{};
            try single_output.openCall(&single_tmp, "single-output", bash_call);
            defer single_output.close();
            _ = try single.dispatchWork(false, capacity);
            var single_input: action_domain.ActionExecutionInput = undefined;
            var single_head: action_domain.ArgumentsHead = .{};
            const single_admission = try single.settleModelSuccessForBash(single_binding, &single_output.output, .{}, capacity, 1234, &single_input, &single_head);

            var unit_tmp = std.testing.tmpDir(.{});
            defer unit_tmp.cleanup();
            var independent: Store = undefined;
            try store_testing.testingStore(case, &independent, &unit_tmp, std.testing.io);
            defer independent.close() catch unreachable;
            const unit_binding = try admitBashBinding(&independent, &unit_tmp, "bash-one");
            var unit_output: shared_fixtures.TestOutput = .{};
            try unit_output.openCall(&unit_tmp, "independent-output", bash_call);
            defer unit_output.close();
            _ = try independent.dispatchWork(false, capacity);
            var unit_input: action_domain.ActionExecutionInput = undefined;
            var unit_head: action_domain.ArgumentsHead = .{};
            const result = settleModelUnit(&independent, .{ .binding = unit_binding, .output = &unit_output.output, .faults = .{}, .bash = .{ .capacity = capacity, .timeout_ms = 1234, .out = &unit_input, .head = &unit_head } });
            const unit_admission = try result;

            try std.testing.expect(single_admission != null);
            try std.testing.expect(unit_admission != null);
            try std.testing.expectEqual(single_input.timeout_ms, unit_input.timeout_ms);
            const single_watch = single_admission.?.watch orelse return error.TestUnexpectedResult;
            const unit_watch = unit_admission.?.watch orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(single_watch.generation, unit_watch.generation);
            try std.testing.expectEqual(single_watch.staged, unit_watch.staged);
            const operations = "SELECT count(*) FROM action_operation";
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&single, operations, .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&independent, operations, .{}));
        }
    }.run);
}

test "a lane settlement with an invalid Bash timeout is refused before anything settles" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const binding = try admitBashBinding(&storage, &tmp, "bash-invalid");
            var output: shared_fixtures.TestOutput = .{};
            try output.openCall(&tmp, "invalid-output", bash_call);
            defer output.close();
            const capacity = action_domain.Capacity.fromFree(1, false);
            _ = try storage.dispatchWork(false, capacity);
            var input: action_domain.ActionExecutionInput = undefined;
            var head: action_domain.ArgumentsHead = .{};
            const result = settleModelUnit(&storage, .{ .binding = binding, .output = &output.output, .faults = .{}, .bash = .{ .capacity = capacity, .timeout_ms = 0, .out = &input, .head = &head } });
            try std.testing.expectError(error.InvalidActionTimeout, result);
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item", .{}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation", .{}));
        }
    }.run);
}

const TwoLane = struct { a: AttemptBinding, b: AttemptBinding };

fn openTwoLaneStore(storage: *Store, tmp: *std.testing.TmpDir) !TwoLane {
    try store_testing.openMysql(storage, tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    const first = try store_testing.configureTestSessionHomedOn(storage, 0, store_core.compiled_lanes, "two-lane-a");
    const second = try store_testing.configureTestSessionHomedOn(storage, 1, store_core.compiled_lanes, "two-lane-b");
    try submitTestMessage(storage, tmp, "two-lane-message-a", "two-lane-message-a", first.slice(), "run");
    try submitTestMessage(storage, tmp, "two-lane-message-b", "two-lane-message-b", second.slice(), "run");
    var found: [2]?AttemptBinding = .{ null, null };
    for (0..2) |_| {
        const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        found[storage.bindTo(&binding.session).index] = binding;
    }
    return .{ .a = found[0] orelse return error.TestUnexpectedResult, .b = found[1] orelse return error.TestUnexpectedResult };
}

test "store.mysql lane units save each model output once" {
    if (store_core.compiled_lanes < 2) return error.SkipZigTest;
    if (!try mysql_testing.available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    const admitted = try openTwoLaneStore(&storage, &tmp);
    defer storage.close() catch unreachable;
    var out_a: shared_fixtures.TestOutput = .{};
    try out_a.openMessage(&tmp, "lane-a-output", "t0");
    defer out_a.close();
    var out_b: shared_fixtures.TestOutput = .{};
    try out_b.openMessage(&tmp, "lane-b-output", "t1");
    defer out_b.close();

    const result = settleModelUnit(&storage, .{ .binding = admitted.a, .output = &out_a.output, .faults = .{} });
    const other = settleModelUnit(&storage, .{ .binding = admitted.b, .output = &out_b.output, .faults = .{} });
    try std.testing.expect((try result) == null);
    try std.testing.expect((try other) == null);
    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item", .{}));
    try std.testing.expect(!storage.isFenced());
}

test "store.mysql a lost settlement before COMMIT replays once after the other lane commits" {
    if (store_core.compiled_lanes < 2) return error.SkipZigTest;
    if (!try mysql_testing.available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    const admitted = try openTwoLaneStore(&storage, &tmp);
    defer storage.close() catch {};
    var out_a: shared_fixtures.TestOutput = .{};
    try out_a.openMessage(&tmp, "lane-a-output", "t0");
    defer out_a.close();
    var out_b: shared_fixtures.TestOutput = .{};
    try out_b.openMessage(&tmp, "lane-b-output", "t1");
    defer out_b.close();

    const state_a = store_testing.engineOf(storage.bindTo(&admitted.a.session)).mysql.state;
    const state_b = store_testing.engineOf(storage.bindTo(&admitted.b.session)).mysql.state;
    const before_a = state_a.testing_shape.reconnects;
    const before_b = state_b.testing_shape.reconnects;
    state_b.testing_drop = .before_commit;

    const result = settleModelUnit(&storage, .{ .binding = admitted.a, .output = &out_a.output, .faults = .{} });
    const other = settleModelUnit(&storage, .{ .binding = admitted.b, .output = &out_b.output, .faults = .{} });
    try std.testing.expect((try result) == null);
    try std.testing.expect((try other) == null);
    try std.testing.expectEqual(before_b + 1, state_b.testing_shape.reconnects);
    try std.testing.expectEqual(before_a, state_a.testing_shape.reconnects);
    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item", .{}));
    try std.testing.expect(!storage.isFenced() and !storage.redoPending());
}

test "store.mysql lane settlement answers StoreFenced for a lane that refuses entry and commits the other" {
    if (store_core.compiled_lanes < 2) return error.SkipZigTest;
    if (!try mysql_testing.available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    const admitted = try openTwoLaneStore(&storage, &tmp);
    defer storage.close() catch unreachable;
    var out_a: shared_fixtures.TestOutput = .{};
    try out_a.openMessage(&tmp, "lane-a-output", "t0");
    defer out_a.close();
    var out_b: shared_fixtures.TestOutput = .{};
    try out_b.openMessage(&tmp, "lane-b-output", "t1");
    defer out_b.close();

    const lane_b = storage.bindTo(&admitted.b.session);
    const deferral = storage.queue().groupForTesting();
    defer deferral.end();
    storage.launchGate().block(storage.io, lane_b.index);
    const result = settleModelUnit(&storage, .{ .binding = admitted.a, .output = &out_a.output, .faults = .{} });
    const other = settleModelUnit(&storage, .{ .binding = admitted.b, .output = &out_b.output, .faults = .{} });
    lane_b.resolveLoss();
    try std.testing.expect((try result) == null);
    try std.testing.expectError(error.StoreFenced, other);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item", .{}));
}

test "store.mysql lane settlement refuses a stale binding on one lane and leaves that lane settleable" {
    if (store_core.compiled_lanes < 2) return error.SkipZigTest;
    if (!try mysql_testing.available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    const admitted = try openTwoLaneStore(&storage, &tmp);
    defer storage.close() catch unreachable;
    var out_a: shared_fixtures.TestOutput = .{};
    try out_a.openMessage(&tmp, "lane-a-output", "t0");
    defer out_a.close();
    var out_b: shared_fixtures.TestOutput = .{};
    try out_b.openMessage(&tmp, "lane-b-output", "t1");
    defer out_b.close();
    var out_stale: shared_fixtures.TestOutput = .{};
    try out_stale.openMessage(&tmp, "lane-stale-output", "t2");
    defer out_stale.close();
    var out_retry: shared_fixtures.TestOutput = .{};
    try out_retry.openMessage(&tmp, "lane-retry-output", "t3");
    defer out_retry.close();

    var stale = admitted.b;
    stale.attempt_ordinal += 1;
    const expected: anyerror = if (storage.settleModelSuccess(stale, &out_stale.output, .{})) |_| error.TestUnexpectedResult else |err| err;

    const result = settleModelUnit(&storage, .{ .binding = admitted.a, .output = &out_a.output, .faults = .{} });
    const other = settleModelUnit(&storage, .{ .binding = stale, .output = &out_b.output, .faults = .{} });
    try std.testing.expect((try result) == null);
    if (other) |_| return error.TestUnexpectedResult else |err| try std.testing.expectEqual(expected, err);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item", .{}));

    try storage.settleModelSuccess(admitted.b, &out_retry.output, .{});
    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item", .{}));
    try std.testing.expect(!storage.isFenced());
}

test "an offline model write stays committed when the next client succeeds or fails" {
    const Jobs = struct {
        storage: *Store,
        settlement: ?AttemptBinding,
        output: *shared_fixtures.TestOutput,
        command: *const wire_request.ConfigureCommand,
        fail_client: bool,
        fn writeModel(jobs: *@This()) !void {
            if (jobs.settlement) |binding| return jobs.storage.settleModelSuccess(binding, &jobs.output.output, .{});
            try std.testing.expect(try jobs.storage.admitModelAttempt(.message, .{}) != null);
        }

        fn configure(jobs: *@This()) !void {
            const reply = try jobs.storage.configure(jobs.command, .{ .before_commit = jobs.fail_client, .rollback_failure = jobs.fail_client });
            try std.testing.expect(if (jobs.fail_client) reply == .infrastructure_failure else reply == .accepted);
        }

        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |settle| for ([_]bool{ false, true }) |fail_client| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch {};
                const session = try configureTestSession(&storage, "host-write");
                try submitTestMessage(&storage, &tmp, "host-message", "host-message", session.slice(), "run");
                const binding = if (settle) (try storage.admitNextModelAttempt(.{})).?.permit.binding else null;
                var output: shared_fixtures.TestOutput = .{};
                try output.openMessage(&tmp, "host-output", "done");
                defer output.close();
                const command = try completeConfiguration("waiting-client", "", "model-a");
                var jobs: @This() = .{ .storage = &storage, .settlement = binding, .output = &output, .command = &command, .fail_client = fail_client };
                const generation = storage.commitGeneration();
                try jobs.writeModel();
                try jobs.configure();
                try std.testing.expectEqual(fail_client, storage.isFenced());
                try std.testing.expectEqual(generation + 1 + @as(u64, @intFromBool(!fail_client)), storage.commitGeneration());
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call", .{}));
                try std.testing.expectEqual(@as(u64, @intFromBool(settle)), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item", .{}));
            };
        }
    };
    try store_testing.forEachEngine(Jobs.run);
}

test "a failure save for a Session whose rows are missing damages only that Session" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            inline for (.{ "session_state", "session", "turn", "model_call" }) |table| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const damaged = try configureTestSession(&storage, "damaged-config");
                try submitTestMessage(&storage, &tmp, "damaged-message", "damaged-key", damaged.slice(), "hello");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const healthy = try configureTestSession(&storage, "healthy-config");
                try submitTestMessage(&storage, &tmp, "healthy-message", "healthy-key", healthy.slice(), "world");
                try store_testing.handDelete(&storage, "DELETE FROM " ++ table ++ " WHERE session_ref=?1", .{damaged.slice()});

                try std.testing.expectError(error.SessionDamaged, storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "provider_codec_failed" }, .ordinary, .{}));
                try std.testing.expect(!storage.isFenced());
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqualStrings(healthy.slice(), &next.session);
                try storage.settleModelAttemptFailure(next, .{ .uncorrelated = "provider_codec_failed" }, .ordinary, .{});
            }
        }
    }.run);
}
