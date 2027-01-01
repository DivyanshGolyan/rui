const connection = @import("../../connection.zig");
const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const model_capability = @import("../../model_capability.zig");
const product_defaults = @import("../../product_defaults.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const content_domain = @import("../domain/content.zig");
const historical_domain = @import("../domain/historical.zig");
const model_settlement_domain = @import("../domain/model_settlement.zig");
const store_testing = @import("../testing.zig");
const AttemptBinding = store_core.AttemptBinding;
const HistoricalEntryKind = historical_domain.HistoricalEntryKind;
const TestingReader = store_testing.TestingReader;
const HistoricalSettings = historical_domain.HistoricalSettings;
const TestingPage = store_testing.TestingPage;
const ModelFailure = model_settlement_domain.ModelFailure;
const ModelOperationKind = historical_domain.ModelOperationKind;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const configureTestSession = store_testing.configureTestSession;
const settleCompactionForTesting = store_testing.settleCompactionForTesting;
const submitTestMessage = store_testing.submitTestMessage;
const TestingCall = shared_fixtures.TestingCall;
const TestingHistoryCursor = shared_fixtures.TestingHistoryCursor;
const admitRetryForTesting = shared_fixtures.admitRetryForTesting;
const completeSessionStop = shared_fixtures.completeSessionStop;
const expectActivityOutcome = shared_fixtures.expectActivityOutcome;
const nextTestingItem = shared_fixtures.nextTestingItem;
const renderTestingEntry = shared_fixtures.renderTestingEntry;
const settleCallsForTesting = shared_fixtures.settleCallsForTesting;
const settleCallsForTestingWithFaults = shared_fixtures.settleCallsForTestingWithFaults;
const testSettings = shared_fixtures.testSettings;
const testingBytesContent = shared_fixtures.testingBytesContent;
const testingSessionReport = shared_fixtures.testingSessionReport;
const testingSessionReportWithProfile = shared_fixtures.testingSessionReportWithProfile;

test "compaction pressure uses provider usage appended input and complete call result groups" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for (0..3) |scenario| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "config");
                var patch: wire_request.ConfigureCommand = .{};
                try patch.key.set("heuristics");
                try patch.session.set(session.slice());
                patch.configuration.compaction_trigger.state = .value;
                try patch.configuration.compaction_trigger.value.set("1000");
                patch.configuration.output_reservation.state = .value;
                try patch.configuration.output_reservation.value.set("1");
                try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                try submitTestMessage(&storage, &tmp, "one", "one", session.slice(), "original");
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const calls = [_]TestingCall{
                    .{ .item_id = "item-a", .name = "unknown", .encoded_call_id = "call-a", .decoded_call_id = "call-a", .encoded_arguments = "{}", .decoded_arguments = "{}" },
                    .{ .item_id = "item-b", .name = "unknown", .encoded_call_id = "call-b", .decoded_call_id = "call-b", .encoded_arguments = "{}", .decoded_arguments = "{}" },
                };
                try settleCallsForTestingWithFaults(&storage, &tmp, first, "usage-output", &calls, .{}, if (scenario == 0)
                    "{\"input_tokens\":99999,\"output_tokens\":1,\"details\":{\"input_tokens\":0}}"
                else
                    "{\"input_tokens\":9,\"output_tokens\":1,\"details\":{\"input_tokens\":1000000}}");
                var appended: [5000]u8 = @splat('x');
                try submitTestMessage(&storage, &tmp, "two", "two", session.slice(), if (scenario == 2) &appended else "later");
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const purpose: ModelOperationKind = if (scenario == 1) .assistant_response else .compaction;
                try std.testing.expectEqual(purpose, try storage.modelOperationKind(next));
                {
                    var view: TestingPage = undefined;
                    view.open(&storage, next);
                    defer view.close();
                    var cursor: TestingHistoryCursor = .{};
                    try std.testing.expect((try view.coverage()).anchor == null);
                    try std.testing.expectEqual(HistoricalEntryKind.user, (try cursor.next(&view)).?.kind);
                    for (0..2) |_| try std.testing.expectEqual(HistoricalEntryKind.provider_output, (try cursor.next(&view)).?.kind);
                    try std.testing.expectEqual(HistoricalEntryKind.tool_results, (try cursor.next(&view)).?.kind);
                    for ([_][]const u8{ "call-a", "call-b" }) |expected| {
                        const result = (try view.nextToolResult()).?;
                        var reader: TestingReader = undefined;
                        try view.openContent(result.call_id, &reader);
                        defer reader.close();
                        var bytes: [64]u8 = undefined;
                        const count = try reader.read(0, &bytes);
                        try std.testing.expectEqualStrings(expected, bytes[0..count]);
                    }
                    try std.testing.expect((try view.nextToolResult()) == null);
                    if (scenario == 1) try std.testing.expectEqual(HistoricalEntryKind.user, (try cursor.next(&view)).?.kind);
                    try std.testing.expect((try cursor.next(&view)) == null);
                }
                if (purpose == .compaction) {
                    try std.testing.expectEqual(@as(u64, 1), (try storage.inspectSessionForTesting(session.slice())).pending_messages);
                    try settleCompactionForTesting(&storage, &tmp, next, &.{.compaction});
                    const successor = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    var view: TestingPage = undefined;
                    view.open(&storage, successor);
                    defer view.close();
                    var cursor: TestingHistoryCursor = .{};
                    const anchor = (try view.coverage()).anchor.?;
                    for ([_]HistoricalEntryKind{ .user, .provider_output, .provider_output, .tool_results }) |kind|
                        try std.testing.expectEqual(kind, (try cursor.next(&view)).?.kind);
                    while (try view.nextToolResult()) |_| {}
                    const base_entry = (try cursor.next(&view)).?;
                    try std.testing.expectEqual(anchor, base_entry.position);
                    try std.testing.expectEqual(HistoricalEntryKind.provider_output, base_entry.kind);
                    try std.testing.expectEqual(HistoricalEntryKind.user, (try cursor.next(&view)).?.kind);
                    try std.testing.expect((try cursor.next(&view)) == null);
                    if (scenario == 0) {
                        try settleCallsForTesting(&storage, &tmp, successor, "suffix-output", &calls);
                        try submitTestMessage(&storage, &tmp, "three", "three", session.slice(), "small suffix");
                        const after_base = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                        try std.testing.expectEqual(ModelOperationKind.assistant_response, try storage.modelOperationKind(after_base));
                    }
                }
            }
        }
    }.run);
}

test "compaction overflow admits a new Operation without losing applied input" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "compact-config");
            try submitTestMessage(&storage, &tmp, "compact-input", "input", session.slice(), "keep all input");
            const original = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const detail = "{\"reason\":\"ContextOverflow\",\"stage\":\"response\",\"byte_offset\":\"0\",\"output_index\":null}";
            var failure: ModelFailure = .{ .rejected = .{ .code = "context_overflow", .diagnostic = detail, .request_id = .{}, .report = .empty } };
            try failure.rejected.request_id.set("compact-overflow-request");
            try storage.settleModelAttemptFailure(original, failure, .context_overflow, .{});
            const next = (try storage.admitNextModelAttempt(.{})) orelse return error.MissingCompaction;
            try std.testing.expect(next.permit.binding.operation_id != original.operation_id);
            try std.testing.expectEqual(original.turn_id, next.permit.binding.turn_id);
            try std.testing.expectEqual(ModelOperationKind.compaction, try storage.modelOperationKind(next.permit.binding));
            var view: TestingPage = undefined;
            view.open(&storage, next.permit.binding);
            defer view.close();
            try std.testing.expectEqual(ModelOperationKind.compaction, (try testSettings(&view)).operation);
            try std.testing.expect((try view.coverage()).anchor == null);
            const input = (try nextTestingItem(&view, 0)).?;
            try std.testing.expectEqual(HistoricalEntryKind.user, input.kind);
            try std.testing.expect((try nextTestingItem(&view, input.position)) == null);
            try std.testing.expectEqual(@as(u64, 0), (try storage.inspectSessionForTesting(session.slice())).pending_messages);
            const bytes = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 64 * 1024, .full);
            defer std.testing.allocator.free(bytes);
            var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
            defer report.deinit();
            const resolution = report.value.object.get("full").?.object.get("model_operations").?.array.items[0].object.get("resolution").?.object;
            try std.testing.expectEqualStrings("context_overflow", resolution.get("code").?.string);
            try std.testing.expectEqualStrings(detail, resolution.get("content").?.object.get("text").?.string);
            try std.testing.expectEqual(original.operation_id, try store_testing.queryU64(&storage, "SELECT operation_id FROM model_call WHERE request_id='compact-overflow-request' AND resolution_code='context_overflow' AND last_failure_code='context_overflow'", .{}));
        }
    }.run);
}

test "compaction fixture keeps only the last anchor and its adjacent effort" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |superseded| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "config");
                try submitTestMessage(&storage, &tmp, "one", "one", session.slice(), "original");
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
                const compact = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectError(error.UnsupportedProviderOutput, settleCompactionForTesting(&storage, &tmp, compact, &.{ .compaction, .message, .configuration_update }));
                try settleCompactionForTesting(&storage, &tmp, compact, if (superseded) &.{ .compaction, .configuration_update, .compaction } else &.{ .compaction, .configuration_update });
                try std.testing.expectEqual(@as(u64, if (superseded) 1 else 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item", .{}));
                try std.testing.expectEqual(@as(u64, @intFromBool(!superseded)), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE returned_effort='high'", .{}));
            }
        }
    }.run);
}

test "compaction success retains host inputs and ordered anchor suffix across reopen" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "compact-config");
            try submitTestMessage(&storage, &tmp, "compact-input", "input", session.slice(), "original");
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
            const compact = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try submitTestMessage(&storage, &tmp, "compact-arrival", "arrival", session.slice(), "later");
            try std.testing.expectError(error.InvalidProviderEnvelope, settleCompactionForTesting(&storage, &tmp, compact, &.{.message}));
            try std.testing.expectError(error.UnsupportedProviderOutput, settleCompactionForTesting(&storage, &tmp, compact, &.{ .compaction, .function_call }));
            try std.testing.expectError(error.UnsupportedProviderOutput, settleCompactionForTesting(&storage, &tmp, compact, &.{ .compaction, .web_search_call }));
            try std.testing.expect(!storage.isFenced());
            try settleCompactionForTesting(&storage, &tmp, compact, &.{ .reasoning, .compaction, .reasoning_deadline, .current_time_reminder, .reasoning, .message });
            const rows: protocol.ActivityPage.Kinds = .initMany(&.{ .user, .assistant, .tool_result, .hosted_call });
            try std.testing.expectEqual(@as(usize, 1), (try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = rows })).count);
            try std.testing.expectEqual(@as(u64, 0), (try storage.inspectSessionForTesting(session.slice())).action_count);
            try std.testing.expectEqual(@as(u64, 1), (try storage.inspectSessionForTesting(session.slice())).pending_messages);
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try std.testing.expectEqual(@as(usize, 1), (try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = rows })).count);
            const activity = try store_core.activityPageForTesting(&storage, .{ .session = session });
            for (activity.items[0..activity.count]) |item| try std.testing.expect(item.value != .assistant);
            const report = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
            defer std.testing.allocator.free(report);
            var parsed_report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, report, .{});
            defer parsed_report.deinit();
            for (parsed_report.value.object.get("full").?.object.get("conversation").?.array.items) |entry|
                try std.testing.expect(!std.mem.eql(u8, "assistant", entry.object.get("kind").?.string));
            const compaction_message = try store_testing.queryU64(&storage, "SELECT session_position FROM model_output_item WHERE item_kind=2", .{});
            try std.testing.expectError(error.ContentNotFound, storage.openActivityContent(&.{ .session = session, .position = compaction_message }));
            try std.testing.expect(!storage.isFenced());
            const successor = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(compact.turn_id, successor.turn_id);
            try std.testing.expectEqual(ModelOperationKind.assistant_response, try storage.modelOperationKind(successor));
            {
                var view: TestingPage = undefined;
                view.open(&storage, successor);
                defer view.close();
                var cursor: TestingHistoryCursor = .{};
                const anchor = (try view.coverage()).anchor.?;
                for ([_][]const u8{
                    "original",
                    "reasoning{\"id\":\"reasoning-0\",\"summary\":[],\"encrypted_content\":\"opaque\"}",
                    "compaction{\"id\":\"compaction-1\",\"encrypted_content\":\"opaque\"}",
                    "reasoning_deadline{\"id\":\"reasoning_deadline-2\",\"deadline\":\"2026-12-13T01:41:46Z\",\"reason\":\"activated\"}",
                    "current_time_reminder{\"id\":\"current_time_reminder-3\",\"current_time\":\"2026-12-12T02:07:50Z\"}",
                    "reasoning{\"id\":\"reasoning-4\",\"summary\":[],\"encrypted_content\":\"opaque\"}",
                    "message{\"id\":\"message-5\"}|content.output_text=",
                    "later",
                }, 0..) |expected, index| {
                    const entry = (try cursor.next(&view)).?;
                    if (index == 2) try std.testing.expectEqual(anchor, entry.position);
                    var bytes: [512]u8 = undefined;
                    try std.testing.expectEqualStrings(expected, try renderTestingEntry(&view, entry, &bytes));
                }
                try std.testing.expect((try cursor.next(&view)) == null);
            }
            try storage.settleModelAttemptFailure(successor, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
            const second_base = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCompactionForTesting(&storage, &tmp, second_base, &.{.compaction});
            const exhausted = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            {
                var view: TestingPage = undefined;
                view.open(&storage, exhausted);
                defer view.close();
                var cursor: TestingHistoryCursor = .{};
                const anchor = (try view.coverage()).anchor.?;
                for ([_]HistoricalEntryKind{ .user, .provider_output, .provider_output, .provider_output, .provider_output, .provider_output, .provider_output, .user }) |kind|
                    try std.testing.expectEqual(kind, (try cursor.next(&view)).?.kind);
                try std.testing.expectEqual(anchor, (try cursor.next(&view)).?.position);
                try std.testing.expect((try cursor.next(&view)) == null);
            }
            try storage.settleModelAttemptFailure(exhausted, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
            try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
            try std.testing.expectEqual(@as(u64, 3), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE resolution_code='context_overflow'", .{}));
            const observation = try store_testing.observeCommandForTesting(&storage, "input");
            try std.testing.expectEqualStrings("ResourceExceeded", observation.kind.message.?.queue.?.state.failed.code.slice());
        }
    }.run);
}

test "explicit compaction thresholds and frozen retry survive reopen" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const supported_ids = [_][]const u8{ "gpt-6-luna", "gpt-6.1-sol", "gpt-6.1-terra", "gpt-6.2-sol", "gpt-6-sol", "gpt-6-astra", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna", "gpt-5.5" };
            for (supported_ids ++ [_][]const u8{ "model-a", "gpt-6-luna-alias" }) |model| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                var configure = try completeConfiguration("config", "", workspace, model);
                const expected: ?u64 = model_capability.limits(model_capability.default_facts, model).context_window * product_defaults.compaction_trigger_percent / 100;
                var threshold: [20]u8 = undefined;
                try configure.configuration.compaction_trigger.value.set(try std.fmt.bufPrint(&threshold, "{d}", .{expected.?}));
                const created_session_0_reply = try storage.configure(&configure, .{});
                try std.testing.expect(created_session_0_reply == .accepted);
                const created_session_0 = created_session_0_reply.accepted.session;
                const initial = try storage.inspectSessionForTesting(created_session_0.slice());
                try std.testing.expectEqual(expected, initial.compaction_trigger);
                try std.testing.expectEqual(@as(u64, 0), initial.output_reservation);
                try std.testing.expect(initial.compaction_trigger_override == expected and initial.output_reservation_override == null);
                try submitTestMessage(&storage, &tmp, "one", "one", created_session_0.slice(), "original");
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                var patch: wire_request.ConfigureCommand = .{};
                try patch.key.set("override");
                try patch.session.set(created_session_0.slice());
                patch.configuration.compaction_trigger.state = .value;
                try patch.configuration.compaction_trigger.value.set("10");
                patch.configuration.output_reservation.state = .value;
                try patch.configuration.output_reservation.value.set("8");
                try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                const selected = try storage.inspectSessionForTesting(created_session_0.slice());
                try std.testing.expectEqual(@as(?u64, 10), selected.compaction_trigger_override);
                try std.testing.expectEqual(@as(?u64, 8), selected.output_reservation_override);
                try storage.close();
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                const retry = (try admitRetryForTesting(&storage)).?.permit.binding;
                try std.testing.expectEqual(first.operation_id, retry.operation_id);
                {
                    var view: TestingPage = undefined;
                    view.open(&storage, retry);
                    defer view.close();
                    var frozen: HistoricalSettings = undefined;
                    try view.settings(&frozen);
                    try std.testing.expectEqual(expected, frozen.compaction_trigger);
                    try std.testing.expectEqual(@as(u64, 0), frozen.output_reservation);
                }
                try patch.key.set("inherit");
                patch.configuration.compaction_trigger.state = .explicit_null;
                patch.configuration.output_reservation.state = .explicit_null;
                const cleared = try storage.configure(&patch, .{});
                try std.testing.expect(cleared == .accepted);
                const plan_trigger: u64 = for (product_defaults.codex_plan_windows) |entry| {
                    if (std.mem.eql(u8, model, entry.model)) break 450000;
                } else 244800;
                const host_default = @min(expected.?, plan_trigger);
                const cleared_settings = try storage.inspectSessionForTesting(created_session_0.slice());
                try std.testing.expectEqual(@as(?u64, host_default), cleared_settings.compaction_trigger);
                try std.testing.expectEqual(@as(u64, 0), cleared_settings.output_reservation);
                try patch.key.set("explicit-threshold");
                patch.configuration.compaction_trigger = configure.configuration.compaction_trigger;
                try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                const reset = try storage.inspectSessionForTesting(created_session_0.slice());
                try std.testing.expectEqual(expected, reset.compaction_trigger);
                try std.testing.expectEqual(@as(u64, 0), reset.output_reservation);
                try std.testing.expect(reset.compaction_trigger_override == expected and reset.output_reservation_override == null);
                {
                    const report = try testingSessionReportWithProfile(&storage, &tmp, created_session_0.slice(), 1024 * 1024, .full);
                    defer std.testing.allocator.free(report);
                    try std.testing.expect(std.mem.indexOf(u8, report, "\"output_reservation_override\":null") != null);
                    try std.testing.expect(std.mem.indexOf(u8, report, "\"compaction_trigger\":null") == null);
                    try std.testing.expect(std.mem.indexOf(u8, report, "\"compaction_trigger\":\"10\",\"output_reservation\":\"8\"") != null);
                }
                try storage.settleModelAttemptFailure(retry, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
                const compact = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(ModelOperationKind.compaction, try storage.modelOperationKind(compact));
                try settleCompactionForTesting(&storage, &tmp, compact, &.{.compaction});
                const successor = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try storage.settleModelAttemptFailure(successor, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
                try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
                try expectActivityOutcome(&storage, created_session_0.slice(), successor, .context_full, "ResourceExceeded");
            }
        }
    }.run);
}

fn testingContextEstimate(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8) !?u64 {
    const report = try testingSessionReport(storage, tmp, session, 1024 * 1024);
    defer std.testing.allocator.free(report);
    const key = "\"context_estimate\":";
    const at = (std.mem.indexOf(u8, report, key) orelse return error.TestUnexpectedResult) + key.len;
    if (std.mem.startsWith(u8, report[at..], "null,")) return null;
    const end = std.mem.indexOfScalarPos(u8, report, at + 1, '"') orelse return error.TestUnexpectedResult;
    return try std.fmt.parseInt(u64, report[at + 1 .. end], 10);
}

test "compaction exact threshold zero reservation and integer usage fallback" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_][]const u8{
                "{\"input_tokens\":999,\"output_tokens\":0}",
                "{\"input_tokens\":1000,\"output_tokens\":0}",
                "{\"input_tokens\":1000.5,\"output_tokens\":0}",
                "{\"input_tokens\":1000e0,\"output_tokens\":0}",
                "{\"input_tokens\":-1000,\"output_tokens\":0}",
                "{\"input_tokens\":0,\"output_tokens\":0}",
                "{\"input_tokens\":18446744073709551616,\"output_tokens\":0}",
                "{\"input_tokens\":1000000,\"output_tokens\":0}",
                "{\"input_tokens\":9223372036854775807,\"output_tokens\":0}",
                "{\"input_tokens\":9223372036854775807,\"output_tokens\":9223372036854775807}",
                "{\"input_tokens\":1000,\"input_tokens_details\":{\"cached_tokens\":600},\"output_tokens\":0}",
            }, 0..) |usage, index| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "config");
                var patch: wire_request.ConfigureCommand = .{};
                try patch.key.set("heuristics");
                try patch.session.set(session.slice());
                patch.configuration.compaction_trigger.state = .value;
                try patch.configuration.compaction_trigger.value.set("1000");
                if (index == 7) patch.configuration.compaction_trigger.state = .omitted;
                patch.configuration.output_reservation.state = .value;
                try patch.configuration.output_reservation.value.set("0");
                try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                try submitTestMessage(&storage, &tmp, "one", "one", session.slice(), "original");
                try std.testing.expectEqual(@as(?u64, null), try testingContextEstimate(&storage, &tmp, session.slice()));
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try submitTestMessage(&storage, &tmp, "two", "two", session.slice(), "");
                try settleCallsForTestingWithFaults(&storage, &tmp, first, "usage-output", &.{}, .{}, usage);
                if (index == 9) {
                    try std.testing.expectEqual(@as(u64, std.math.maxInt(i64)), try store_testing.queryU64(&storage, "SELECT usage_output_tokens FROM model_call WHERE output_item_count IS NOT NULL", .{}));
                }
                if (index == 10) {
                    try std.testing.expectEqual(@as(u64, 400), try store_testing.queryU64(&storage, "SELECT usage_uncached_tokens FROM model_call WHERE output_item_count IS NOT NULL", .{}));
                    try std.testing.expectEqual(@as(u64, 600), try store_testing.queryU64(&storage, "SELECT usage_cache_read_tokens FROM model_call WHERE output_item_count IS NOT NULL", .{}));
                }
                const compacts = index == 1 or index >= 7;
                const estimate = (try testingContextEstimate(&storage, &tmp, session.slice())).?;
                const trigger: u64 = if (index == 7) model_capability.compactionPolicy("model-a", true, null, null).compaction_trigger.? else 1000;
                try std.testing.expectEqual(compacts, estimate >= trigger);
                if (index == 0) try std.testing.expectEqual(@as(u64, 999), estimate);
                if (index == 7) try std.testing.expectEqual(@as(u64, 1000000), estimate);
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(if (compacts) ModelOperationKind.compaction else ModelOperationKind.assistant_response, try storage.modelOperationKind(next));
                if (compacts) try std.testing.expectEqual(@as(?u64, null), try testingContextEstimate(&storage, &tmp, session.slice()));
            }
        }
    }.run);
}

test "an admission weighs uncovered bytes in its write, and admits the compaction they call for" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var seen = [_]bool{ false, false };
            const filler: [64]u8 = @splat('x');
            for ([_]usize{ 0, 32, 36, 39, 40, 41, 44, 64 }) |length| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "config");
                var patch: wire_request.ConfigureCommand = .{};
                try patch.key.set("heuristics");
                try patch.session.set(session.slice());
                patch.configuration.compaction_trigger.state = .value;
                try patch.configuration.compaction_trigger.value.set("1000");
                patch.configuration.output_reservation.state = .value;
                try patch.configuration.output_reservation.value.set("0");
                try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                try submitTestMessage(&storage, &tmp, "one", "one", session.slice(), "original");
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try submitTestMessage(&storage, &tmp, "two", "two", session.slice(), filler[0..length]);
                try settleCallsForTestingWithFaults(&storage, &tmp, first, "usage-output", &.{}, .{}, "{\"input_tokens\":990,\"output_tokens\":0}");
                const compacts = (try testingContextEstimate(&storage, &tmp, session.slice())).? >= 1000;
                seen[@intFromBool(compacts)] = true;
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(if (compacts) ModelOperationKind.compaction else ModelOperationKind.assistant_response, try storage.modelOperationKind(next));
            }
            try std.testing.expect(seen[0] and seen[1]);
        }
    }.run);
}

test "compaction pressure counts only the latest usage, and only when the request shares its binding, across model visits" {
    try store_testing.forEachEngine(struct {
        const Base = enum { none, compatible, incompatible };
        const usage = "{\"input_tokens\":1,\"output_tokens\":0}";

        fn model(storage: *Store, session: []const u8, key: []const u8, name: []const u8, trigger: []const u8) !void {
            var patch: wire_request.ConfigureCommand = .{};
            try patch.key.set(key);
            try patch.session.set(session);
            patch.configuration.model.state = .value;
            try patch.configuration.model.value.set(name);
            patch.configuration.compaction_trigger.state = .value;
            try patch.configuration.compaction_trigger.value.set(trigger);
            patch.configuration.output_reservation.state = .value;
            try patch.configuration.output_reservation.value.set("0");
            try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
        }

        fn answer(storage: *Store, tmp: *std.testing.TmpDir, binding: AttemptBinding, saved_usage: bool) !void {
            const calls = [_]TestingCall{.{ .item_id = "small", .name = "unknown", .encoded_call_id = "small-call", .decoded_call_id = "small-call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
            try settleCallsForTestingWithFaults(storage, tmp, binding, "small-output", &calls, .{}, if (saved_usage) usage else null);
        }

        fn compact(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, key: []const u8, saved_usage: bool) !void {
            try submitTestMessage(storage, tmp, key, key, session, "compact this prefix");
            const overflowing = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(ModelOperationKind.assistant_response, try storage.modelOperationKind(overflowing));
            try storage.settleModelAttemptFailure(overflowing, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
            const base = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(ModelOperationKind.compaction, try storage.modelOperationKind(base));
            try settleCompactionForTesting(storage, tmp, base, &.{.compaction});
            try expectStoredContext(storage, session);
            const successor = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try answer(storage, tmp, successor, saved_usage);
            try expectStoredContext(storage, session);
        }

        fn run(store_case: *store_testing.Case) !void {
            for ([_]Base{ .none, .compatible, .incompatible }) |base| {
                for ([_]bool{ false, true }) |returning| {
                    for ([_]bool{ false, true }) |saved_usage| {
                        errdefer std.debug.print("base={s}, returning={}, saved_usage={}\n", .{ @tagName(base), returning, saved_usage });
                        var tmp = std.testing.tmpDir(.{});
                        defer tmp.cleanup();
                        var storage: Store = undefined;
                        try store_testing.testingStore(store_case, &storage, &tmp, std.testing.io);
                        defer storage.close() catch unreachable;
                        const session = try configureTestSession(&storage, "config");
                        try model(&storage, session.slice(), "seed-model", if (returning) "model-a" else "model-b", "1000000");
                        try submitTestMessage(&storage, &tmp, "seed", "seed", session.slice(), "original");
                        const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                        const prefix: [12000]u8 = @splat('x');
                        const calls = [_]TestingCall{.{ .item_id = "large", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = &prefix, .decoded_arguments = &prefix }};
                        try settleCallsForTestingWithFaults(&storage, &tmp, first, "large-output", &calls, .{}, if (saved_usage) usage else null);
                        if (returning and base != .none) try compact(&storage, &tmp, session.slice(), "a-base", saved_usage);
                        if (returning) {
                            try model(&storage, session.slice(), "visit-b", "model-b", "1000000");
                            try submitTestMessage(&storage, &tmp, "b", "b", session.slice(), "visit B");
                            const b = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                            try std.testing.expectEqual(ModelOperationKind.assistant_response, try storage.modelOperationKind(b));
                            try answer(&storage, &tmp, b, saved_usage);
                        }
                        if (base == .incompatible) try compact(&storage, &tmp, session.slice(), "b-base", saved_usage);
                        if (!returning and base == .compatible) {
                            try model(&storage, session.slice(), "first-a", "model-a", "1000000");
                            try compact(&storage, &tmp, session.slice(), "a-base", saved_usage);
                        }
                        try model(&storage, session.slice(), "requested-a", "model-a", "1000");
                        try submitTestMessage(&storage, &tmp, "next", "next", session.slice(), "next");
                        try expectStoredContext(&storage, session.slice());
                        const compacts = base != .compatible;
                        const estimate = (try testingContextEstimate(&storage, &tmp, session.slice())).?;
                        try std.testing.expectEqual(compacts, estimate >= 1000);
                        const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                        try std.testing.expectEqual(if (compacts) ModelOperationKind.compaction else ModelOperationKind.assistant_response, try storage.modelOperationKind(next));
                        var view: TestingPage = undefined;
                        view.open(&storage, next);
                        defer view.close();
                        try std.testing.expectEqual(base == .compatible, (try view.coverage()).anchor != null);
                    }
                }
            }
        }
    }.run);
}

test "compaction pressure uses the latest accepted output even without usage" {
    try store_testing.forEachEngine(struct {
        fn run(store_case: *store_testing.Case) !void {
            for ([_]struct { usage: ?[]const u8, usable: bool }{
                .{ .usage = null, .usable = false },
                .{ .usage = "{\"total_tokens\":1}", .usable = false },
                .{ .usage = "{\"input_tokens\":null,\"output_tokens\":1}", .usable = false },
                .{ .usage = "{\"input_tokens\":1,\"output_tokens\":0}", .usable = true },
                .{ .usage = "{\"input_tokens\":0,\"output_tokens\":1}", .usable = true },
                .{ .usage = "{\"total_tokens\":1.5,\"input_tokens\":0,\"output_tokens\":0}", .usable = true },
                .{ .usage = "{\"input_tokens\":1,\"input_tokens_details\":{\"cached_tokens\":1},\"output_tokens\":0}", .usable = true },
            }) |case| {
                for ([_]enum { host_input, provider_output, small }{ .host_input, .provider_output, .small }) |context| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var storage: Store = undefined;
                    try store_testing.testingStore(store_case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    const session = try configureTestSession(&storage, "config");
                    var patch: wire_request.ConfigureCommand = .{};
                    try patch.key.set("heuristics");
                    try patch.session.set(session.slice());
                    patch.configuration.compaction_trigger.state = .value;
                    try patch.configuration.compaction_trigger.value.set("1000");
                    try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                    const original: [4000]u8 = @splat('x');
                    try submitTestMessage(&storage, &tmp, "one", "one", session.slice(), if (context == .host_input) &original else "small input");
                    const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    const calls = [_]TestingCall{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
                    try settleCallsForTestingWithFaults(&storage, &tmp, first, "older-output", &calls, .{}, "{\"input_tokens\":1,\"output_tokens\":0}");
                    try submitTestMessage(&storage, &tmp, "two", "two", session.slice(), "small suffix");
                    const second = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try std.testing.expectEqual(ModelOperationKind.assistant_response, try storage.modelOperationKind(second));
                    var latest_calls = calls;
                    if (context == .provider_output) {
                        latest_calls[0].encoded_arguments = &original;
                        latest_calls[0].decoded_arguments = &original;
                    }
                    try settleCallsForTestingWithFaults(&storage, &tmp, second, "latest-output", &latest_calls, .{}, case.usage);
                    try submitTestMessage(&storage, &tmp, "three", "three", session.slice(), "small suffix");
                    const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try std.testing.expectEqual(if (case.usable or context == .small) ModelOperationKind.assistant_response else ModelOperationKind.compaction, try storage.modelOperationKind(next));
                }
            }
        }
    }.run);
}

test "compaction soft trigger freezes settings before selecting arrivals and instructions" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "config");
            var patch: wire_request.ConfigureCommand = .{};
            try patch.key.set("heuristics");
            try patch.session.set(session.slice());
            patch.configuration.compaction_trigger.state = .value;
            try patch.configuration.compaction_trigger.value.set("1");
            patch.configuration.output_reservation.state = .value;
            try patch.configuration.output_reservation.value.set("1");
            try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
            try submitTestMessage(&storage, &tmp, "one", "one", session.slice(), "original");
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "provider_failure" }, .ordinary, .{});
            try submitTestMessage(&storage, &tmp, "two", "two", session.slice(), "pending");
            const compact = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var view: TestingPage = undefined;
            view.open(&storage, compact);
            defer view.close();
            var frozen: HistoricalSettings = undefined;
            try view.settings(&frozen);
            try std.testing.expectEqual(ModelOperationKind.compaction, frozen.operation);
            try std.testing.expectEqual(@as(u64, 1), frozen.compaction_trigger);
            try std.testing.expectEqual(@as(u64, 1), frozen.output_reservation);
            try std.testing.expect((try view.coverage()).anchor == null);
            const input = (try nextTestingItem(&view, 0)).?;
            try std.testing.expectEqual(HistoricalEntryKind.user, input.kind);
            try std.testing.expect((try nextTestingItem(&view, input.position)) == null);
            try std.testing.expectEqual(@as(u64, 1), (try storage.inspectSessionForTesting(session.slice())).pending_messages);
            try patch.key.set("updated-heuristics");
            try patch.configuration.compaction_trigger.value.set("999");
            try patch.configuration.output_reservation.value.set("8");
            patch.configuration.instructions = try testingBytesContent(&tmp, "instruction", "later instruction");
            defer patch.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 1), (try testSettings(&view)).compaction_trigger);
            try submitTestMessage(&storage, &tmp, "three", "three", session.slice(), "arrival");
            try settleCompactionForTesting(&storage, &tmp, compact, &.{.compaction});
            const successor = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var later: TestingPage = undefined;
            later.open(&storage, successor);
            defer later.close();
            var settings: HistoricalSettings = undefined;
            try later.settings(&settings);
            try std.testing.expectEqual(ModelOperationKind.assistant_response, settings.operation);
            try std.testing.expectEqual(@as(u64, 999), settings.compaction_trigger);
            try std.testing.expectEqual(@as(u64, 8), settings.output_reservation);
            var cursor: TestingHistoryCursor = .{};
            const anchor = (try later.coverage()).anchor.?;
            for ([_]HistoricalEntryKind{ .user, .provider_output, .user, .user, .instruction }) |kind| {
                const entry = (try cursor.next(&later)).?;
                try std.testing.expectEqual(kind, entry.kind);
                if (kind == .provider_output) try std.testing.expectEqual(anchor, entry.position);
            }
            try std.testing.expect((try cursor.next(&later)) == null);
            try std.testing.expectEqual(@as(u64, 0), (try storage.inspectSessionForTesting(session.slice())).pending_messages);
            const replay = try storage.configure(&patch, .{});
            try std.testing.expect(replay == .accepted and replay.accepted.replayed);
            var omitted: wire_request.ConfigureCommand = .{};
            try omitted.key.set("omitted-heuristics");
            try omitted.session.set(session.slice());
            try std.testing.expect(try storage.configure(&omitted, .{}) == .accepted);
            const observed = try storage.inspectSessionForTesting(session.slice());
            try std.testing.expectEqual(@as(u64, 999), observed.compaction_trigger);
            try std.testing.expectEqual(@as(u64, 8), observed.output_reservation);
            const report = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .current);
            defer std.testing.allocator.free(report);
            try std.testing.expect(std.mem.indexOf(u8, report, "\"compaction_trigger\":\"999\",\"context_estimate\":\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, report, "\",\"output_reservation\":\"8\"") != null);
            for ([_][]const u8{ "0", "1.5" }, 0..) |invalid, index| {
                var invalid_patch: wire_request.ConfigureCommand = .{};
                var key: [32]u8 = undefined;
                try invalid_patch.key.set(try std.fmt.bufPrint(&key, "invalid-heuristic-{d}", .{index}));
                try invalid_patch.session.set(session.slice());
                invalid_patch.configuration.compaction_trigger.state = .value;
                try invalid_patch.configuration.compaction_trigger.value.set(invalid);
                const rejected = try storage.configure(&invalid_patch, .{});
                try std.testing.expect(rejected == .rejected);
                try std.testing.expectEqual(protocol.ConfigurationRejection.invalid_compaction_trigger, rejected.rejected.code);
                try std.testing.expectEqual(observed.revision, (try storage.inspectSessionForTesting(session.slice())).revision);
                if (!std.mem.eql(u8, invalid, "0")) {
                    try invalid_patch.key.set(try std.fmt.bufPrint(&key, "invalid-reserve-{d}", .{index}));
                    invalid_patch.configuration.compaction_trigger.state = .omitted;
                    invalid_patch.configuration.output_reservation.state = .value;
                    try invalid_patch.configuration.output_reservation.value.set(invalid);
                    const reserve_rejected = try storage.configure(&invalid_patch, .{});
                    try std.testing.expect(reserve_rejected == .rejected);
                    try std.testing.expectEqual(protocol.ConfigurationRejection.invalid_output_reservation, reserve_rejected.rejected.code);
                    try std.testing.expectEqual(observed.revision, (try storage.inspectSessionForTesting(session.slice())).revision);
                }
            }
        }
    }.run);
}

test "compaction failed and unresolved candidates preserve the accepted base" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "config");
            try submitTestMessage(&storage, &tmp, "one", "one", session.slice(), "original");
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
            const base = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCompactionForTesting(&storage, &tmp, base, &.{ .reasoning, .compaction, .message });
            try submitTestMessage(&storage, &tmp, "two", "two", session.slice(), "later");
            const assistant = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(assistant, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
            const candidate = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            {
                var view: TestingPage = undefined;
                view.open(&storage, candidate);
                defer view.close();
                var cursor: TestingHistoryCursor = .{};
                const anchor = (try view.coverage()).anchor.?;
                for ([_]HistoricalEntryKind{ .user, .provider_output, .provider_output, .provider_output, .user }, 0..) |kind, index| {
                    const entry = (try cursor.next(&view)).?;
                    try std.testing.expectEqual(kind, entry.kind);
                    if (index == 2) try std.testing.expectEqual(anchor, entry.position);
                }
                try std.testing.expect((try cursor.next(&view)) == null);
            }
            try std.testing.expectError(error.InvalidProviderEnvelope, settleCompactionForTesting(&storage, &tmp, candidate, &.{}));
            try storage.settleModelAttemptFailure(candidate, .{ .uncorrelated = "bad_compaction" }, .ordinary, .{});
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try submitTestMessage(&storage, &tmp, "three", "three", session.slice(), "new turn");
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var view: TestingPage = undefined;
            view.open(&storage, next);
            defer view.close();
            var cursor: TestingHistoryCursor = .{};
            const anchor = (try view.coverage()).anchor.?;
            for ([_]HistoricalEntryKind{ .user, .provider_output, .provider_output, .provider_output, .user, .user }, 0..) |kind, index| {
                const entry = (try cursor.next(&view)).?;
                try std.testing.expectEqual(kind, entry.kind);
                if (index == 2) try std.testing.expectEqual(anchor, entry.position);
            }
            try std.testing.expect((try cursor.next(&view)) == null);
        }
    }.run);
}

test "compaction selected newest base damage never falls back to an older base, and a deleted tail reads as gone" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]enum { payload, anchor, tail }{ .payload, .anchor, .tail }) |corruption| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "config");
                try submitTestMessage(&storage, &tmp, "one", "one", session.slice(), "original");
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
                const base = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleCompactionForTesting(&storage, &tmp, base, &.{.compaction});
                try submitTestMessage(&storage, &tmp, "two", "two", session.slice(), "later");
                const assistant = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try storage.settleModelAttemptFailure(assistant, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
                const newest = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleCompactionForTesting(&storage, &tmp, newest, &.{ .compaction, .message });
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const newest_operation = try store_testing.queryU64(&storage, "SELECT max(operation_id) FROM model_output_item", .{});
                switch (corruption) {
                    .anchor => try store_testing.withoutForeignKeys(&storage, "DELETE FROM model_output_item WHERE operation_id=?1 AND item_kind=4", .{newest_operation}),
                    .tail => try store_testing.withoutForeignKeys(&storage, "DELETE FROM model_output_item WHERE operation_id=?1 AND item_kind=2", .{newest_operation}),
                    .payload => try store_testing.zeroContent(&storage, "SELECT extras_content_id FROM model_output_item WHERE operation_id=(SELECT max(operation_id) FROM model_output_item) AND item_kind=4"),
                }
                var view: TestingPage = undefined;
                view.open(&storage, next);
                defer view.close();
                if (corruption == .anchor) {
                    try std.testing.expectError(error.SessionDamaged, view.coverage());
                } else if (corruption == .tail) {
                    _ = try view.coverage();
                } else {
                    const anchor = (try view.coverage()).anchor.?;
                    const selected = (try nextTestingItem(&view, anchor - 1)).?;
                    try std.testing.expectEqual(anchor, selected.position);
                    var reader: TestingReader = undefined;
                    try view.openContent((try view.openOutput(selected.position)).bag.?, &reader);
                    defer reader.close();
                    var bytes: [4096]u8 = undefined;
                    try std.testing.expectError(error.SessionDamaged, reader.read(0, &bytes));
                }
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "compaction repeated overflow consumes fixed pending prefix without a proactive loop" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |with_base| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "config");
                try submitTestMessage(&storage, &tmp, "one", "one", session.slice(), "original");
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                if (with_base) {
                    try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
                    const base = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try settleCompactionForTesting(&storage, &tmp, base, &.{.compaction});
                    const assistant = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try submitTestMessage(&storage, &tmp, "two", "two", session.slice(), "bound suffix");
                    try settleCompactionForTesting(&storage, &tmp, assistant, &.{.reasoning});
                    const suffix = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try storage.settleModelAttemptFailure(suffix, .{ .uncorrelated = "network" }, .ordinary, .{});
                } else {
                    try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "network" }, .ordinary, .{});
                }
                var patch: wire_request.ConfigureCommand = .{};
                try patch.key.set("heuristics");
                try patch.session.set(session.slice());
                patch.configuration.compaction_trigger.state = .value;
                try patch.configuration.compaction_trigger.value.set("1");
                try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                try submitTestMessage(&storage, &tmp, "pending", "pending", session.slice(), "fixed pending prefix");
                const proactive = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(ModelOperationKind.compaction, try storage.modelOperationKind(proactive));
                try std.testing.expectEqual(@as(u64, 1), (try storage.inspectSessionForTesting(session.slice())).pending_messages);
                try storage.settleModelAttemptFailure(proactive, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
                try std.testing.expectEqual(@as(u64, 1), (try storage.inspectSessionForTesting(session.slice())).pending_messages);
                const successor = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(ModelOperationKind.assistant_response, try storage.modelOperationKind(successor));
                try std.testing.expectEqual(@as(u64, 0), (try storage.inspectSessionForTesting(session.slice())).pending_messages);
                try storage.settleModelAttemptFailure(successor, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
                const recovery = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(ModelOperationKind.compaction, try storage.modelOperationKind(recovery));
                try storage.settleModelAttemptFailure(recovery, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
                try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
                try std.testing.expectEqual(@as(u64, 0), (try storage.inspectSessionForTesting(session.slice())).pending_messages);
                const observation = try store_testing.observeCommandForTesting(&storage, "pending");
                try std.testing.expectEqualStrings("ResourceExceeded", observation.kind.message.?.queue.?.state.failed.code.slice());
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "compaction does not repeat a soft trigger after a failed assistant with unchanged source" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "config");
            try submitTestMessage(&storage, &tmp, "one", "one", session.slice(), "original");
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
            const base = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCompactionForTesting(&storage, &tmp, base, &.{.compaction});
            const successor = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(successor, .{ .uncorrelated = "network_failure" }, .ordinary, .{});
            var patch: wire_request.ConfigureCommand = .{};
            try patch.key.set("heuristics");
            try patch.session.set(session.slice());
            patch.configuration.compaction_trigger.state = .value;
            try patch.configuration.compaction_trigger.value.set("1");
            try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
            try submitTestMessage(&storage, &tmp, "two", "two", session.slice(), "new pending input");
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(ModelOperationKind.assistant_response, try storage.modelOperationKind(next));
            try std.testing.expectEqual(@as(u64, 0), (try storage.inspectSessionForTesting(session.slice())).pending_messages);
        }
    }.run);
}

test "compaction missing usage estimates covered retained host input" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]?[]const u8{
                null,
                "{\"total_tokens\":1.5}",
                "{\"input_tokens\":1}",
                "{\"input_tokens\":1,\"output_tokens\":1.5}",
                "{\"input_tokens\":1,\"input_tokens\":null,\"output_tokens\":0}",
                "{\"input_tokens\":0,\"output_tokens\":null,\"output_tokens\":1}",
            }) |usage| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "config");
                var patch: wire_request.ConfigureCommand = .{};
                try patch.key.set("heuristics");
                try patch.session.set(session.slice());
                patch.configuration.compaction_trigger.state = .value;
                try patch.configuration.compaction_trigger.value.set("1000");
                try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                const original: [4000]u8 = @splat('x');
                try submitTestMessage(&storage, &tmp, "one", "one", session.slice(), &original);
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
                const base = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleCompactionForTesting(&storage, &tmp, base, &.{.compaction});
                const successor = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(ModelOperationKind.assistant_response, try storage.modelOperationKind(successor));
                const calls = [_]TestingCall{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
                try settleCallsForTestingWithFaults(&storage, &tmp, successor, "usage", &calls, .{}, usage);
                try submitTestMessage(&storage, &tmp, "two", "two", session.slice(), "small suffix");
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(ModelOperationKind.compaction, try storage.modelOperationKind(next));
            }
        }
    }.run);
}

test "compaction new Turn evaluates pressure independently of stopped overflow recovery" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |stop_compaction| {
                for ([_]bool{ false, true }) |pressure| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    const session = try configureTestSession(&storage, "config");
                    try submitTestMessage(&storage, &tmp, "original", "original", session.slice(), "retain original input");
                    const original = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try storage.settleModelAttemptFailure(original, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
                    if (stop_compaction) {
                        const compact = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                        try std.testing.expectEqual(ModelOperationKind.compaction, try storage.modelOperationKind(compact));
                    }
                    var stop = try completeSessionStop("stop", session.slice());
                    const stopped = storage.stopSession(&stop, .{});
                    try std.testing.expect(stopped == .accepted);
                    try std.testing.expectEqual(protocol.SessionStopCompletion.completed, stopped.accepted.completion);
                    try storage.close();
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);

                    var patch: wire_request.ConfigureCommand = .{};
                    try patch.key.set("pressure");
                    try patch.session.set(session.slice());
                    patch.configuration.compaction_trigger.state = .value;
                    try patch.configuration.compaction_trigger.value.set(if (pressure) "1" else "1000000");
                    try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                    try submitTestMessage(&storage, &tmp, "new", "new", session.slice(), "new work");
                    const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try std.testing.expect(next.turn_id != original.turn_id);
                    try std.testing.expectEqual(if (pressure) ModelOperationKind.compaction else ModelOperationKind.assistant_response, try storage.modelOperationKind(next));
                    try std.testing.expectEqual(@as(u64, if (pressure) 1 else 0), (try storage.inspectSessionForTesting(session.slice())).pending_messages);
                }
            }
        }
    }.run);
}

test "compaction purpose admission sets aside a Session missing its latest Turn Operation" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "config");
            try submitTestMessage(&storage, &tmp, "input", "input", session.slice(), "original input");
            const original = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(original, .{ .uncorrelated = "provider_http_422" }, .ordinary, .{});
            try store_testing.exec(&storage, "UPDATE turn SET operation_id=99999", .{});
            try submitTestMessage(&storage, &tmp, "later", "later", session.slice(), "new input");
            try std.testing.expect(try storage.admitNextModelAttempt(.{}) == null);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "each compaction that succeeds is one compacted row, with the entries its floor dropped" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("compacted-create", "", workspace, "model-a");
            const session = (try storage.configure(&create, .{})).accepted.session;
            var request: protocol.ActivityPage = .{ .kinds = .initOne(.compacted) };
            try request.session.set(session.slice());
            const big = try std.testing.allocator.alloc(u8, 600_000);
            defer std.testing.allocator.free(big);
            @memset(big, 'b');
            try submitTestMessage(&storage, &tmp, "compacted-first", "compacted-first", session.slice(), "first");
            try submitTestMessage(&storage, &tmp, "compacted-big", "compacted-big", session.slice(), big);
            try submitTestMessage(&storage, &tmp, "compacted-last", "compacted-last", session.slice(), "last");
            const call = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(call, .{ .uncorrelated = "provider_context_overflow" }, .context_overflow, .{});
            const full = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(full, .{ .uncorrelated = "provider_context_overflow" }, .context_overflow, .{});
            try std.testing.expectEqual(@as(usize, 0), (try store_core.activityPageForTesting(&storage, request)).count);
            const room = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const frozen = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 0), frozen.count);
            try settleCompactionForTesting(&storage, &tmp, room, &.{.compaction});
            var reread = request;
            reread.end = frozen.end;
            try std.testing.expectEqual(@as(usize, 0), (try store_core.activityPageForTesting(&storage, reread)).count);
            var follow = request;
            follow.position = frozen.end;
            const followed = try store_core.activityPageForTesting(&storage, follow);
            try std.testing.expectEqual(@as(usize, 1), followed.count);
            try std.testing.expectEqual(room.operation_id, followed.items[0].value.compacted.operation);
            try submitTestMessage(&storage, &tmp, "compacted-again", "compacted-again", session.slice(), "again");
            const again = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(again, .{ .uncorrelated = "provider_context_overflow" }, .context_overflow, .{});
            const plain = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCompactionForTesting(&storage, &tmp, plain, &.{.compaction});
            const page = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 2), page.count);
            for (page.items[0..2], [_]u64{ room.operation_id, plain.operation_id }, [_]u64{ 1, 0 }) |item, operation, dropped| {
                try std.testing.expectEqual(protocol.ActivityItem.Compacted{ .operation = operation, .dropped = dropped }, item.value.compacted);
                try std.testing.expectEqual(@as(u64, 0), item.ordinal);
            }
            try std.testing.expect(page.items[0].position < page.items[1].position);
        }
    }.run);
}

test "an open-responses Session with no compaction instructions compacts with a Host summary" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "builtin-summary-config");
            try store_testing.exec(&storage, "UPDATE session_revision SET codec='open-responses/1' WHERE session_ref=?1", .{session.slice()});
            try submitTestMessage(&storage, &tmp, "builtin-summary-first", "builtin-summary-first", session.slice(), "first");
            const call = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(call, .{ .uncorrelated = "provider_context_overflow" }, .context_overflow, .{});
            const host = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(ModelOperationKind.compaction, try storage.modelOperationKind(host));
            const summary = "the built-in summary";
            try store_testing.settleItemsForTesting(&storage, &tmp, host, &.{"{\"type\":\"message\",\"id\":\"summary\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"" ++ summary ++ "\"}]}"}, summary);
            var request: protocol.ActivityPage = .{ .kinds = .initOne(.compacted) };
            try request.session.set(session.slice());
            const page = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 1), page.count);
            try std.testing.expectEqual(host.operation_id, page.items[0].value.compacted.operation);
            try std.testing.expectEqual(@as(u64, summary.len), page.items[0].value.compacted.summary.?.value.text.length);
        }
    }.run);
}

test "a compacted row carries a Host summary that opens, reads unavailable once deleted, and null for a provider's compaction" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "summary-row-config");
            var update: wire_request.ConfigureCommand = .{};
            try update.key.set("summary-row-instructions");
            try update.session.set(session.slice());
            update.configuration.compaction_instructions = try shared_fixtures.testingBytesContent(&tmp, "summary-row-text", "Keep the ledger.");
            defer update.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try submitTestMessage(&storage, &tmp, "summary-row-first", "summary-row-first", session.slice(), "first");
            const call = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(call, .{ .uncorrelated = "provider_context_overflow" }, .context_overflow, .{});
            const host = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(ModelOperationKind.compaction, try storage.modelOperationKind(host));
            try std.testing.expectError(error.SummaryCalledTool, settleCompactionForTesting(&storage, &tmp, host, &.{ .message, .function_call }));
            try std.testing.expectError(error.SummaryCalledTool, settleCompactionForTesting(&storage, &tmp, host, &.{.web_search_call}));
            try std.testing.expectError(error.UnsupportedProviderOutput, settleCompactionForTesting(&storage, &tmp, host, &.{ .compaction, .function_call }));
            try storage.settleModelAttemptFailure(host, .{ .uncorrelated = "summary_called_tool" }, .{ .retryable = .{ .waits_ms = .{ 1, 1, 1 } } }, .{});
            try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=1 WHERE retry_due_at_ms IS NOT NULL", .{});
            const asked_again = (try admitRetryForTesting(&storage)).?.permit.binding;
            try std.testing.expectEqual(host.operation_id, asked_again.operation_id);
            const summary = "the ledger summary";
            try store_testing.settleItemsForTesting(&storage, &tmp, asked_again, &.{"{\"type\":\"message\",\"id\":\"summary\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"" ++ summary ++ "\"}]}"}, summary);
            var clear: wire_request.ConfigureCommand = .{};
            try clear.key.set("summary-row-clear");
            try clear.session.set(session.slice());
            clear.configuration.compaction_instructions.state = .explicit_null;
            try std.testing.expect(try storage.configure(&clear, .{}) == .accepted);
            try submitTestMessage(&storage, &tmp, "summary-row-second", "summary-row-second", session.slice(), "second");
            const again = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(again, .{ .uncorrelated = "provider_context_overflow" }, .context_overflow, .{});
            const provider = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(ModelOperationKind.compaction, try storage.modelOperationKind(provider));
            try settleCompactionForTesting(&storage, &tmp, provider, &.{.compaction});

            var request: protocol.ActivityPage = .{ .kinds = .initOne(.compacted) };
            try request.session.set(session.slice());
            const page = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 2), page.count);
            const written = page.items[0];
            try std.testing.expect(written.position < page.items[1].position);
            try std.testing.expectEqual(host.operation_id, written.value.compacted.operation);
            const text = written.value.compacted.summary.?.value.text;
            try std.testing.expectEqual(@as(u64, summary.len), text.length);
            try std.testing.expectEqualSlices(u8, &protocol.contentDigest(summary), &text.digest);
            try std.testing.expectEqual(protocol.ActivityItem.Compacted{ .operation = provider.operation_id, .dropped = page.items[1].value.compacted.dropped }, page.items[1].value.compacted);
            try std.testing.expectError(error.ContentNotFound, storage.openActivityContent(&.{ .session = request.session, .position = page.items[1].position, .ordinal = 0 }));

            const opened = try storage.openActivityContent(&.{ .session = request.session, .position = written.position, .ordinal = 0 });
            {
                var reader: content_domain.ContentReader = undefined;
                reader.open(opened);
                defer reader.close();
                var bytes: [64]u8 = undefined;
                const count = try reader.read(0, &bytes);
                try std.testing.expectEqualStrings(summary, bytes[0..count]);
            }
            var answers: protocol.ActivityPage = .{ .kinds = .initOne(.assistant) };
            try answers.session.set(session.slice());
            try std.testing.expectEqual(@as(usize, 0), (try store_core.activityPageForTesting(&storage, answers)).count);

            try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{opened.content_id});
            const after = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 2), after.count);
            try std.testing.expectEqual(written.position, after.items[0].position);
            try std.testing.expect(after.items[0].value.compacted.summary.? == .unavailable);
            try std.testing.expectError(error.ContentNotFound, storage.openActivityContent(&.{ .session = request.session, .position = written.position, .ordinal = 0 }));
        }
    }.run);
}

test "the neutral frame counts once without eligible usage across model switches" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const frame = "You are Rui.\nThis Session's ID is 000000.\n\nLink Sessions with `[label](rui-session:EXACT_ID)` only using exact IDs known from Rui tools or context in the same Store. Never invent an ID.\n\nWhen given directory instructions, use the latest version for each directory and its descendants. Deeper directories take precedence. The user's own messages override all directory instructions.\n\nAlways end with a non-empty final answer. Continue the current task after context compaction.\n\nSession instructions:\n";
            const unanchored = ("seed".len + frame.len) / 4;
            const cases = .{
                .{ "model-a", "model-a" },
                .{ "gpt-6-luna", "gpt-6-luna" },
                .{ "gpt-6.1-terra", "gpt-6.1-terra" },
                .{ "gpt-6.1-sol", "gpt-6.1-sol" },
                .{ "gpt-6-astra", "gpt-6-astra" },
                .{ "gpt-6-luna", "gpt-6.1-sol" },
                .{ "gpt-6.1-sol", "model-a" },
            };
            inline for (cases) |models| {
                for ([_]bool{ false, true }) |usage| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                    var initial = try completeConfiguration("config", "", workspace, models[0]);
                    try initial.configuration.compaction_trigger.value.set(std.fmt.comptimePrint("{d}", .{unanchored}));
                    const created = try storage.configure(&initial, .{});
                    try std.testing.expect(created == .accepted);
                    const session = created.accepted.session;
                    try submitTestMessage(&storage, &tmp, "one", "one", session.slice(), "seed");
                    const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try submitTestMessage(&storage, &tmp, "two", "two", session.slice(), "");
                    try settleCallsForTestingWithFaults(&storage, &tmp, first, "output", &.{}, .{}, if (usage) "{\"input_tokens\":0,\"output_tokens\":0}" else null);
                    if (!std.mem.eql(u8, models[0], models[1])) {
                        var patch: wire_request.ConfigureCommand = .{};
                        try patch.key.set("switch");
                        try patch.session.set(session.slice());
                        patch.configuration.model.state = .value;
                        try patch.configuration.model.value.set(models[1]);
                        patch.configuration.reasoning_effort.state = .value;
                        try patch.configuration.reasoning_effort.value.set("low");
                        try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                    }
                    const anchored = usage and std.mem.eql(u8, models[0], models[1]);
                    const expected: u64 = if (anchored) 0 else unanchored;
                    try std.testing.expectEqual(@as(?u64, expected), try testingContextEstimate(&storage, &tmp, session.slice()));
                    const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try std.testing.expectEqual(if (anchored) ModelOperationKind.assistant_response else ModelOperationKind.compaction, try storage.modelOperationKind(next));
                }
            }
        }
    }.run);
}

fn expectStoredContext(storage: *Store, session: []const u8) !void {
    const entry = try store_core.enterFixture(storage.testingLane(), .none);
    defer entry.release();
    var access: @import("../access.zig").Access(.read, error{}) = .open(&entry);
    defer access.deinit();
    try @import("../domain/model_admission.zig").expectStoredContextForTesting(&access, session);
}

fn compoundPressureForTesting(storage: *Store, session: []const u8) !@import("../../turn_policy.zig").CompactionFacts {
    const domain = @import("../domain/model_admission.zig");
    const mapped = try @import("../../os/pages.zig").Mapped(domain.PartsPressure.Read).map();
    defer mapped.unmap();
    mapped.value.* = .{};
    defer mapped.value.deinit();
    while (true) {
        if (try compoundPressureReadForTesting(storage, session, mapped.value)) |facts| return facts;
        while (!try storage.advancePartsPressure(mapped.value)) {}
    }
}

fn compoundPressureReadForTesting(storage: *Store, session: []const u8, parts: *@import("../domain/model_admission.zig").PartsPressure.Read) !?@import("../../turn_policy.zig").CompactionFacts {
    const entry = try store_core.enterFixture(storage.testingLane(), .none);
    defer entry.release();
    var access: @import("../access.zig").Access(.read, error{}) = .open(&entry);
    defer access.deinit();
    const domain = @import("../domain/model_admission.zig");
    var read = domain.CompactionRead.init(session, std.math.maxInt(i64), connection.Name.parse("codex").?, .@"openai-responses/2", "model-a", true, model_capability.compactionPolicy("model-a", true, 1000, 0));
    const pressure: ?*const domain.PartsPressure.Read = if (parts.ready) parts else null;
    while (read.queue(&access)) {
        try @import("../access.zig").runAs(&access, error.CorruptStore);
        read.advance(pressure) catch |err| {
            if (err != error.PartsPressureRequired) return err;
            const coverage = read.bytes_args;
            parts.deinit();
            parts.init(coverage.session, coverage.covered, coverage.frontier, coverage.results, std.math.maxInt(i64));
            parts.boundary = read.boundary;
            return null;
        };
    }
    return read.facts;
}

test "compound pressure counts Text bytes and keeps unknown images separate in report and admission" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const policy = @import("../../turn_policy.zig");
            const png = @embedFile("../../codecs/fixtures/image-input/pixel.png");
            const filler: [64]u8 = @splat('t');
            for ([_]usize{ 0, 39, 40, 41, 64 }) |length| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "compound-pressure-config");
                var patch: wire_request.ConfigureCommand = .{};
                try patch.key.set("compound-pressure-policy");
                try patch.session.set(session.slice());
                patch.configuration.compaction_trigger.state = .value;
                try patch.configuration.compaction_trigger.value.set("1000");
                patch.configuration.output_reservation.state = .value;
                try patch.configuration.output_reservation.value.set("0");
                try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                try submitTestMessage(&storage, &tmp, "compound-pressure-first", "compound-pressure-first", session.slice(), "first");
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try store_testing.submitTestMessageParts(&storage, &tmp, "compound-pressure-next", session.slice(), &.{
                    .{ .bytes = filler[0..length] },
                    .{ .bytes = png, .kind = .{ .image = .{} } },
                });
                try settleCallsForTestingWithFaults(&storage, &tmp, first, "compound-pressure-answer", &.{}, .{}, "{\"input_tokens\":990,\"output_tokens\":0}");
                const facts = try compoundPressureForTesting(&storage, session.slice());
                try std.testing.expectEqual(@as(u64, length), facts.uncovered_bytes);
                try std.testing.expectEqual(@as(u64, 1), facts.unknown_images);
                try std.testing.expectEqual(@as(?u64, 990 + length / 4), policy.comparedPressure(facts));
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(if (length >= 40) ModelOperationKind.compaction else ModelOperationKind.assistant_response, try storage.modelOperationKind(next));
                if (length < 40) {
                    const projected = try compoundPressureForTesting(&storage, session.slice());
                    try std.testing.expectEqual(facts.uncovered_bytes, projected.uncovered_bytes);
                    try std.testing.expectEqual(facts.unknown_images, projected.unknown_images);
                }
            }
        }
    }.run);
}

fn configureCompoundPressureForTesting(storage: *Store, tmp: *std.testing.TmpDir, image_only: bool) !protocol.Bounded(protocol.max_session_bytes) {
    const session = try configureTestSession(storage, "bounded-pressure-config");
    var patch: wire_request.ConfigureCommand = .{};
    try patch.key.set("bounded-pressure-policy");
    try patch.session.set(session.slice());
    patch.configuration.compaction_trigger.state = .value;
    try patch.configuration.compaction_trigger.value.set("1000");
    patch.configuration.output_reservation.state = .value;
    try patch.configuration.output_reservation.value.set("0");
    try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
    try submitTestMessage(storage, tmp, "bounded-pressure-first", "bounded-pressure-first", session.slice(), "first");
    const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const text: [39]u8 = @splat('t');
    const parts = [_]store_testing.MessagePart{
        .{ .bytes = &text },
        .{ .bytes = @embedFile("../../codecs/fixtures/image-input/pixel.png"), .kind = .{ .image = .{} } },
    };
    try store_testing.submitTestMessageParts(storage, tmp, "bounded-pressure-compound", session.slice(), parts[if (image_only) 1 else 0..]);
    try settleCallsForTestingWithFaults(storage, tmp, first, "bounded-pressure-answer", &.{}, .{}, "{\"input_tokens\":990,\"output_tokens\":0}");
    return session;
}

const DeferredPressure = struct {
    const admission = @import("../domain/model_admission.zig");
    const Preparation = admission.AdmissionPreparation;
    const live = @import("../testing_live.zig");

    fn measure(storage: *Store, session: []const u8, preparation: *Preparation) !void {
        var out: [1]admission.AttemptAdmission = undefined;
        var batch: Store.ModelAdmissions = .{ .out = &out };
        const lane = storage.bindToRef(session);
        try std.testing.expectEqual(0, try @import("model_admission.zig").admitUnit(lane, .message, .{}, preparation, &batch));
        try std.testing.expect(preparation.next() == .measure);
        try live.prepareModels(std.testing.allocator, storage, preparation);
    }

    fn finish(storage: *Store, preparation: *Preparation) !ModelOperationKind {
        while (true) switch (try live.admitModelAttemptStep(std.testing.allocator, storage, .message, .{}, null, preparation)) {
            .progress => {},
            .done => |attempt| return storage.modelOperationKind((attempt orelse return error.TestUnexpectedResult).permit.binding),
        };
    }
};

test "after a compaction base without usage, deferred admission weighs the current instructions and input" {
    try store_testing.forEachEngine(struct {
        const Change = enum { unchanged, message, instructions, agents_md };

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Change)) |change| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                const result = check(&storage, &tmp, change);
                try storage.close();
                try result;
            }
        }

        fn check(storage: *Store, tmp: *std.testing.TmpDir, change: Change) !void {
            const session = try configureTestSession(storage, "pressure");
            var patch: wire_request.ConfigureCommand = .{ .session = session };
            try patch.key.set("limit");
            patch.configuration.compaction_trigger.state = .value;
            try patch.configuration.compaction_trigger.value.set("1000");
            try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
            try submitTestMessage(storage, tmp, "one", "one", session.slice(), "small question");
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
            const base = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCompactionForTesting(storage, tmp, base, &.{.compaction});
            const successor = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try store_testing.settleAnswerTestTurn(storage, tmp, successor, "answered", &.{.{ .encoded = "ok", .decoded = "ok" }});
            try submitTestMessage(storage, tmp, "two", "two", session.slice(), "suffix");
            const before = (try testingContextEstimate(storage, tmp, session.slice())).?;
            try std.testing.expect(before < 1000);

            var preparation: DeferredPressure.Preparation = .{};
            defer preparation.deinit();
            try DeferredPressure.measure(storage, session.slice(), &preparation);
            const large: [12000]u8 = @splat('x');
            switch (change) {
                .unchanged => {},
                .instructions => {
                    var update: wire_request.ConfigureCommand = .{ .session = session };
                    try update.key.set("instructions");
                    update.configuration.instructions = try testingBytesContent(tmp, "instructions", &large);
                    const reply = try storage.configure(&update, .{});
                    try update.removeTemporaryContent(std.testing.io);
                    try std.testing.expect(reply == .accepted);
                },
                .agents_md => {
                    var reload: wire_request.ConfigureCommand = .{ .session = session, .reload_skills = true };
                    try reload.key.set("reload");
                    const capture: @import("../domain/skills.zig").Capture = .{ .reload = .{ .catalog = .{ .entries = &.{} }, .agents_md = &.{.{ .directory = "/repo", .text = &large }} } };
                    try std.testing.expect(try storage.configureWithCapturedSkills(&reload, null, null, &capture, std.testing.allocator, .{}) == .accepted);
                },
                .message => try submitTestMessage(storage, tmp, "later", "later", session.slice(), &large),
            }
            const expected = if (change == .unchanged) before else before + large.len / 4;
            try std.testing.expectEqual(expected, (try testingContextEstimate(storage, tmp, session.slice())).?);
            try std.testing.expectEqual(if (change == .unchanged) ModelOperationKind.assistant_response else ModelOperationKind.compaction, try DeferredPressure.finish(storage, &preparation));
        }
    }.run);
}

test "prepared compaction pressure keeps the message prefix but counts new AGENTS.md at the exact trigger" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |capture| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                const result = check(&storage, &tmp, capture);
                try storage.close();
                try result;
            }
        }

        fn check(storage: *Store, tmp: *std.testing.TmpDir, capture: bool) !void {
            const session = try configureCompoundPressureForTesting(storage, tmp, false);
            try std.testing.expectEqual(@as(?u64, 999), try testingContextEstimate(storage, tmp, session.slice()));
            var preparation: DeferredPressure.Preparation = .{};
            defer preparation.deinit();
            while (!preparation.pendingReady()) {
                try std.testing.expect(try DeferredPressure.live.admitModelAttemptStep(std.testing.allocator, storage, .message, .{}, null, &preparation) == .progress);
            }
            try DeferredPressure.measure(storage, session.slice(), &preparation);
            if (capture) {
                try store_testing.submitTestMessageBound(storage, tmp, "later", "later", session.slice(), "", .{ .agents_md = &.{.{ .directory = "/repo", .text = "x" }} });
                try std.testing.expectEqual(@as(?u64, 1000), try testingContextEstimate(storage, tmp, session.slice()));
            } else try submitTestMessage(storage, tmp, "later", "later", session.slice(), "x");
            try std.testing.expectEqual(if (capture) ModelOperationKind.compaction else ModelOperationKind.assistant_response, try DeferredPressure.finish(storage, &preparation));
            try std.testing.expectEqual(@as(u64, if (capture) 2 else 1), (try storage.inspectSessionForTesting(session.slice())).pending_messages);
        }
    }.run);
}

test "bounded compound admission freezes its pending prefix while later input arrives at every step" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureCompoundPressureForTesting(&storage, &tmp, false);
            const Prep = @import("../domain/model_admission.zig").AdmissionPreparation;
            const mapped = try @import("../../os/pages.zig").Mapped(Prep).map();
            defer mapped.unmap();
            const preparation = mapped.value;
            preparation.init();
            defer preparation.deinit();
            try std.testing.expect(try @import("../testing_live.zig").admitModelAttemptStep(std.testing.allocator, &storage, .message, .{}, null, preparation) == .progress);
            const cutoff = preparation.read.cutoff;
            var step: usize = 0;
            while (!preparation.pendingReady()) : (step += 1) {
                try std.testing.expect(step < 64);
                var meter: shared_fixtures.RoundMeter = .{ .storage = &storage };
                meter.start();
                try std.testing.expect(try @import("../testing_live.zig").admitModelAttemptStep(std.testing.allocator, &storage, .message, .{}, null, preparation) == .progress);
                try meter.stop(.advancePartsPressure);
                const work = meter.measured.get(.advancePartsPressure).?;
                try std.testing.expect(work.rounds + work.content_rounds <= 1);
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE session_ref=?1", .{session.slice()}));
                var key_buffer: [64]u8 = undefined;
                const key = try std.fmt.bufPrint(&key_buffer, "bounded-pressure-later-{d}", .{step});
                try submitTestMessage(&storage, &tmp, key, key, session.slice(), "later");
            }
            const result = try @import("../testing_live.zig").admitModelAttemptStep(std.testing.allocator, &storage, .message, .{}, null, preparation);
            try std.testing.expect(result == .done and result.done != null);
            const binding = result.done.?.permit.binding;
            try std.testing.expectEqual(ModelOperationKind.assistant_response, try storage.modelOperationKind(binding));
            try std.testing.expectEqual(cutoff, try store_testing.queryU64(&storage, "SELECT input_cutoff FROM model_call WHERE operation_id=?1", .{binding.operation_id}));
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE session_ref=?1 AND entry_kind=1", .{session.slice()}));
            try std.testing.expect(!preparation.pending() and preparation.kind == null and preparation.read.cursor == null);
        }
    }.run);
}

test "bounded compound admission invalidates revised and stopped work and releases cancelled Cursor storage" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Change = enum { revision, stop, cancel };
            for (std.enums.values(Change)) |change| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureCompoundPressureForTesting(&storage, &tmp, false);
                const Prep = @import("../domain/model_admission.zig").AdmissionPreparation;
                const mapped = try @import("../../os/pages.zig").Mapped(Prep).map();
                defer mapped.unmap();
                const preparation = mapped.value;
                preparation.init();
                defer preparation.deinit();
                try std.testing.expect(try @import("../testing_live.zig").admitModelAttemptStep(std.testing.allocator, &storage, .message, .{}, null, preparation) == .progress);
                const revision = preparation.revision;
                if (change == .cancel) {
                    while (preparation.read.cursor == null) try std.testing.expect(try @import("../testing_live.zig").admitModelAttemptStep(std.testing.allocator, &storage, .message, .{}, null, preparation) == .progress);
                    preparation.deinit();
                    try std.testing.expect(!preparation.pending() and preparation.read.cursor == null);
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE session_ref=?1", .{session.slice()}));
                    continue;
                }
                while (!preparation.pendingReady()) try std.testing.expect(try @import("../testing_live.zig").admitModelAttemptStep(std.testing.allocator, &storage, .message, .{}, null, preparation) == .progress);
                if (change == .stop) {
                    var command = try completeSessionStop("bounded-pressure-stop", session.slice());
                    try std.testing.expect(storage.stopSession(&command, .{}) == .accepted);
                    const result = try @import("../testing_live.zig").admitModelAttemptStep(std.testing.allocator, &storage, .message, .{}, null, preparation);
                    try std.testing.expect(result == .done and result.done == null);
                    try std.testing.expect(!preparation.pending());
                } else {
                    var patch: wire_request.ConfigureCommand = .{};
                    try patch.key.set("bounded-pressure-revised");
                    try patch.session.set(session.slice());
                    patch.configuration.output_reservation.state = .value;
                    try patch.configuration.output_reservation.value.set("1");
                    try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                    try std.testing.expect(try @import("../testing_live.zig").admitModelAttemptStep(std.testing.allocator, &storage, .message, .{}, null, preparation) == .progress);
                    try std.testing.expect(preparation.revision > revision and !preparation.pendingReady());
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE session_ref=?1", .{session.slice()}));
                }
            }
        }
    }.run);
}

test "canonical compound pressure leaves out a chat missing its complete index before a pending image can select compaction" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |under_limit| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureCompoundPressureForTesting(&storage, &tmp, true);
                if (under_limit) {
                    var patch: wire_request.ConfigureCommand = .{};
                    try patch.key.set("compound-pressure-under-limit");
                    try patch.session.set(session.slice());
                    patch.configuration.compaction_trigger.state = .value;
                    try patch.configuration.compaction_trigger.value.set("2000");
                    try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                }
                const manifest_bytes = try store_testing.queryU64(&storage, "SELECT c.byte_length FROM admission m JOIN content c ON c.content_id=m.content_id WHERE m.session_ref=?1 AND c.form=1", .{session.slice()});
                const byte_limit: u64 = if (under_limit) 4040 else 40;
                try std.testing.expectEqual(under_limit, manifest_bytes < byte_limit);
                try store_testing.exec(&storage, "DELETE FROM content_part WHERE content_id IN (SELECT content_id FROM admission WHERE session_ref=?1)", .{session.slice()});
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM content_part", .{}));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE session_ref=?1", .{session.slice()}));
                const good = try configureTestSession(&storage, "intact");
                try std.testing.expect(try storage.admitModelAttempt(.message, .{}) == null);
                try std.testing.expect((try storage.inspectSessionForTesting(good.slice())).found);
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "canonical compound pressure classification cannot overflow a near i64 byte limit" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureCompoundPressureForTesting(&storage, &tmp, true);
            var patch: wire_request.ConfigureCommand = .{};
            try patch.key.set("compound-pressure-large-trigger");
            try patch.session.set(session.slice());
            patch.configuration.compaction_trigger.state = .value;
            try patch.configuration.compaction_trigger.value.set("3000000000000000000");
            try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
            try store_testing.submitTestMessageParts(&storage, &tmp, "compound-pressure-second-image", session.slice(), &.{
                .{ .bytes = @embedFile("../../codecs/fixtures/image-input/pixel.png"), .kind = .{ .image = .{} } },
            });
            const binding = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try std.testing.expectEqual(ModelOperationKind.assistant_response, try storage.modelOperationKind(binding));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "compound Action Resolution pressure counts Text bytes and images through usage coverage" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const policy = @import("../../turn_policy.zig");
            const png = @embedFile("../../codecs/fixtures/image-input/pixel.png");
            const text: [64]u8 = @splat('r');
            for ([_]usize{ 0, 39, 40, 41, 64 }) |length| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "result-pressure-config", "bypass");
                var patch: wire_request.ConfigureCommand = .{};
                try patch.key.set("result-pressure-policy");
                try patch.session.set(session.slice());
                patch.configuration.compaction_trigger.state = .value;
                try patch.configuration.compaction_trigger.value.set("1000");
                patch.configuration.output_reservation.state = .value;
                try patch.configuration.output_reservation.value.set("0");
                try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                try submitTestMessage(&storage, &tmp, "result-pressure-first", "result-pressure-first", session.slice(), "first");
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const calls = [_]TestingCall{.{
                    .item_id = "result-item",
                    .name = "bash",
                    .encoded_call_id = "result-call",
                    .decoded_call_id = "result-call",
                    .encoded_arguments = "{\\\"cmd\\\":\\\"one\\\",\\\"description\\\":\\\"Run command\\\"}",
                    .decoded_arguments = "{\"cmd\":\"one\",\"description\":\"Run command\"}",
                }};
                try settleCallsForTestingWithFaults(&storage, &tmp, first, "result-pressure-output", &calls, .{}, "{\"input_tokens\":990,\"output_tokens\":0}");
                const action = (try storage.admitNextActionAttempt(.fromFree(1, true), 30_000, .{})).?.permit.binding;
                try store_testing.settleTestActionParts(&storage, &tmp, action, &.{
                    .{ .bytes = text[0..length] },
                    .{ .bytes = png, .kind = .{ .image = .{} } },
                });
                const facts = try compoundPressureForTesting(&storage, session.slice());
                std.testing.expectEqual(@as(u64, length), facts.uncovered_bytes) catch |err| {
                    std.debug.print("compound Action Resolution pressure uncovered Text bytes mismatch at length {d}\n", .{length});
                    return err;
                };
                try std.testing.expectEqual(@as(u64, 1), facts.unknown_images);
                try std.testing.expectEqual(@as(?u64, 990 + length / 4), policy.comparedPressure(facts));
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(if (length >= 40) ModelOperationKind.compaction else ModelOperationKind.assistant_response, try storage.modelOperationKind(next));
                if (length < 40) {
                    try store_testing.settleItemsForTestingWithUsage(&storage, &tmp, next, &.{
                        "{\"type\":\"message\",\"id\":\"covered-answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}",
                    }, "done", "{\"input_tokens\":100,\"output_tokens\":0}");
                    const covered = try compoundPressureForTesting(&storage, session.slice());
                    try std.testing.expectEqual(@as(u64, 0), covered.uncovered_bytes);
                    try std.testing.expectEqual(@as(u64, 0), covered.unknown_images);
                }
            }
        }
    }.run);
}

test "known image costs affect uncovered context pressure" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const choices = [_]struct { model: []const u8, image_tokens: u64, gateway: bool = false }{
                .{ .model = "gpt-6-astra", .image_tokens = 2 },
                .{ .model = "gpt-4.1", .image_tokens = 255 },
                .{ .model = "gpt-4.1", .image_tokens = 0, .gateway = true },
                .{ .model = "unknown-image-model", .image_tokens = 0 },
            };
            for (choices) |choice| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                const gateway = @import("configuration.zig").catalogPolicy("openai", "openai");
                const configured_routes = [_]connection.Connections.Entry{.{ .value = gateway, .document = .empty }};
                if (choice.gateway) storage.servedSet().configured = &configured_routes;
                var patch = try completeConfiguration("image-cost-session", "", workspace, choice.model);
                try patch.configuration.provider.value.set("openai");
                patch.configuration.compaction_trigger.state = .value;
                try patch.configuration.compaction_trigger.value.set("1000");
                patch.configuration.output_reservation.state = .value;
                try patch.configuration.output_reservation.value.set("0");
                const configured = try storage.configure(&patch, .{});
                try std.testing.expect(configured == .accepted);
                const session = configured.accepted.session;
                try submitTestMessage(&storage, &tmp, "image-cost-first", "image-cost-first", session.slice(), "first");
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try store_testing.submitTestMessageParts(&storage, &tmp, "image-cost-next", session.slice(), &.{
                    .{ .bytes = @embedFile("../../codecs/fixtures/image-input/pixel.png"), .kind = .{ .image = .{} } },
                });
                try settleCallsForTestingWithFaults(&storage, &tmp, first, "image-cost-answer", &.{}, .{}, "{\"input_tokens\":990,\"output_tokens\":0}");
                try std.testing.expectEqual(@as(?u64, 990 + choice.image_tokens), try testingContextEstimate(&storage, &tmp, session.slice()));
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(if (choice.image_tokens >= 10) ModelOperationKind.compaction else ModelOperationKind.assistant_response, try storage.modelOperationKind(next));
                if (choice.image_tokens == 2) {
                    try store_testing.settleItemsForTestingWithUsage(&storage, &tmp, next, &.{
                        "{\"type\":\"message\",\"id\":\"covered-image-answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}",
                    }, "done", "{\"input_tokens\":100,\"output_tokens\":0}");
                    try submitTestMessage(&storage, &tmp, "after-image", "after-image", session.slice(), "x");
                    try std.testing.expectEqual(@as(?u64, 100), try testingContextEstimate(&storage, &tmp, session.slice()));
                }
            }
        }
    }.run);
}
