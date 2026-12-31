const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const tool_defs = @import("../../tools.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const historical_domain = @import("../domain/historical.zig");
const store_testing = @import("../testing.zig");
const packed_parts = @import("../../packed_parts.zig");
const AttemptBinding = store_core.AttemptBinding;
const HistoricalEntry = historical_domain.HistoricalEntry;
const TestingReader = store_testing.TestingReader;
const HistoricalSettings = historical_domain.HistoricalSettings;
const TestingPage = store_testing.TestingPage;
const ModelOperationKind = historical_domain.ModelOperationKind;
const completeConfiguration = store_testing.completeConfiguration;
const configureTestSession = store_testing.configureTestSession;
const settleCompactionForTesting = store_testing.settleCompactionForTesting;
const settleItemsForTesting = store_testing.settleItemsForTesting;
const submitTestMessage = store_testing.submitTestMessage;
const TestingAttempt = shared_fixtures.TestingAttempt;
const TestingCall = shared_fixtures.TestingCall;
const TestingHistoryCursor = shared_fixtures.TestingHistoryCursor;
const TwinRounds = shared_fixtures.TwinRounds;
const ViewRounds = shared_fixtures.ViewRounds;
const configureTestSessionAsk = shared_fixtures.configureTestSessionAsk;
const failed_purpose_operations_sql = shared_fixtures.failed_purpose_operations_sql;
const nextTestingItem = shared_fixtures.nextTestingItem;
const readTestingContent = shared_fixtures.readTestingContent;
const renderTestingEntry = shared_fixtures.renderTestingEntry;
const settleCallsForTesting = shared_fixtures.settleCallsForTesting;
const testingHostToolRecords = shared_fixtures.testingHostToolRecords;
const testingSessionReport = shared_fixtures.testingSessionReport;

test "format 159 packs sparse output pages and retains orphan targets" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            const old_store = @import("../old_store.zig");
            const start: old_store.Start = comptime blk: {
                @setEvalBranchQuota(10_000);
                break :blk .{
                    .format = 158,
                    .sql = old_store.FormatSql.neutral("INSERT INTO model_output_part(operation_id,item_ordinal,part_ordinal,part_array,part_kind,text_content_id,extras_content_id) VALUES" ++
                        "(1,0,64,1,4,5,3),(1,0,63,2,3,5,2),(1,0,32,1,4,5,3),(2,0,0,3,0,NULL,2),(99,1,0,3,0,NULL,2)"),
                };
            };
            try old_store.openAt(case, &storage, &tmp, std.testing.io, &start);
            defer storage.close() catch unreachable;
            try std.testing.expectEqual(2, try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE (source_operation_id=1 AND source_item_ordinal=0 AND item_parts='[[0,1,1,11,null,3]]' AND item_part_bytes=11+11+11+5+11) " ++
                "OR (source_operation_id=2 AND source_item_ordinal=0 AND item_parts='[[0,3,0,null,null,2]]' AND item_part_bytes=0)", .{}));
            try std.testing.expectEqual(3, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_page", .{}));
            try std.testing.expectEqual(3, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_page WHERE (operation_id=1 AND first_ordinal=32 AND item_parts='[[32,1,4,null,5,3],[63,2,3,null,5,2]]') " ++
                "OR (operation_id=1 AND first_ordinal=64 AND item_parts='[[64,1,4,null,5,3]]') OR (operation_id=99 AND first_ordinal=0 AND item_parts='[[0,3,0,null,null,2]]')", .{}));
        }
    }.run);
}

test "a missing action row reads its tool result as unavailable in history without fencing, missing call outcome rows and a private result read as a damaged Session in inspection, and a deleted result reads whole" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const corruptions = [_]enum { action, call, result_private, result_deleted }{ .action, .call, .result_private, .result_deleted };
            const config_keys = [_][]const u8{ "missing-config-action", "missing-config-call", "missing-config-content", "deleted-config-content" };
            const message_keys = [_][]const u8{ "missing-message-action", "missing-message-call", "missing-message-content", "deleted-message-content" };
            const message_files = [_][]const u8{ "missing-file-action", "missing-file-call", "missing-file-content", "deleted-file-content" };
            const metadata_files = [_][]const u8{ "missing-metadata-action", "missing-metadata-call", "missing-metadata-content", "deleted-metadata-content" };
            const denial_keys = [_][]const u8{ "missing-denial-action", "missing-denial-call", "missing-denial-content", "deleted-denial-content" };
            for (corruptions, 0..) |corruption, index| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSessionAsk(&storage, config_keys[index]);
                const session_ref = session.slice();
                try submitTestMessage(
                    &storage,
                    &tmp,
                    message_files[index],
                    message_keys[index],
                    session_ref,
                    "call",
                );
                const source = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const calls = [_]TestingCall{.{
                    .item_id = "missing-item",
                    .name = "shell",
                    .encoded_call_id = "missing-call",
                    .decoded_call_id = "missing-call",
                    .encoded_arguments = "{\\\"operation\\\":\\\"run\\\",\\\"id\\\":\\\"0123456789abcdef0123456789abcdef\\\",\\\"description\\\":\\\"Run no-op command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}",
                    .decoded_arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null}",
                }};
                try settleCallsForTesting(
                    &storage,
                    &tmp,
                    source,
                    metadata_files[index],
                    &calls,
                );
                var denial: protocol.PermissionDecisionCommand = .{
                    .action_id = try store_testing.queryU64(&storage, "SELECT max(action_id) FROM action_operation", .{}),
                };
                try denial.key.set(denial_keys[index]);
                try denial.session.set(session_ref);
                try std.testing.expect(storage.decidePermission(&denial, .{}) == .accepted);
                const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;

                switch (corruption) {
                    .action => {
                        try store_testing.handDelete(&storage, "DELETE FROM action_operation", .{});
                        var rendered: [1024]u8 = undefined;
                        try std.testing.expectEqualStrings(";call;function_call{\"id\":\"missing-item\"}|shell|missing-call|{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null};results[missing-call=]", try shared_fixtures.renderTestingRequest(&storage, continuation, &rendered));
                        try std.testing.expect(!storage.isFenced());
                        continue;
                    },
                    .call => try store_testing.withoutForeignKeys(&storage, "DELETE FROM action_operation; DELETE FROM model_output_item WHERE call_ordinal IS NOT NULL", .{}),
                    .result_private => try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=(SELECT resolution_content_id FROM action_operation LIMIT 1)", .{}),
                    .result_deleted => {
                        try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=(SELECT resolution_content_id FROM action_operation LIMIT 1)", .{});
                        const report = try testingSessionReport(&storage, &tmp, session_ref, 1024 * 1024);
                        std.testing.allocator.free(report);
                        var rendered: [1024]u8 = undefined;
                        try std.testing.expectEqualStrings(";call;function_call{\"id\":\"missing-item\"}|shell|missing-call|{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null};results[missing-call=]", try shared_fixtures.renderTestingRequest(&storage, continuation, &rendered));
                        try std.testing.expect(!storage.isFenced());
                        continue;
                    },
                }
                try std.testing.expectError(error.SessionDamaged, testingSessionReport(&storage, &tmp, session_ref, 1024 * 1024));
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "a fulfilled tool call whose tool-group row a database team deleted answers SessionDamaged without fencing" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "group-row-config");
            const session_ref = session.slice();
            try submitTestMessage(&storage, &tmp, "group-row-file", "group-row-message", session_ref, "call");
            const source = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const calls = [_]TestingCall{.{
                .item_id = "group-row-item",
                .name = "shell",
                .encoded_call_id = "group-row-call",
                .decoded_call_id = "group-row-call",
                .encoded_arguments = "{\\\"operation\\\":\\\"run\\\",\\\"id\\\":\\\"0123456789abcdef0123456789abcdef\\\",\\\"description\\\":\\\"Run no-op command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}",
                .decoded_arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null}",
            }};
            try settleCallsForTesting(&storage, &tmp, source, "group-row-metadata", &calls);
            var denial: protocol.PermissionDecisionCommand = .{
                .action_id = try store_testing.queryU64(&storage, "SELECT max(action_id) FROM action_operation", .{}),
            };
            try denial.key.set("group-row-denial");
            try denial.session.set(session_ref);
            try std.testing.expect(storage.decidePermission(&denial, .{}) == .accepted);
            const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE entry_kind=7", .{}));
            try store_testing.exec(&storage, "DELETE FROM conversation_entry WHERE entry_kind=7", .{});

            var view: TestingPage = undefined;
            view.open(&storage, continuation);
            defer view.close();
            var position: u64 = 0;
            while (view.nextEntry(position) catch |err| {
                try std.testing.expectEqual(error.SessionDamaged, err);
                try std.testing.expect(!storage.isFenced());
                return;
            }) |entry| position = entry.position;
            return error.MissingCorruptionFailure;
        }
    }.run);
}

test "historical tool-result EOF revalidates complete canonical coverage" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "eof-coverage-config");
            try submitTestMessage(
                &storage,
                &tmp,
                "eof-coverage-file",
                "eof-coverage-message",
                session.slice(),
                "call",
            );
            const source = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const calls = [_]TestingCall{
                .{ .item_id = "eof-item-0", .name = "unknown", .encoded_call_id = "eof-call-0", .decoded_call_id = "eof-call-0", .encoded_arguments = "{}", .decoded_arguments = "{}" },
                .{ .item_id = "eof-item-1", .name = "unknown", .encoded_call_id = "eof-call-1", .decoded_call_id = "eof-call-1", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            };
            try settleCallsForTesting(&storage, &tmp, source, "eof-coverage-metadata", &calls);
            const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(@as(usize, 2), try readGroup(&storage, continuation));
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM model_output_item WHERE call_ordinal=1", .{});
            try std.testing.expectError(error.SessionDamaged, readGroup(&storage, continuation));
            try std.testing.expect(!storage.isFenced());
        }

        fn readGroup(storage: *Store, binding: AttemptBinding) !usize {
            var view: TestingPage = undefined;
            view.open(storage, binding);
            defer view.close();
            var position: u64 = 0;
            while (true) {
                const entry = (try nextTestingItem(&view, position)) orelse return error.MissingToolResultGroup;
                position = entry.position;
                if (entry.kind == .tool_results) break;
            }
            var results: usize = 0;
            while (try view.nextToolResult()) |_| results += 1;
            return results;
        }
    }.run);
}

test "a tool group whose stored item count a database team changed reads as damaged, whether its results fit the history read or not" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]usize{ 2, 16, 17 }) |size| try group(case, size);
        }

        fn group(case: *store_testing.Case, size: usize) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "group-count");
            try submitTestMessage(&storage, &tmp, "group-count-input", "group-count-key", session.slice(), "tools");
            const source = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var calls: [17]TestingCall = undefined;
            var ids: [17][16]u8 = undefined;
            for (&calls, 0..) |*call, i| {
                const id = try std.fmt.bufPrint(&ids[i], "call-{d}", .{i});
                call.* = .{ .item_id = id, .name = "unknown", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = "{}", .decoded_arguments = "{}" };
            }
            try settleCallsForTesting(&storage, &tmp, source, "group-count", calls[0..size]);
            const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(size, try readGroup(&storage, continuation));
            for ([_]usize{ size - 1, size + 1 }) |count| {
                try store_testing.exec(&storage, "UPDATE model_call SET output_item_count=?1 WHERE operation_id=?2", .{ count, source.operation_id });
                try std.testing.expectError(error.SessionDamaged, readGroup(&storage, continuation));
            }
            try std.testing.expect(!storage.isFenced());
        }

        fn readGroup(storage: *Store, binding: AttemptBinding) !usize {
            var view: TestingPage = undefined;
            view.open(storage, binding);
            defer view.close();
            var position: u64 = 0;
            while (true) {
                const entry = (try nextTestingItem(&view, position)) orelse return error.MissingToolResultGroup;
                position = entry.position;
                if (entry.kind == .tool_results) break;
            }
            var results: usize = 0;
            while (try view.nextToolResult()) |_| results += 1;
            return results;
        }
    }.run);
}

fn manyPartMessage(buffer: []u8, answer: []u8, comptime count: usize) !struct { item: []const u8, answer: []const u8 } {
    var item = std.Io.Writer.fixed(buffer);
    var text = std.Io.Writer.fixed(answer);
    try item.writeAll("{\"type\":\"message\",\"id\":\"many\",\"role\":\"assistant\",\"content\":[");
    for (0..count) |index| {
        if (index != 0) try item.writeByte(',');
        try item.print("{{\"type\":\"output_text\",\"text\":\"p{d};\"}}", .{index});
        try text.print("p{d};", .{index});
    }
    try item.writeAll("]}");
    return .{ .item = item.buffered(), .answer = text.buffered() };
}

test "a view's page holds the outputs its entries name under no floor, a deeper floor and an inherited one" {
    try store_testing.forEachEngine(struct {
        fn walk(storage: *Store, binding: AttemptBinding, buffer: []u8) ![]const u8 {
            var view: TestingPage = undefined;
            view.open(storage, binding);
            defer view.close();
            var out = std.Io.Writer.fixed(buffer);
            var cursor: TestingHistoryCursor = .{};
            var rendered: [256]u8 = undefined;
            while (try cursor.next(&view)) |entry| {
                if (entry.kind == .tool_results) continue;
                try out.print("{s};", .{try renderTestingEntry(&view, entry, &rendered)});
            }
            return out.buffered();
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "floor-page-config");
            try submitTestMessage(&storage, &tmp, "floor-page-one", "floor-page-one", session.slice(), "first");
            const overflowed = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(overflowed, .{ .uncorrelated = "provider_context_overflow" }, .context_overflow, .{});
            const base = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCompactionForTesting(&storage, &tmp, base, &.{.compaction});
            const many = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var texts: [20][160]u8 = undefined;
            var items: [20][]const u8 = undefined;
            for (&items, &texts, 0..) |*item, *text, index|
                item.* = try std.fmt.bufPrint(text, "{{\"type\":\"message\",\"id\":\"d{d}\",\"role\":\"assistant\",\"content\":[{{\"type\":\"output_text\",\"text\":\"dropped\"}}]}}", .{index});
            try settleItemsForTesting(&storage, &tmp, many, &items, "dropped");
            try submitTestMessage(&storage, &tmp, "floor-page-two", "floor-page-two", session.slice(), "second");
            const kept = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleItemsForTesting(&storage, &tmp, kept, &.{"{\"type\":\"message\",\"id\":\"k\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"kept\"}]}"}, "kept");
            try submitTestMessage(&storage, &tmp, "floor-page-three", "floor-page-three", session.slice(), "third");
            const full = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var buffer: [4096]u8 = undefined;
            const kept_output = "message{\"id\":\"k\"}|content.output_text=kept;";

            const all = try walk(&storage, full, &buffer);
            try std.testing.expectEqual(@as(usize, 20), std.mem.count(u8, all, "content.output_text=dropped;"));
            try std.testing.expect(std.mem.endsWith(u8, all, "second;" ++ kept_output ++ "third;"));

            try storage.settleModelAttemptFailure(full, .{ .uncorrelated = "provider_context_overflow" }, .context_overflow, .{});
            const deeper = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(ModelOperationKind.compaction, try storage.modelOperationKind(deeper));
            try store_testing.setHistoryFloorForTesting(&storage, deeper.operation_id, "second", 1);
            var frozen: [4096]u8 = undefined;
            const floored = try walk(&storage, deeper, &frozen);
            try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, floored, "dropped"));
            try std.testing.expect(std.mem.startsWith(u8, floored, "first;compaction{"));
            try std.testing.expect(std.mem.endsWith(u8, floored, kept_output ++ "third;"));

            try settleCompactionForTesting(&storage, &tmp, deeper, &.{.compaction});
            const successor = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqualStrings(floored, try walk(&storage, deeper, &buffer));
            const inherited = try walk(&storage, successor, &buffer);
            try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, inherited, "dropped"));
            try std.testing.expect(std.mem.indexOf(u8, inherited, kept_output ++ "third;compaction{") != null);

            const surviving = try store_testing.queryU64(&storage, "SELECT admission_position FROM model_call WHERE operation_id=?1", .{base.operation_id});
            try store_testing.handDelete(&storage, "DELETE FROM model_call WHERE operation_id=?1", .{deeper.operation_id});
            var view: TestingPage = undefined;
            view.open(&storage, successor);
            defer view.close();
            try std.testing.expectEqual(surviving, (try view.coverage()).frontier);
        }
    }.run);
}

test "a compaction that makes no room is admitted with its base's floor" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "inherited-floor-config");
            try submitTestMessage(&storage, &tmp, "inherited-floor-one", "inherited-floor-one", session.slice(), "first");
            const overflowed = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(ModelOperationKind.assistant_response, try storage.modelOperationKind(overflowed));
            try storage.settleModelAttemptFailure(overflowed, .{ .uncorrelated = "provider_context_overflow" }, .context_overflow, .{});
            const base = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(ModelOperationKind.compaction, try storage.modelOperationKind(base));
            try store_testing.setHistoryFloorForTesting(&storage, base.operation_id, "first", 1);
            const floor = try store_testing.queryU64(&storage, "SELECT history_floor FROM model_call WHERE operation_id=?1", .{base.operation_id});
            try settleCompactionForTesting(&storage, &tmp, base, &.{.compaction});
            const answered = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleItemsForTesting(&storage, &tmp, answered, &.{"{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}"}, "answer");
            try submitTestMessage(&storage, &tmp, "inherited-floor-two", "inherited-floor-two", session.slice(), "second");
            const request = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(ModelOperationKind.assistant_response, try storage.modelOperationKind(request));
            try storage.settleModelAttemptFailure(request, .{ .uncorrelated = "provider_context_overflow" }, .context_overflow, .{});
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(ModelOperationKind.compaction, try storage.modelOperationKind(next));
            try std.testing.expectEqual(floor, try store_testing.queryU64(&storage, "SELECT history_floor FROM model_call WHERE operation_id=?1", .{next.operation_id}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND history_level IS NULL", .{next.operation_id}));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a request reads its settings in one round and its history and tools in one more" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "request-config");
            try submitTestMessage(&storage, &tmp, "request-one", "request-one", session.slice(), "question");
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const items = [_][]const u8{"{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}"};

            for ([_]historical_domain.RequestPage.ToolsAhead{ .declared, .all }, [_]AttemptBinding{ first, undefined }) |ahead, binding| {
                const attempt = if (ahead == .declared) binding else later: {
                    try settleItemsForTesting(&storage, &tmp, first, &items, "answer");
                    try submitTestMessage(&storage, &tmp, "request-two", "request-two", session.slice(), "follow-up");
                    break :later (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                };
                var view: TestingPage = undefined;
                view.open(&storage, attempt);
                defer view.close();
                const rounds = ViewRounds.start(&storage);
                var settings: HistoricalSettings = undefined;
                try view.settings(&settings);
                try std.testing.expectEqual(@as(u16, 1), rounds.taken().rounds);
                try std.testing.expect(try view.validateOutputsStep());
                _ = try view.coverage();
                view.expectTools(ahead);
                var rendered: [16 * 1024]u8 = undefined;
                var out = std.Io.Writer.fixed(&rendered);
                try readTestingContent(&view, settings.baseline_instructions, &out);
                try std.testing.expectEqual(settings.baseline_instructions.length, out.buffered().len);
                var cursor: TestingHistoryCursor = .{};
                const expected: []const []const u8 = if (ahead == .declared) &.{"question"} else &.{ "question", "message{\"id\":\"m0\"}|content.output_text=answer", "follow-up" };
                for (expected) |entry| try std.testing.expectEqualStrings(entry, try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
                try std.testing.expect((try cursor.next(&view)) == null);
                var tool: historical_domain.HistoricalTool = .{};
                var declaration = if (ahead == .declared) view.currentDeclaration().? else undefined;
                var tools: usize = 0;
                while (if (ahead == .declared) try view.nextDeclaredTool(&declaration, &tool) else try view.nextTool(&tool)) : (tools += 1) {
                    out = std.Io.Writer.fixed(&rendered);
                    try readTestingContent(&view, tool.description, &out);
                    try std.testing.expectEqual(tool.description.length, out.buffered().len);
                    out = std.Io.Writer.fixed(&rendered);
                    try readTestingContent(&view, tool.input_schema, &out);
                    try std.testing.expectEqual(tool.input_schema.length, out.buffered().len);
                }
                if (ahead == .all) try std.testing.expectEqual(settings.tool_count, tools);
                try std.testing.expect(tools != 0);
                try std.testing.expectEqual(@as(u16, 2), rounds.taken().rounds);
                try std.testing.expectEqual(@as(u16, 0), rounds.taken().content_rounds);
            }
        }
    }.run);
}

fn expectSettingsIgnoringView(expected: *const HistoricalSettings, actual: *const HistoricalSettings) !void {
    inline for (@typeInfo(HistoricalSettings).@"struct".field_names) |name| {
        const want = @field(expected, name);
        const got = @field(actual, name);
        switch (@TypeOf(want)) {
            historical_domain.HistoricalContent => try expectContentIgnoringView(want, got),
            ?historical_domain.HistoricalContent => {
                try std.testing.expect((want == null) == (got == null));
                if (want) |value| try expectContentIgnoringView(value, got.?);
            },
            else => try std.testing.expect(std.meta.eql(want, got)),
        }
    }
}

fn expectContentIgnoringView(expected: historical_domain.HistoricalContent, actual: historical_domain.HistoricalContent) !void {
    try std.testing.expectEqual(expected.content_id, actual.content_id);
    try std.testing.expectEqual(expected.length, actual.length);
    try std.testing.expect(std.meta.eql(expected.digest, actual.digest));
    try std.testing.expectEqual(expected.verified, actual.verified);
    try std.testing.expectEqual(expected.text_start, actual.text_start);
    try std.testing.expect(std.meta.eql(expected.stand_in, actual.stand_in));
}

fn readUnitPage(storage: *Store, page: *historical_domain.RequestPage) !void {
    var unit: @import("../lane_unit.zig").Unit = .{ .lane = storage.bindTo(&page.binding.session) };
    try unit.read(page);
    while (!unit.advance()) unit.awaitForTesting();
    try unit.finishPage(page);
}

test "a request page's settings read through the lane unit equal the single read on one lane" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "page-unit-settings");
            try submitTestMessage(&storage, &tmp, "page-unit-settings-one", "page-unit-settings-one", session.slice(), "question");
            const attempt = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var by_unit: TestingPage = undefined;
            by_unit.open(&storage, attempt);
            defer by_unit.close();
            var by_single: TestingPage = undefined;
            by_single.open(&storage, attempt);
            defer by_single.close();
            var unit_settings: HistoricalSettings = undefined;
            var single_settings: HistoricalSettings = undefined;
            try std.testing.expectError(error.PageRead, by_unit.page.settings(&unit_settings));
            try std.testing.expectError(error.PageRead, by_single.page.settings(&single_settings));
            try readUnitPage(&storage, &by_unit.page);
            try by_unit.page.settings(&unit_settings);
            try by_single.settings(&single_settings);
            try expectSettingsIgnoringView(&single_settings, &unit_settings);
            try std.testing.expectEqual(by_single.page.output_frontier, by_unit.page.output_frontier);
            try std.testing.expectEqual(by_single.page.tool_set_id, by_unit.page.tool_set_id);
            try std.testing.expectEqual(by_single.page.session_head, by_unit.page.session_head);
        }
    }.run);
}

test "a request page's entries read through the lane unit equal the single read on one lane, to the end of the history" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "page-unit-entries");
            try submitTestMessage(&storage, &tmp, "page-unit-entries-one", "page-unit-entries-one", session.slice(), "question");
            const attempt = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var by_unit: TestingPage = undefined;
            by_unit.open(&storage, attempt);
            defer by_unit.close();
            var by_single: TestingPage = undefined;
            by_single.open(&storage, attempt);
            defer by_single.close();
            var settings: HistoricalSettings = undefined;
            try by_unit.settings(&settings);
            while (!try by_unit.validateOutputsStep()) {}
            try by_single.settings(&settings);
            while (!try by_single.validateOutputsStep()) {}
            const Walk = struct {
                fn byUnit(store: *Store, view: *TestingPage, after: u64) !?HistoricalEntry {
                    while (true) {
                        var bytes: usize = 64 * 1024;
                        var items: usize = 1024;
                        const progress = view.page.nextEntryStep(after, &bytes, &items) catch |err| {
                            if (err != error.PageRead) return err;
                            try readUnitPage(store, &view.page);
                            continue;
                        };
                        switch (progress) {
                            .pending => {},
                            .ready => |entry| return if (entry) |value| value.* else null,
                        }
                    }
                }
            };
            var unit_after: u64 = 0;
            var single_after: u64 = 0;
            var entries: usize = 0;
            while (true) {
                const from_unit = try Walk.byUnit(&storage, &by_unit, unit_after);
                const from_single = try by_single.nextEntry(single_after);
                if (from_unit == null or from_single == null) {
                    try std.testing.expect(from_unit == null and from_single == null);
                    break;
                }
                try std.testing.expectEqual(from_single.?.position, from_unit.?.position);
                try std.testing.expectEqual(from_single.?.kind, from_unit.?.kind);
                unit_after = from_unit.?.position;
                single_after = from_single.?.position;
                entries += 1;
            }
            try std.testing.expect(entries != 0);
            try std.testing.expectEqual(by_single.page.entries_done_after, by_unit.page.entries_done_after);
        }
    }.run);
}

test "a lane unit reads the same prefix seal as the single read" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "page-unit-fallback");
            try submitTestMessage(&storage, &tmp, "page-unit-fallback-one", "page-unit-fallback-one", session.slice(), "question");
            const attempt = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var by_unit: TestingPage = undefined;
            by_unit.open(&storage, attempt);
            defer by_unit.close();
            var by_single: TestingPage = undefined;
            by_single.open(&storage, attempt);
            defer by_single.close();
            var settings: HistoricalSettings = undefined;
            try by_unit.settings(&settings);
            try by_single.settings(&settings);
            try std.testing.expectError(error.PageRead, by_unit.page.prefixSeal());
            try std.testing.expectError(error.PageRead, by_single.page.prefixSeal());
            try readUnitPage(&storage, &by_unit.page);
            const unit_seal = try by_unit.page.prefixSeal();
            try storage.readRequestPage(&by_single.page);
            const single_seal = try by_single.page.prefixSeal();
            try std.testing.expectEqualDeep(single_seal, unit_seal);
        }
    }.run);
}

test "the tool-group scan refuses a source with a call past its call items or one missing, wherever a page ends" {
    try store_testing.forEachEngine(struct {
        fn walk(storage: *Store, binding: AttemptBinding) !usize {
            var view: TestingPage = undefined;
            view.open(storage, binding);
            defer view.close();
            var settings: HistoricalSettings = undefined;
            try view.settings(&settings);
            while (!try view.validateOutputsStep()) {}
            var groups: usize = 0;
            var after: u64 = 0;
            while (true) {
                var bytes: usize = 1 << 20;
                var items: usize = 1 << 20;
                const entry = switch (try view.nextEntryStep(after, &bytes, &items)) {
                    .pending => continue,
                    .ready => |served| served orelse return groups,
                };
                after = entry.position;
                if (entry.kind != .tool_results) continue;
                while (try view.nextToolResult()) |_| {}
                groups += 1;
            }
        }

        fn run(case: *store_testing.Case) !void {
            var calls: [65]TestingCall = undefined;
            var ids: [65][16]u8 = undefined;
            for (&calls, 0..) |*call, i| {
                const id = try std.fmt.bufPrint(&ids[i], "call-{d}", .{i});
                call.* = .{ .item_id = id, .name = "unknown", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = "{}", .decoded_arguments = "{}" };
            }
            for ([_]usize{ 60, 61, 62 }) |size| {
                var seed_tmp = std.testing.tmpDir(.{});
                defer seed_tmp.cleanup();
                var seed: Store = undefined;
                try store_testing.testingStore(case, &seed, &seed_tmp, std.testing.io);
                defer seed.close() catch unreachable;
                const session = try configureTestSession(&seed, "group-bounds");
                try submitTestMessage(&seed, &seed_tmp, "group-bounds-input", "group-bounds-key", session.slice(), "tools");
                var binding = (try seed.admitNextModelAttempt(.{})).?.permit.binding;
                var tampered: u64 = 0;
                for ([_]usize{ 3, size, 3 }, 0..) |count, i| {
                    if (i == 1) tampered = binding.operation_id;
                    var prefix: [32]u8 = undefined;
                    try settleCallsForTesting(&seed, &seed_tmp, binding, try std.fmt.bufPrint(&prefix, "group-bounds-{d}", .{i}), calls[0..count]);
                    binding = (try seed.admitNextModelAttempt(.{})).?.permit.binding;
                }
                for ([_]enum { moved_past, deleted, deleted_alone }{ .moved_past, .deleted, .deleted_alone }) |damage| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var storage: Store = undefined;
                    try store_testing.StoreFork.openCurrent(case, &seed, &seed_tmp, &storage, &tmp);
                    defer storage.close() catch unreachable;
                    try std.testing.expectEqual(@as(usize, 3), try walk(&storage, binding));
                    switch (damage) {
                        .moved_past => try store_testing.withoutForeignKeys(&storage, "UPDATE model_output_item SET call_ordinal=?2 WHERE operation_id=?1 AND call_ordinal=0", .{ tampered, size }),
                        .deleted => try store_testing.withoutForeignKeys(&storage, "DELETE FROM model_output_item WHERE operation_id=?1 AND call_ordinal=?2", .{ tampered, size - 1 }),
                        .deleted_alone => try store_testing.handDelete(&storage, "DELETE FROM model_output_item WHERE operation_id=?1 AND call_ordinal=?2", .{ tampered, size - 1 }),
                    }
                    try std.testing.expectError(error.SessionDamaged, walk(&storage, binding));
                    try std.testing.expect(!storage.isFenced());
                }
            }
        }
    }.run);
}

test "tool groups arrive as history rows, and a group reads at most sixteen of its results a round" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "group-pages");
            try submitTestMessage(&storage, &tmp, "group-pages-input", "group-pages-key", session.slice(), "tools");
            var binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var calls: [70]TestingCall = undefined;
            var ids: [70][16]u8 = undefined;
            for (&calls, 0..) |*call, i| {
                const id = try std.fmt.bufPrint(&ids[i], "call-{d}", .{i});
                call.* = .{ .item_id = id, .name = "unknown", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = "{}", .decoded_arguments = "{}" };
            }
            const sizes = @as([16]usize, @splat(3)) ++ [_]usize{ 70, 3, 70 };
            for (sizes, 0..) |size, i| {
                var prefix: [32]u8 = undefined;
                try settleCallsForTesting(&storage, &tmp, binding, try std.fmt.bufPrint(&prefix, "group-pages-{d}", .{i}), calls[0..size]);
                binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            }
            var view: TestingPage = undefined;
            view.open(&storage, binding);
            defer view.close();
            var settings: HistoricalSettings = undefined;
            try view.settings(&settings);
            while (!try view.validateOutputsStep()) {}
            var group: usize = 0;
            var pending: usize = 0;
            var rounds: u16 = 0;
            var after: u64 = 0;
            while (true) {
                var bytes: usize = 1 << 20;
                var items: usize = 1 << 20;
                const before = ViewRounds.start(&storage);
                const step = try view.nextEntryStep(after, &bytes, &items);
                rounds += before.taken().rounds;
                const entry = switch (step) {
                    .pending => {
                        pending += 1;
                        continue;
                    },
                    .ready => |served| served orelse break,
                };
                try std.testing.expect(entry.position > after);
                after = entry.position;
                if (entry.kind != .tool_results) continue;
                var results: usize = 0;
                const reading = ViewRounds.start(&storage);
                while (try view.nextToolResult()) |result| {
                    var text: [256]u8 = undefined;
                    var out = std.Io.Writer.fixed(&text);
                    try readTestingContent(&view, result.call_id, &out);
                    try std.testing.expectEqualStrings(calls[results].decoded_call_id, out.buffered());
                    results += 1;
                }
                try std.testing.expectEqual(sizes[group], results);
                try std.testing.expect(reading.taken().rounds <= results / 16 + 1);
                try std.testing.expectEqual(@as(u16, 0), reading.taken().content_rounds);
                group += 1;
            }
            try std.testing.expectEqual(sizes.len, group);
            try std.testing.expectEqual(@as(usize, 0), pending);
            try std.testing.expectEqual(@as(u16, 15), rounds);
        }
    }.run);
}

test "a small tool group's results arrive with its history row, and a group past sixteen results reads the rest after them" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "group-prefetch");
            try submitTestMessage(&storage, &tmp, "group-prefetch-input", "group-prefetch-key", session.slice(), "tools");
            var binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var calls: [20]TestingCall = undefined;
            var ids: [20][16]u8 = undefined;
            for (&calls, 0..) |*call, i| {
                const id = try std.fmt.bufPrint(&ids[i], "call-{d}", .{i});
                call.* = .{ .item_id = id, .name = "unknown", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = "{}", .decoded_arguments = "{}" };
            }
            const sizes = [_]usize{ 3, 20 };
            for (sizes, 0..) |size, i| {
                var prefix: [32]u8 = undefined;
                try settleCallsForTesting(&storage, &tmp, binding, try std.fmt.bufPrint(&prefix, "group-prefetch-{d}", .{i}), calls[0..size]);
                binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            }
            var view: TestingPage = undefined;
            view.open(&storage, binding);
            defer view.close();
            var settings: HistoricalSettings = undefined;
            try view.settings(&settings);
            while (!try view.validateOutputsStep()) {}
            var group: usize = 0;
            var after: u64 = 0;
            while (true) {
                var bytes: usize = 1 << 20;
                var items: usize = 1 << 20;
                const entry = switch (try view.nextEntryStep(after, &bytes, &items)) {
                    .pending => continue,
                    .ready => |served| served orelse break,
                };
                after = entry.position;
                if (entry.kind != .tool_results) continue;
                var results: usize = 0;
                const reading = ViewRounds.start(&storage);
                while (try view.nextToolResult()) |result| {
                    var text: [256]u8 = undefined;
                    var out = std.Io.Writer.fixed(&text);
                    try readTestingContent(&view, result.call_id, &out);
                    try std.testing.expectEqualStrings(calls[results].decoded_call_id, out.buffered());
                    results += 1;
                }
                try std.testing.expectEqual(sizes[group], results);
                try std.testing.expectEqual(@as(u16, if (results <= 16) 0 else 1), reading.taken().rounds);
                try std.testing.expectEqual(@as(u16, 0), reading.taken().content_rounds);
                group += 1;
            }
            try std.testing.expectEqual(sizes.len, group);
        }
    }.run);
}

test "a tool group with a message among its calls, and one whose calls a page boundary splits from its history row, read their results with that row" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "group-split");
            try submitTestMessage(&storage, &tmp, "group-split-input", "group-split-key", session.slice(), "tools");
            var binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const message = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"t\"}]}";
            const first = "{\"type\":\"function_call\",\"id\":\"i0\",\"name\":\"unknown\",\"call_id\":\"call-0\",\"arguments\":\"{}\"}";
            const second = "{\"type\":\"function_call\",\"id\":\"i1\",\"name\":\"unknown\",\"call_id\":\"call-1\",\"arguments\":\"{}\"}";
            const groups = [_][]const []const u8{&.{ message, first }} ++ @as([6][]const []const u8, @splat(&.{ first, message, second }));
            for (groups) |items| {
                try settleItemsForTesting(&storage, &tmp, binding, items, "t");
                binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            }
            var view: TestingPage = undefined;
            view.open(&storage, binding);
            defer view.close();
            var settings: HistoricalSettings = undefined;
            try view.settings(&settings);
            while (!try view.validateOutputsStep()) {}
            var group: usize = 0;
            var after: u64 = 0;
            while (true) {
                var bytes: usize = 1 << 20;
                var items: usize = 1 << 20;
                const entry = switch (try view.nextEntryStep(after, &bytes, &items)) {
                    .pending => continue,
                    .ready => |served| served orelse break,
                };
                after = entry.position;
                if (entry.kind != .tool_results) continue;
                var results: usize = 0;
                const reading = ViewRounds.start(&storage);
                while (try view.nextToolResult()) |result| {
                    var text: [256]u8 = undefined;
                    var out = std.Io.Writer.fixed(&text);
                    try readTestingContent(&view, result.call_id, &out);
                    var expected: [16]u8 = undefined;
                    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "call-{d}", .{results}), out.buffered());
                    results += 1;
                }
                try std.testing.expectEqual(groups[group].len - 1, results);
                try std.testing.expectEqual(@as(u16, 0), reading.taken().rounds);
                try std.testing.expectEqual(@as(u16, 0), reading.taken().content_rounds);
                group += 1;
            }
            try std.testing.expectEqual(groups.len, group);
        }
    }.run);
}

test "a tool walk longer than a page reads the rest from its next member, in order" {
    try store_testing.forEachEngine(struct {
        const count = 40;
        const records = testingHostToolRecords(&extras: {
            @setEvalBranchQuota(400_000);
            var tools: [count]tool_defs.Record = undefined;
            for (&tools, 0..) |*tool, index| tool.* = .{
                .name = std.fmt.comptimePrint("tool_{d:0>2}", .{index}),
                .remote_name = std.fmt.comptimePrint("tool_{d:0>2}", .{index}),
                .owner = .mcp,
                .server = "many",
                .description = std.fmt.comptimePrint("Tool {d}.", .{index}),
                .input_schema = "{\"type\":\"object\"}",
            };
            break :extras tools;
        });
        fn run(case: *store_testing.Case) !void {
            var digests: [records.len][32]u8 = undefined;
            for (&records, &digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            const host_tool_set: tool_defs.HostToolSet = .{ .records = &records, .digests = &digests };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set });
            defer storage.close() catch unreachable;
            var command = try completeConfiguration("many-tools", "", "model-a");
            var names: [count][]const u8 = undefined;
            var named: usize = 0;
            for (&records) |*record| if (record.owner == .mcp) {
                names[named] = record.name;
                named += 1;
            };
            try std.testing.expectEqual(@as(usize, count), named);
            command.configuration.tools = try .of(&names);
            const configured = try storage.configure(&command, .{});
            try std.testing.expect(configured == .accepted);
            try submitTestMessage(&storage, &tmp, "many-tools-input", "many-tools-key", configured.accepted.session.slice(), "work");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;

            for ([_]historical_domain.RequestPage.ToolsAhead{ .declared, .all }) |ahead| {
                var view: TestingPage = undefined;
                view.open(&storage, binding);
                defer view.close();
                var settings: HistoricalSettings = undefined;
                try view.settings(&settings);
                try std.testing.expectEqual(@as(u64, count), settings.tool_count);
                view.expectTools(ahead);
                _ = try view.coverage();
                _ = (try view.nextEntry(0)).?;
                const rounds = ViewRounds.start(&storage);
                var tool: historical_domain.HistoricalTool = .{};
                var declaration = if (ahead == .declared) view.currentDeclaration().? else undefined;
                var text: [64]u8 = undefined;
                for (0..count) |index| {
                    try std.testing.expect(if (ahead == .declared) try view.nextDeclaredTool(&declaration, &tool) else try view.nextTool(&tool));
                    try std.testing.expectEqualStrings(names[index], tool.name.slice());
                    var out = std.Io.Writer.fixed(&text);
                    try readTestingContent(&view, tool.description, &out);
                    var expected: [64]u8 = undefined;
                    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "Tool {d}.", .{index}), out.buffered());
                }
                try std.testing.expect(!(if (ahead == .declared) try view.nextDeclaredTool(&declaration, &tool) else try view.nextTool(&tool)));
                try std.testing.expectEqual(@as(u16, 2), rounds.taken().rounds);
                try std.testing.expectEqual(@as(u16, 0), rounds.taken().content_rounds);
                if (ahead == .declared) {
                    var again = view.currentDeclaration().?;
                    try std.testing.expect(try view.nextDeclaredTool(&again, &tool));
                    try std.testing.expectEqualStrings(names[0], tool.name.slice());
                    try std.testing.expectEqual(@as(u16, 3), rounds.taken().rounds);
                }
            }
        }
    }.run);
}

test "a history batch's items, parts and small contents cost no round after its first entry" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "page-config");
            try submitTestMessage(&storage, &tmp, "page-one", "page-one", session.slice(), "question");
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const items = [_][]const u8{
                "{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"one \"},{\"type\":\"output_text\",\"text\":\"two \"},{\"type\":\"output_text\",\"text\":\"three\"}]}",
                "{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}",
            };
            try settleItemsForTesting(&storage, &tmp, first, &items, "answer");
            try submitTestMessage(&storage, &tmp, "page-two", "page-two", session.slice(), "follow-up");
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;

            var view: TestingPage = undefined;
            view.open(&storage, next);
            defer view.close();
            var cursor: TestingHistoryCursor = .{};
            var rendered: [256]u8 = undefined;
            try std.testing.expectEqualStrings("question", try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
            const rounds = ViewRounds.start(&storage);
            for ([_][]const u8{ "message{\"id\":\"m0\"}|content.output_text=one |content.output_text=two |content.output_text=three", "message{\"id\":\"m1\"}|content.output_text=answer", "follow-up" }) |expected|
                try std.testing.expectEqualStrings(expected, try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
            try std.testing.expect((try cursor.next(&view)) == null);
            try std.testing.expectEqual(@as(u16, 0), rounds.taken().rounds);
            try std.testing.expectEqual(@as(u16, 0), rounds.taken().content_rounds);
        }
    }.run);
}

test "an output item's first part reads its text and bag with its history batch" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "first-part-config");
            try submitTestMessage(&storage, &tmp, "first-part-one", "first-part-one", session.slice(), "question");
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const items = [_][]const u8{
                "{\"type\":\"reasoning\",\"id\":\"r0\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"thought\"}],\"encrypted_content\":\"sealed\"}",
                "{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\",\"annotations\":[],\"logprobs\":[]}]}",
            };
            try settleItemsForTesting(&storage, &tmp, first, &items, "answer");
            try submitTestMessage(&storage, &tmp, "first-part-two", "first-part-two", session.slice(), "follow-up");
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;

            var view: TestingPage = undefined;
            view.open(&storage, next);
            defer view.close();
            var cursor: TestingHistoryCursor = .{};
            var rendered: [256]u8 = undefined;
            try std.testing.expectEqualStrings("question", try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
            const rounds = ViewRounds.start(&storage);
            for ([_][]const u8{ "reasoning{\"id\":\"r0\",\"encrypted_content\":\"sealed\"}|summary.summary_text=thought", "message{\"id\":\"m0\"}|content.output_text=answer{\"annotations\":[],\"logprobs\":[]}", "follow-up" }) |expected|
                try std.testing.expectEqualStrings(expected, try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
            try std.testing.expect((try cursor.next(&view)) == null);
            try std.testing.expectEqual(@as(u16, 0), rounds.taken().rounds);
            try std.testing.expectEqual(@as(u16, 0), rounds.taken().content_rounds);
        }
    }.run);
}

test "an output item's parts that share its leading tuple's bag read it with the history batch, in either tuple order" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |reversed| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "shared-bag-config");
                try submitTestMessage(&storage, &tmp, "shared-bag-one", "shared-bag-one", session.slice(), "question");
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const items = [_][]const u8{
                    "{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"one \",\"annotations\":[]},{\"type\":\"output_text\",\"text\":\"two\",\"annotations\":[]}]}",
                };
                try settleItemsForTesting(&storage, &tmp, first, &items, "one two");
                if (reversed) {
                    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                    defer arena.deinit();
                    const entries = try store_testing.tableRows(&storage, arena.allocator(), "conversation_entry");
                    const column = for (entries.names, 0..) |name, index| {
                        if (std.mem.eql(u8, name, "item_parts")) break index;
                    } else return error.TestUnexpectedResult;
                    const canonical = for (entries.rows) |row| {
                        if (row[column]) |value| break value;
                    } else return error.TestUnexpectedResult;
                    var decoded: [packed_parts.capacity]packed_parts.Part = undefined;
                    const parts = try packed_parts.decode(0, canonical, &decoded);
                    try std.testing.expectEqual(@as(usize, 2), parts.len);
                    var buffer: [packed_parts.max_bytes]u8 = undefined;
                    var writer = std.Io.Writer.fixed(&buffer);
                    try writer.writeByte('[');
                    for ([_]packed_parts.Part{ parts[1], parts[0] }, 0..) |part, index| {
                        if (index != 0) try writer.writeByte(',');
                        try std.json.Stringify.value(.{ part.ordinal, part.array, part.kind, part.text_length, part.text_content_id, part.extras_content_id }, .{}, &writer);
                    }
                    try writer.writeByte(']');
                    try store_testing.exec(&storage, "UPDATE conversation_entry SET item_parts=?1 WHERE item_parts IS NOT NULL", .{writer.buffered()});
                }
                try submitTestMessage(&storage, &tmp, "shared-bag-two", "shared-bag-two", session.slice(), "follow-up");
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;

                var view: TestingPage = undefined;
                view.open(&storage, next);
                defer view.close();
                var cursor: TestingHistoryCursor = .{};
                var rendered: [256]u8 = undefined;
                try std.testing.expectEqualStrings("question", try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
                const rounds = ViewRounds.start(&storage);
                for ([_][]const u8{ "message{\"id\":\"m0\"}|content.output_text=one {\"annotations\":[]}|content.output_text=two{\"annotations\":[]}", "follow-up" }) |expected|
                    try std.testing.expectEqualStrings(expected, try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
                try std.testing.expectEqual(@as(u16, 0), rounds.taken().rounds);
            }
        }
    }.run);
}

test "an output item with more parts than a page holds reads the rest from its next part" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "parts-config");
            try submitTestMessage(&storage, &tmp, "parts-one", "parts-one", session.slice(), "question");
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var item_buffer: [4096]u8 = undefined;
            var answer_buffer: [512]u8 = undefined;
            const many = try manyPartMessage(&item_buffer, &answer_buffer, 70);
            try settleItemsForTesting(&storage, &tmp, first, &.{many.item}, many.answer);
            try submitTestMessage(&storage, &tmp, "parts-two", "parts-two", session.slice(), "follow-up");
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;

            var view: TestingPage = undefined;
            view.open(&storage, next);
            defer view.close();
            var cursor: TestingHistoryCursor = .{};
            var rendered: [4096]u8 = undefined;
            _ = (try cursor.next(&view)).?;
            const rounds = ViewRounds.start(&storage);
            const output = try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered);
            var expected_buffer: [4096]u8 = undefined;
            var expected = std.Io.Writer.fixed(&expected_buffer);
            try expected.writeAll("message{\"id\":\"many\"}");
            for (0..70) |index| try expected.print("|content.output_text=p{d};", .{index});
            try std.testing.expectEqualStrings(expected.buffered(), output);
            try std.testing.expectEqual(@as(u16, 2), rounds.taken().rounds);
            try std.testing.expectEqual(@as(u16, 0), rounds.taken().content_rounds);
            try std.testing.expectEqualStrings("follow-up", try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
        }
    }.run);
}

test "a content the page's rows cannot carry reads through its reader, and both read the same bytes" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "inline-config");
            const sizes = [_]usize{ 16 * 1024, 16 * 1024 + 1 } ++ @as([10]usize, @splat(16 * 1024 - 7));
            const text = try std.testing.allocator.alloc(u8, 16 * 1024 + 1);
            defer std.testing.allocator.free(text);
            for (sizes, 0..) |size, index| {
                for (text[0..size], 0..) |*byte, offset| byte.* = 'a' + @as(u8, @intCast((offset * 7 + index) % 26));
                var name: [24]u8 = undefined;
                const key = try std.fmt.bufPrint(&name, "inline-{d}", .{index});
                try submitTestMessage(&storage, &tmp, key, key, session.slice(), text[0..size]);
            }
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;

            var view: TestingPage = undefined;
            view.open(&storage, next);
            defer view.close();
            const rendered = try std.testing.allocator.alloc(u8, 16 * 1024 + 1);
            defer std.testing.allocator.free(rendered);
            var cursor: TestingHistoryCursor = .{};
            var content_rounds: [sizes.len]u16 = undefined;
            for (sizes, 0..) |size, index| {
                const entry = (try cursor.next(&view)).?;
                const rounds = ViewRounds.start(&storage);
                const bytes = try renderTestingEntry(&view, entry, rendered);
                content_rounds[index] = rounds.taken().content_rounds;
                for (text[0..size], 0..) |*byte, offset| byte.* = 'a' + @as(u8, @intCast((offset * 7 + index) % 26));
                try std.testing.expectEqualStrings(text[0..size], bytes);
            }
            try std.testing.expectEqual(@as(u16, 0), content_rounds[0]);
            try std.testing.expect(content_rounds[1] != 0);
            for (content_rounds[2..9]) |taken| try std.testing.expectEqual(@as(u16, 0), taken);
            for (content_rounds[9..]) |taken| try std.testing.expect(taken != 0);
        }
    }.run);
}

test "a reader that borrows the page's bytes keeps them when the next batch is read" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "borrow-config");
            var texts: [20][400]u8 = undefined;
            var lengths: [20]usize = undefined;
            for (&texts, &lengths, 0..) |*text, *length, index| {
                length.* = if (index < 16) 40 else 400;
                for (text[0..length.*], 0..) |*byte, offset| byte.* = 'a' + @as(u8, @intCast((offset + index) % 26));
                var name: [24]u8 = undefined;
                const key = try std.fmt.bufPrint(&name, "borrow-{d}", .{index});
                try submitTestMessage(&storage, &tmp, key, key, session.slice(), text[0..length.*]);
            }
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;

            var view: TestingPage = undefined;
            view.open(&storage, next);
            defer view.close();
            var cursor: TestingHistoryCursor = .{};
            var sixteenth: HistoricalEntry = undefined;
            for (0..16) |_| sixteenth = (try cursor.next(&view)).?;
            var reader: TestingReader = undefined;
            try view.openContent(sixteenth.content.?, &reader);
            var rendered: [400]u8 = undefined;
            try std.testing.expectEqualStrings(texts[16][0..400], try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
            var borrowed: [40]u8 = undefined;
            const rounds = ViewRounds.start(&storage);
            try std.testing.expectEqual(@as(usize, 40), try reader.read(0, &borrowed));
            try std.testing.expectEqual(@as(u16, 0), rounds.taken().content_rounds);
            reader.close();
            try std.testing.expectEqualStrings(texts[15][0..40], &borrowed);
            for (17..20) |index|
                try std.testing.expectEqualStrings(texts[index][0..400], try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
        }
    }.run);
}

test "request settings snapshot a missing, saved or replaced prefix seal" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const attempt = try TestingAttempt.admit(&storage, &tmp);
            var view: TestingPage = undefined;
            view.open(&storage, attempt.binding);
            defer view.close();
            var settings: HistoricalSettings = undefined;
            try view.settings(&settings);
            try std.testing.expect(settings.saved_prefix == null);
            var seal = TestingAttempt.seal;
            try view.recordPrefixSeal(&seal);
            try view.settings(&settings);
            try std.testing.expectEqualDeep(seal, settings.saved_prefix.?);
            seal.digest[0] ^= 1;
            try view.recordPrefixSeal(&seal);
            try std.testing.expectEqualDeep(TestingAttempt.seal, settings.saved_prefix.?);
            try std.testing.expectEqualDeep(seal, (try view.prefixSeal()).?);
            try view.settings(&settings);
            try std.testing.expectEqualDeep(seal, settings.saved_prefix.?);
            try store_testing.handDelete(&storage, "DELETE FROM session_state WHERE session_ref=?1", .{settings.session.slice()});
            try std.testing.expectError(error.SessionDamaged, view.settings(&settings));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a prefix seal is recorded only while its Attempt is current" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const attempt = try TestingAttempt.admit(&storage, &tmp);
            var view: TestingPage = undefined;
            view.open(&storage, attempt.binding);
            defer view.close();
            var settings: HistoricalSettings = undefined;
            try view.settings(&settings);
            var seal = TestingAttempt.seal;
            seal.admission_position = try store_testing.queryU64(&storage, "SELECT admission_position FROM model_call WHERE operation_id=?1", .{attempt.binding.operation_id});
            try view.recordPrefixSeal(&seal);
            try std.testing.expectEqualDeep(seal, (try storage.prefixSealForTesting(attempt.binding)).?);
            try storage.settleModelAttemptFailure(attempt.binding, .{ .uncorrelated = "provider_failure" }, .ordinary, .{});
            var later = seal;
            later.span_length = 1;
            try std.testing.expectError(error.StaleAttemptBinding, view.recordPrefixSeal(&later));
            try std.testing.expectEqualDeep(seal, (try storage.prefixSealForTesting(attempt.binding)).?);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "an Attempt check reads no Session" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const attempt = try TestingAttempt.admit(&storage, &tmp);
            try store_testing.failReadsOf(&storage, "session");
            try std.testing.expectEqual(ModelOperationKind.assistant_response, try storage.modelOperationKind(attempt.binding));
            try storage.withDispatchHandoff(attempt.binding, null, try storage.durableTicketFor(&attempt.binding.session, false), {}, TestingAttempt.handoff);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "damaged content distinguishes a missing identity from a failed lookup" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const attempt = try TestingAttempt.admit(&storage, &tmp);
            var missing = attempt.content;
            missing.digest[0] ^= 1;
            try std.testing.expectError(error.SessionDamaged, storage.openSessionContent(storage.bind(), missing));
            try std.testing.expect(!storage.isFenced());
            const location = try storage.openSessionContent(storage.bind(), attempt.content);
            try store_testing.zeroContent(&storage, "SELECT content_id FROM admission WHERE command_key='attempt-message'");
            var reader: @import("../domain/content.zig").ContentReader = undefined;
            reader.openReply(location, true);
            defer reader.close();
            var buffer: [16]u8 = undefined;
            try std.testing.expectError(error.SessionDamaged, reader.read(0, &buffer));
            try std.testing.expect(!storage.isFenced());
            try store_testing.failReadsOf(&storage, "content");
            try std.testing.expectError(error.StatementFailed, storage.openSessionContent(storage.bind(), attempt.content));
            try std.testing.expect(storage.isFenced());
        }
    }.run);
}

test "a content lookup's failed step stops the Host" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const attempt = try TestingAttempt.admit(&storage, &tmp);
            try store_testing.failReadsOf(&storage, "content");
            try std.testing.expectError(error.StatementFailed, storage.openContent(storage.bind(), attempt.content));
            try std.testing.expect(storage.isFenced());
        }
    }.run);
}

test "complete historical tool-result traversal scales with groups and calls, in rounds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const baseline = try measure(case, 4, 1);
            const more_groups = try measure(case, 16, 1);
            const call_baseline = try measure(case, 4, 8);
            const more_calls = try measure(case, 4, 32);
            std.testing.expect(more_groups > baseline and more_calls >= call_baseline) catch |err| {
                std.debug.print("rounds: {d} {d} {d} {d}\n", .{ baseline, more_groups, call_baseline, more_calls });
                return err;
            };
        }

        fn measure(engine: *store_testing.Case, group_count: usize, calls_per_group: usize) !u16 {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "scale-config");
            try submitTestMessage(&storage, &tmp, "scale-input", "scale-input", session.slice(), "call");
            var binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var calls: [32]TestingCall = undefined;
            var item_ids: [32][32]u8 = undefined;
            var call_ids: [32][32]u8 = undefined;
            for (calls[0..calls_per_group], 0..) |*call, index| {
                const item_id = try std.fmt.bufPrint(&item_ids[index], "scale-item-{d}", .{index});
                const call_id = try std.fmt.bufPrint(&call_ids[index], "scale-call-{d}", .{index});
                call.* = .{ .item_id = item_id, .name = "unknown", .encoded_call_id = call_id, .decoded_call_id = call_id, .encoded_arguments = "{}", .decoded_arguments = "{}" };
            }
            for (0..group_count) |index| {
                var prefix_buffer: [64]u8 = undefined;
                try settleCallsForTesting(&storage, &tmp, binding, try std.fmt.bufPrint(&prefix_buffer, "scale-metadata-{d}", .{index}), calls[0..calls_per_group]);
                binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            }
            const counter = TwinRounds.start(&storage);
            var view: TestingPage = undefined;
            view.open(&storage, binding);
            defer view.close();
            var position: u64 = 0;
            var groups_seen: usize = 0;
            var results_seen: usize = 0;
            while (try view.nextEntry(position)) |entry| {
                position = entry.position;
                if (entry.kind != .tool_results) continue;
                groups_seen += 1;
                while (try view.nextToolResult()) |_| results_seen += 1;
            }
            try std.testing.expectEqual(group_count, groups_seen);
            try std.testing.expectEqual(group_count * calls_per_group, results_seen);
            return counter.taken();
        }
    }.run);
}

test "rewinding a request page within the current output costs the same work however many tool groups precede it" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const one = try measure(case, 1);
            const many = try measure(case, 20);
            std.testing.expectEqual(one, many) catch |err| {
                std.debug.print("visits: {d} {d}\n", .{ one, many });
                return err;
            };
        }

        fn measure(engine: *store_testing.Case, group_count: usize) !usize {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "rewind-config");
            try submitTestMessage(&storage, &tmp, "rewind-input", "rewind-input", session.slice(), "call");
            var binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var calls = [_]TestingCall{.{ .item_id = "rewind-item", .name = "unknown", .encoded_call_id = "rewind-call", .decoded_call_id = "rewind-call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
            for (0..group_count) |index| {
                var prefix_buffer: [64]u8 = undefined;
                try settleCallsForTesting(&storage, &tmp, binding, try std.fmt.bufPrint(&prefix_buffer, "rewind-metadata-{d}", .{index}), &calls);
                binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            }
            var view: TestingPage = undefined;
            view.open(&storage, binding);
            defer view.close();
            var position: u64 = 0;
            var before_output: u64 = 0;
            var previous: ?HistoricalEntry = null;
            var groups_seen: usize = 0;
            const last = while (try view.nextEntry(position)) |entry| {
                if (entry.kind == .provider_output and (previous == null or previous.?.kind != .provider_output)) before_output = position;
                previous = entry;
                position = entry.position;
                if (entry.kind != .tool_results) continue;
                groups_seen += 1;
                if (groups_seen == group_count) break entry;
                while (try view.nextToolResult()) |_| {}
            } else return error.TestUnexpectedResult;
            view.page.putBackEntry();
            var visits: usize = 0;
            position = before_output;
            const again = while (true) {
                const entry = (try visitEntry(&view, position, &visits)) orelse return error.TestUnexpectedResult;
                if (entry.kind == .tool_results) break entry;
                position = entry.position;
            };
            try std.testing.expectEqual(last.position, again.position);
            return visits;
        }

        fn visitEntry(view: *TestingPage, after_position: u64, visits: *usize) !?HistoricalEntry {
            while (true) {
                var bytes: usize = 64 * 1024;
                var items: usize = 1024;
                visits.* += 1;
                const progress = view.page.nextEntryStep(after_position, &bytes, &items) catch |err| {
                    if (err != error.PageRead) return err;
                    try view.store.readRequestPage(&view.page);
                    continue;
                };
                switch (progress) {
                    .pending => {},
                    .ready => |entry| return if (entry) |value| value.* else null,
                }
            }
        }
    }.run);
}

const failed_operations_sql = "INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position," ++
    "attempt_ordinal,output_reservation,resolution_code,resolved_at,tool_set_id,context_window) " ++
    "WITH RECURSIVE sequence(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<?1) " ++
    "SELECT 100+value,current.turn_id,current.session_ref,current.settings_revision,current.input_cutoff,100+value," ++
    "1,0,'failed',1,current.tool_set_id,current.context_window FROM sequence CROSS JOIN model_call current WHERE current.operation_id=?2";

test "historical accepted output selection work excludes failed Operation population, in rounds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try std.testing.expectEqual(try measure(case, 8), try measure(case, 1024));
        }

        fn measure(engine: *store_testing.Case, population: usize) !u16 {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "selection-config");
            try submitTestMessage(&storage, &tmp, "selection-input", "selection-input", session.slice(), "retain");
            const current = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try store_testing.exec(&storage, "UPDATE model_call SET admission_position=100000 WHERE resolution_code IS NULL", .{});
            try store_testing.exec(&storage, failed_operations_sql, .{ population, current.operation_id });
            var view: TestingPage = undefined;
            view.open(&storage, current);
            defer view.close();
            const counter = TwinRounds.start(&storage);
            while (!try view.validateOutputsStep()) {}
            return counter.taken();
        }
    }.run);
}

test "historical context selection work excludes nonmatching Operation population, in rounds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |with_base| {
                try std.testing.expectEqual(try measure(case, 8, with_base), try measure(case, 1024, with_base));
            }
        }

        fn measure(engine: *store_testing.Case, population: usize, with_base: bool) !u16 {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "config");
            try submitTestMessage(&storage, &tmp, "input", "input", session.slice(), "retain");
            var current = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            if (with_base) {
                try storage.settleModelAttemptFailure(current, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
                current = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleCompactionForTesting(&storage, &tmp, current, &.{ .reasoning, .compaction, .message });
                current = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            }
            try store_testing.exec(&storage, "UPDATE model_call SET admission_position=100000 WHERE resolution_code IS NULL", .{});
            try store_testing.exec(&storage, failed_purpose_operations_sql, .{ population, current.operation_id });
            var view: TestingPage = undefined;
            view.open(&storage, current);
            defer view.close();
            const counter = TwinRounds.start(&storage);
            while (!try view.validateOutputsStep()) {}
            const taken = counter.taken();
            try std.testing.expectEqual(with_base, (try view.coverage()).anchor != null);
            return taken;
        }
    }.run);
}

test "a request page keeps a failed question after its row scratch was decoded" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const attempt = try TestingAttempt.admit(&storage, &tmp);
            var page: historical_domain.RequestPage = undefined;
            page.open(attempt.binding);
            defer page.close();
            try storage.settleModelAttemptFailure(attempt.binding, .{ .uncorrelated = "provider_failure" }, .ordinary, .{});
            var settings: HistoricalSettings = undefined;
            const rounds = ViewRounds.start(&storage);
            for (0..2) |index| {
                try std.testing.expectError(error.PageRead, page.settings(&settings));
                try std.testing.expectError(error.StaleAttemptBinding, storage.readRequestPage(&page));
                try std.testing.expect(page.read.?.question.settings == &settings);
                try std.testing.expect(page.read.?.answer == null);
                try std.testing.expectEqual(@as(u16, @intCast(index + 1)), rounds.taken().rounds);
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "historical compound Cursor certifies complete manifests before yielding and bounds each read" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Damage = enum { none, late_missing, late_length, extra_row, manifest_digest };
            for ([_]usize{ 17, 65 }) |count| for (std.enums.values(Damage)) |damage| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "compound-cursor-config");
                var text: [65][16]u8 = undefined;
                var parts: [65]store_testing.MessagePart = undefined;
                for (parts[0..count], text[0..count], 0..) |*part, *buffer, ordinal|
                    part.* = .{ .bytes = try std.fmt.bufPrint(buffer, "part {d}", .{ordinal}) };
                try store_testing.submitTestMessageParts(&storage, &tmp, "compound-cursor-message", session.slice(), parts[0..count]);
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                var view: TestingPage = undefined;
                view.open(&storage, binding);
                defer view.close();
                var settings: HistoricalSettings = undefined;
                try view.settings(&settings);
                try std.testing.expect(view.page.compound_inputs.?);
                const message = (try view.nextEntry(0)).?;
                try std.testing.expect(message.content == null);
                const input = message.input.?;
                if (count == 65) try std.testing.expect(input.value.reference.parts.length > 2048);
                switch (damage) {
                    .none => {},
                    .late_missing => try store_testing.exec(&storage, "DELETE FROM content_part WHERE content_id=?1 AND ordinal=?2", .{ input.value.content_id, count - 1 }),
                    .late_length => {
                        const shorter = try store_testing.queryU64(&storage, "SELECT part_content_id FROM content_part WHERE content_id=?1 AND ordinal=0", .{input.value.content_id});
                        try store_testing.exec(&storage, "UPDATE content_part SET part_content_id=?3 WHERE content_id=?1 AND ordinal=?2", .{ input.value.content_id, count - 1, shorter });
                    },
                    .extra_row => try store_testing.exec(&storage, "INSERT INTO content_part(content_id,ordinal,part_content_id) SELECT content_id,?2,part_content_id FROM content_part WHERE content_id=?1 AND ordinal=0", .{ input.value.content_id, count }),
                    .manifest_digest => try store_testing.zeroContent(&storage, "SELECT primary_content_id FROM command WHERE command_key='compound-cursor-message'"),
                }
                try view.page.openMessage(input);
                if (damage != .none) {
                    try std.testing.expectError(error.SessionDamaged, view.nextMessagePart());
                    try std.testing.expect(!storage.isFenced());
                    continue;
                }
                var ordinal: usize = 0;
                var reads: usize = 0;
                while (true) {
                    const part = view.page.nextMessagePart() catch |err| {
                        try std.testing.expectEqual(error.PageRead, err);
                        const work = ViewRounds.start(&storage);
                        try storage.readRequestPage(&view.page);
                        const taken = work.taken();
                        try std.testing.expect(taken.rounds <= 1 and taken.content_rounds <= 1);
                        try std.testing.expect(taken.rounds + taken.content_rounds <= 1);
                        reads += 1;
                        continue;
                    } orelse break;
                    try std.testing.expectEqual(@as(std.meta.Tag(@import("../../input_parts.zig").Kind), .text), std.meta.activeTag(part.kind));
                    var reader: TestingReader = undefined;
                    try view.openContent(part.content, &reader);
                    defer reader.close();
                    var buffer: [16]u8 = undefined;
                    const length = try reader.read(0, &buffer);
                    try std.testing.expectEqualStrings(parts[ordinal].bytes, buffer[0..length]);
                    ordinal += 1;
                }
                try std.testing.expectEqual(count, ordinal);
                try std.testing.expect(reads > count);
                try std.testing.expect(view.page.message_cursor == null);
                try std.testing.expect(!storage.isFenced());
            };
        }
    }.run);
}

fn expectSelectedCompound(storage: *Store, binding: AttemptBinding, expected: usize) !void {
    var view: TestingPage = undefined;
    view.open(storage, binding);
    defer view.close();
    var settings: HistoricalSettings = undefined;
    try view.settings(&settings);
    try std.testing.expectEqual(expected != 0, view.page.compound_inputs.?);
    var position: u64 = 0;
    var found: usize = 0;
    while (try view.nextEntry(position)) |entry| {
        position = entry.position;
        if (entry.input != null) found += 1;
    }
    try std.testing.expectEqual(expected, found);
}

fn compoundAt(storage: *Store, binding: AttemptBinding) !bool {
    var view: TestingPage = undefined;
    view.open(storage, binding);
    defer view.close();
    _ = try view.coverage();
    return view.page.compound_inputs.?;
}

test "historical compound detection matches the full scan after Session state deletion" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const parts = [_]store_testing.MessagePart{ .{ .bytes = "one" }, .{ .bytes = "two" } };
            for (1..3) |message_parts| for (1..3) |result_parts| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "compound-config", "bypass");
                try store_testing.submitTestMessageParts(&storage, &tmp, "compound-message", session.slice(), parts[0..message_parts]);
                const source = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleCallsForTesting(&storage, &tmp, source, "compound-output", &.{.{
                    .item_id = "compound-item",
                    .name = "shell",
                    .encoded_call_id = "compound-call",
                    .decoded_call_id = "compound-call",
                    .encoded_arguments = "{\\\"operation\\\":\\\"run\\\",\\\"id\\\":\\\"0123456789abcdef0123456789abcdef\\\",\\\"cmd\\\":\\\"true\\\",\\\"description\\\":\\\"Run command\\\"}",
                    .decoded_arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"cmd\":\"true\",\"description\":\"Run command\"}",
                }});
                const action = (try storage.admitNextActionAttempt(.fromFree(1, true), 30_000, .{})).?.permit.binding;
                try store_testing.settleTestActionParts(&storage, &tmp, action, parts[0..result_parts]);
                const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const before = try compoundAt(&storage, source);
                const after = try compoundAt(&storage, continuation);
                try std.testing.expectEqual(message_parts > 1, before);
                try std.testing.expectEqual(message_parts > 1 or result_parts > 1, after);
                try store_testing.handDelete(&storage, "DELETE FROM session_state WHERE session_ref=?1", .{session.slice()});
                try std.testing.expectEqual(before, try compoundAt(&storage, source));
                try std.testing.expectEqual(after, try compoundAt(&storage, continuation));
                try std.testing.expect(!storage.isFenced());
            };
        }
    }.run);
}

test "historical compound detection follows compatible base floors own floors and retained first Messages" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |first_compound| for ([_]bool{ false, true }) |change_model| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "compound-selection-config");
                if (first_compound) {
                    try store_testing.submitTestMessageParts(&storage, &tmp, "compound-selection-first", session.slice(), &.{ .{ .bytes = "first a" }, .{ .bytes = "first b" } });
                } else try submitTestMessage(&storage, &tmp, "compound-selection-first", "compound-selection-first", session.slice(), "first");
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleItemsForTesting(&storage, &tmp, first, &.{"{\"type\":\"message\",\"id\":\"s1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}"}, "answer");
                try store_testing.submitTestMessageParts(&storage, &tmp, "compound-selection-second", session.slice(), &.{ .{ .bytes = "second a" }, .{ .bytes = "second b" } });
                const second = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleItemsForTesting(&storage, &tmp, second, &.{"{\"type\":\"message\",\"id\":\"s2\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}"}, "answer");
                try submitTestMessage(&storage, &tmp, "compound-selection-third", "compound-selection-third", session.slice(), "third");
                const full = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try storage.settleModelAttemptFailure(full, .{ .uncorrelated = "provider_context_overflow" }, .context_overflow, .{});
                const base = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try store_testing.setHistoryFloorForTesting(&storage, base.operation_id, "third", 1);
                try settleCompactionForTesting(&storage, &tmp, base, &.{.compaction});
                if (change_model) {
                    var command = try completeConfiguration("compound-selection-model", session.slice(), "model-b");
                    try std.testing.expect((try storage.configure(&command, .{})) == .accepted);
                }
                try submitTestMessage(&storage, &tmp, "compound-selection-fourth", "compound-selection-fourth", session.slice(), "fourth");
                const request = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try expectSelectedCompound(&storage, request, @intFromBool(first_compound) + @as(usize, @intFromBool(change_model)));
                try storage.settleModelAttemptFailure(request, .{ .uncorrelated = "provider_context_overflow" }, .context_overflow, .{});
                const own = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try store_testing.setHistoryFloorForTesting(&storage, own.operation_id, "third", 1);
                try expectSelectedCompound(&storage, own, @intFromBool(first_compound));
            };
        }
    }.run);
}

test "historical compound detection ignores Messages beyond the frozen cutoff" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "compound-frozen-config");
            try submitTestMessage(&storage, &tmp, "compound-frozen-first", "compound-frozen-first", session.slice(), "first");
            const frozen = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try store_testing.submitTestMessageParts(&storage, &tmp, "compound-frozen-late", session.slice(), &.{ .{ .bytes = "late a" }, .{ .bytes = "late b" } });
            try expectSelectedCompound(&storage, frozen, 0);
            try settleItemsForTesting(&storage, &tmp, frozen, &.{"{\"type\":\"message\",\"id\":\"frozen-answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}"}, "answer");
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try expectSelectedCompound(&storage, next, 1);
            try std.testing.expect(!try compoundAt(&storage, frozen));
        }
    }.run);
}

test "historical compound action-final provenance answers SessionDamaged for a Message that differs from its Resolution" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "forged-final-config", "bypass");
            try submitTestMessage(&storage, &tmp, "forged-final-input", "forged-final-input", session.slice(), "run");
            const source = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run no-op command\",\"cmd\":\"true\"}";
            const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, arguments, .{});
            defer std.testing.allocator.free(encoded);
            try settleCallsForTesting(&storage, &tmp, source, "forged-final-call", &.{.{
                .item_id = "forged-final-item",
                .name = "shell",
                .encoded_call_id = "forged-final-call",
                .decoded_call_id = "forged-final-call",
                .encoded_arguments = encoded[1 .. encoded.len - 1],
                .decoded_arguments = arguments,
            }});
            const action = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1", .{source.operation_id});
            try std.testing.expect(storage.backgroundAction(.{ .live_action = .{ .session = source.session, .action_id = action } }, .{}) == .accepted);
            const effect = (try storage.admitNextActionAttempt(.fromFree(1, true), 30_000, .{})).?.permit.binding;
            _ = try storage.settleActionAttempt(effect, .succeeded, "plain final", .{});
            try store_testing.submitTestMessageParts(&storage, &tmp, "forged-final-parts", session.slice(), &.{ .{ .bytes = "first" }, .{ .bytes = "second" } });
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const content = try store_testing.queryU64(&storage, "SELECT m.content_id FROM admission m WHERE m.command_key='forged-final-parts'", .{});
            try store_testing.exec(&storage, "UPDATE command SET primary_content_id=?1 WHERE command_key IN (SELECT m.command_key FROM admission m WHERE m.source_action_id=?2)", .{ content, action });
            try store_testing.exec(&storage, "UPDATE admission SET content_id=?1 WHERE source_action_id=?2", .{ content, action });
            try store_testing.exec(&storage, "UPDATE conversation_entry SET content_id=?1 WHERE source_admission_id IN (SELECT admission_id FROM admission WHERE source_action_id=?2)", .{ content, action });
            var view: TestingPage = undefined;
            view.open(&storage, binding);
            defer view.close();
            var settings: HistoricalSettings = undefined;
            try view.settings(&settings);
            var position: u64 = 0;
            while (true) {
                const entry = view.nextEntry(position) catch |err| {
                    try std.testing.expectEqual(error.SessionDamaged, err);
                    break;
                } orelse return error.MissingCorruptionFailure;
                position = entry.position;
                if (entry.kind == .tool_results) while (try view.nextToolResult()) |_| {};
            }
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a Turn runs without instructions a database team deleted" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "gone-instructions");
            try submitTestMessage(&storage, &tmp, "gone-instructions-one", "gone-instructions-one", session.slice(), "question");
            const attempt = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const instructions = try store_testing.queryU64(&storage, "SELECT instructions_content_id FROM session_revision WHERE session_ref=?1 AND revision=1", .{session.slice()});
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{instructions});
            var view: TestingPage = undefined;
            view.open(&storage, attempt);
            defer view.close();
            var settings: HistoricalSettings = undefined;
            try view.settings(&settings);
            try std.testing.expectEqual(@as(u64, 0), settings.baseline_instructions.length);
            var rendered: [64]u8 = undefined;
            var out = std.Io.Writer.fixed(&rendered);
            try readTestingContent(&view, settings.baseline_instructions, &out);
            try std.testing.expectEqual(@as(usize, 0), out.buffered().len);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a Turn runs without a message a database team deleted" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "gone-message");
            try submitTestMessage(&storage, &tmp, "gone-message-one", "gone-message-one", session.slice(), "question");
            const attempt = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const message = try store_testing.queryU64(&storage, "SELECT content_id FROM conversation_entry WHERE session_ref=?1 AND entry_kind=1", .{session.slice()});
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{message});
            var view: TestingPage = undefined;
            view.open(&storage, attempt);
            defer view.close();
            var settings: HistoricalSettings = undefined;
            try view.settings(&settings);
            try std.testing.expect(try view.validateOutputsStep());
            _ = try view.coverage();
            var cursor: TestingHistoryCursor = .{};
            var rendered: [64]u8 = undefined;
            try std.testing.expectEqualStrings("", try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
            try std.testing.expect((try cursor.next(&view)) == null);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a tool whose description and schema a database team deleted is offered without them" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "gone-tool");
            try submitTestMessage(&storage, &tmp, "gone-tool-one", "gone-tool-one", session.slice(), "question");
            const attempt = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const description = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT tool.description_content_id FROM head_settings s JOIN tool_set_member member ON member.tool_set_id=s.tool_set_id JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE s.session_ref=?1 AND member.ordinal=0", .{session.slice()});
            const schema = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT tool.input_schema_content_id FROM head_settings s JOIN tool_set_member member ON member.tool_set_id=s.tool_set_id JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE s.session_ref=?1 AND member.ordinal=0", .{session.slice()});
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id IN (?1,?2)", .{ description, schema });
            var view: TestingPage = undefined;
            view.open(&storage, attempt);
            defer view.close();
            var settings: HistoricalSettings = undefined;
            try view.settings(&settings);
            var tool: historical_domain.HistoricalTool = .{};
            try std.testing.expect(try view.nextTool(&tool));
            var rendered: [64]u8 = undefined;
            var out = std.Io.Writer.fixed(&rendered);
            try readTestingContent(&view, tool.description, &out);
            try readTestingContent(&view, tool.input_schema, &out);
            try std.testing.expectEqualStrings("{\"type\":\"object\"}", out.buffered());
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a Turn runs without a tool call's name, id, arguments and result a database team deleted" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "gone-call-config", "bypass");
            try submitTestMessage(&storage, &tmp, "gone-call-input", "gone-call-input", session.slice(), "run");
            const source = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run no-op command\",\"cmd\":\"true\"}";
            const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, arguments, .{});
            defer std.testing.allocator.free(encoded);
            try settleCallsForTesting(&storage, &tmp, source, "gone-call", &.{.{
                .item_id = "gone-call-item",
                .name = "shell",
                .encoded_call_id = "gone-call-id",
                .decoded_call_id = "gone-call-id",
                .encoded_arguments = encoded[1 .. encoded.len - 1],
                .decoded_arguments = arguments,
            }});
            const effect = (try storage.admitNextActionAttempt(.fromFree(1, true), 30_000, .{})).?.permit.binding;
            _ = try storage.settleActionAttempt(effect, .succeeded, "the tool's output", .{});
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const name = try store_testing.queryU64(&storage, "SELECT name_content_id FROM model_output_item WHERE operation_id=?1 AND call_ordinal IS NOT NULL", .{source.operation_id});
            const call_id = try store_testing.queryU64(&storage, "SELECT call_id_content_id FROM model_output_item WHERE operation_id=?1 AND call_ordinal IS NOT NULL", .{source.operation_id});
            const call_arguments = try store_testing.queryU64(&storage, "SELECT arguments_content_id FROM model_output_item WHERE operation_id=?1 AND call_ordinal IS NOT NULL", .{source.operation_id});
            const output = try store_testing.queryU64(&storage, "SELECT resolution_content_id FROM action_operation WHERE parent_operation_id=?1", .{source.operation_id});
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id IN (?1,?2,?3,?4)", .{ name, call_id, call_arguments, output });
            var view: TestingPage = undefined;
            view.open(&storage, binding);
            defer view.close();
            var settings: HistoricalSettings = undefined;
            try view.settings(&settings);
            try std.testing.expect(try view.validateOutputsStep());
            _ = try view.coverage();
            var cursor: TestingHistoryCursor = .{};
            var rendered: [128]u8 = undefined;
            try std.testing.expectEqualStrings("run", try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
            try std.testing.expectEqualStrings("function_call{\"id\":\"gone-call-item\"}|||{}", try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
            const results = (try cursor.next(&view)).?;
            try std.testing.expectEqual(.tool_results, results.kind);
            const result = (try view.nextToolResult()).?;
            var out = std.Io.Writer.fixed(&rendered);
            try readTestingContent(&view, result.call_id, &out);
            try readTestingContent(&view, result.output.?, &out);
            try std.testing.expectEqualStrings("", out.buffered());
            try std.testing.expect((try view.nextToolResult()) == null);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a Turn runs without the output text and bags a database team deleted, and a private row answers SessionDamaged without fencing" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |private| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "gone-output");
                try submitTestMessage(&storage, &tmp, "gone-output-one", "gone-output-one", session.slice(), "question");
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const items = [_][]const u8{
                    "{\"type\":\"reasoning\",\"id\":\"r0\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"thought\"}],\"encrypted_content\":\"opaque\"}",
                    "{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\",\"n\":0}]}",
                };
                try settleItemsForTesting(&storage, &tmp, first, &items, "answer");
                try submitTestMessage(&storage, &tmp, "gone-output-two", "gone-output-two", session.slice(), "follow-up");
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                if (private) {
                    try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=(SELECT message_content_id FROM model_output_item WHERE message_content_id IS NOT NULL)", .{});
                } else {
                    const ids = ids: {
                        var before: TestingPage = undefined;
                        before.open(&storage, next);
                        defer before.close();
                        var history: TestingHistoryCursor = .{};
                        _ = try history.next(&before);
                        _ = try before.openOutput((try history.next(&before)).?.position);
                        const summary = (try before.nextOutputPart()).?;
                        try std.testing.expect(try before.nextOutputPart() == null);
                        const message = try before.openOutput((try history.next(&before)).?.position);
                        const part = (try before.nextOutputPart()).?;
                        break :ids .{ summary.text.?.content_id, message.bag.?.content_id, part.text.?.content_id, part.bag.?.content_id };
                    };
                    try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id IN (?1,?2,?3,?4)", ids);
                }
                var view: TestingPage = undefined;
                view.open(&storage, next);
                defer view.close();
                var cursor: TestingHistoryCursor = .{};
                var rendered: [256]u8 = undefined;
                try std.testing.expectEqualStrings("question", try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
                if (private) {
                    try std.testing.expectError(error.SessionDamaged, renderEach(&view, &cursor, &rendered));
                    try std.testing.expect(!storage.isFenced());
                    continue;
                }
                try std.testing.expectEqualStrings("reasoning{\"id\":\"r0\",\"encrypted_content\":\"opaque\"}|summary.summary_text=", try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
                try std.testing.expectEqualStrings("message{}|content.output_text=", try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
                try std.testing.expectEqualStrings("follow-up", try renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
                try std.testing.expect((try cursor.next(&view)) == null);
                try std.testing.expect(!storage.isFenced());
            }
        }

        fn renderEach(view: *TestingPage, cursor: *TestingHistoryCursor, rendered: []u8) !void {
            while (try cursor.next(view)) |entry| _ = try renderTestingEntry(view, entry, rendered);
        }
    }.run);
}

test "a Session whose Message, answer, tool result, background receipt, rejection, call field or instructions a database team deleted admits its next request without them, and a private one answers SessionDamaged without fencing" {
    try store_testing.forEachEngine(struct {
        const Target = enum { message, answer, result, background, rejection, name, call_id, arguments, instructions };
        const Damage = enum { deleted, private };

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Target)) |target| for (std.enums.values(Damage)) |damage| damaged(case, target, damage) catch |err| {
                std.debug.print("{s} {s}\n", .{ @tagName(damage), @tagName(target) });
                return err;
            };
        }

        fn expected(target: Target) []const u8 {
            const call = ";question;function_call{\"id\":\"gone-item\"}|";
            const arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run no-op command\",\"cmd\":\"true\"}";
            const refused = "|gone-id|" ++ arguments ++ ";results[gone-id=" ++ rejection_text ++ "]";
            return switch (target) {
                .message => ";;message{\"id\":\"m0\"}|content.output_text=answer;follow-up",
                .answer => ";question;message{\"id\":\"m0\"}|content.output_text=;follow-up",
                .result, .background => call ++ "shell|gone-id|" ++ arguments ++ ";results[gone-id=]",
                .rejection => call ++ "unknown|gone-id|" ++ arguments ++ ";results[gone-id=]",
                .name => call ++ refused,
                .call_id => call ++ "unknown||" ++ arguments ++ ";results[=" ++ rejection_text ++ "]",
                .arguments => call ++ "unknown|gone-id|{};results[gone-id=" ++ rejection_text ++ "]",
                .instructions => ";question",
            };
        }

        const rejection_text = "Unknown tool: unknown.";

        fn damaged(case: *store_testing.Case, target: Target, damage: Damage) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "gone-next", "bypass");
            try submitTestMessage(&storage, &tmp, "gone-next-one", "gone-next-one", session.slice(), "question");
            const content_id = switch (target) {
                .instructions => try store_testing.queryU64(&storage, "SELECT instructions_content_id FROM session_revision WHERE session_ref=?1 AND revision=1", .{session.slice()}),
                .message, .answer => id: {
                    const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try settleItemsForTesting(&storage, &tmp, first, &.{"{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}"}, "answer");
                    try submitTestMessage(&storage, &tmp, "gone-next-two", "gone-next-two", session.slice(), "follow-up");
                    break :id if (target == .message)
                        try store_testing.queryU64(&storage, "SELECT min(content_id) FROM conversation_entry WHERE session_ref=?1 AND entry_kind=1", .{session.slice()})
                    else
                        try store_testing.queryU64(&storage, "SELECT outcome_content_id FROM turn WHERE session_ref=?1", .{session.slice()});
                },
                .result, .background, .rejection, .name, .call_id, .arguments => id: {
                    const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    const arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run no-op command\",\"cmd\":\"true\"}";
                    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, arguments, .{});
                    defer std.testing.allocator.free(encoded);
                    try settleCallsForTesting(&storage, &tmp, first, "gone-next-call", &.{.{
                        .item_id = "gone-item",
                        .name = if (target == .result or target == .background) "shell" else "unknown",
                        .encoded_call_id = "gone-id",
                        .decoded_call_id = "gone-id",
                        .encoded_arguments = encoded[1 .. encoded.len - 1],
                        .decoded_arguments = arguments,
                    }});
                    switch (target) {
                        .rejection => break :id try store_testing.queryU64(&storage, "SELECT rejection_content_id FROM model_output_item WHERE call_ordinal IS NOT NULL", .{}),
                        .name => break :id try store_testing.queryU64(&storage, "SELECT name_content_id FROM model_output_item WHERE call_ordinal IS NOT NULL", .{}),
                        .call_id => break :id try store_testing.queryU64(&storage, "SELECT call_id_content_id FROM model_output_item WHERE call_ordinal IS NOT NULL", .{}),
                        .arguments => break :id try store_testing.queryU64(&storage, "SELECT arguments_content_id FROM model_output_item WHERE call_ordinal IS NOT NULL", .{}),
                        .background => {
                            var command: @import("../../command_input.zig").ActionBackgroundCommand = .{ .action_id = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation", .{}) };
                            try command.session.set(session.slice());
                            try command.key.set("gone-next-background");
                            try std.testing.expect(storage.backgroundAction(.{ .command = &command }, .{}) == .accepted);
                            break :id try store_testing.queryU64(&storage, "SELECT background_content_id FROM action_operation", .{});
                        },
                        else => {},
                    }
                    const effect = (try storage.admitNextActionAttempt(.fromFree(1, true), 30_000, .{})).?.permit.binding;
                    _ = try storage.settleActionAttempt(effect, .succeeded, "the tool's output", .{});
                    break :id try store_testing.queryU64(&storage, "SELECT resolution_content_id FROM action_operation", .{});
                },
            };
            var rendered: [1024]u8 = undefined;
            switch (damage) {
                .deleted => {
                    try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{content_id});
                    const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try std.testing.expectEqualStrings(expected(target), try shared_fixtures.renderTestingRequest(&storage, next, &rendered));
                    try std.testing.expect(!storage.isFenced());
                },
                .private => {
                    try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=?1", .{content_id});
                    try std.testing.expectError(error.SessionDamaged, admitAndRender(&storage, &rendered));
                    try std.testing.expect(!storage.isFenced());
                },
            }
        }

        fn admitAndRender(storage: *Store, rendered: []u8) !void {
            const next = (try storage.admitNextModelAttempt(.{})) orelse return error.NotAdmitted;
            _ = try shared_fixtures.renderTestingRequest(storage, next.permit.binding, rendered);
        }
    }.run);
}

test "history seek skips earlier messages in this Session and its peers" {
    try store_testing.forEachEngine(struct {
        const History = struct { binding: AttemptBinding, content: u64 };

        fn start(storage: *Store, tmp: *std.testing.TmpDir, key: []const u8, message: []const u8) !History {
            const session = try configureTestSession(storage, key);
            try submitTestMessage(storage, tmp, message, message, session.slice(), message);
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try store_testing.exec(storage, "UPDATE model_call SET admission_position=10000 WHERE operation_id=?1", .{binding.operation_id});
            try store_testing.exec(storage, "UPDATE session_state SET next_position=10001 WHERE session_ref=?1", .{session.slice()});
            return .{ .binding = binding, .content = try store_testing.queryU64(storage, "SELECT content_id FROM admission WHERE session_ref=?1", .{session.slice()}) };
        }

        fn append(storage: *Store, history: History, previous: usize, count: usize) !void {
            const sequence = "WITH RECURSIVE sequence(value) AS (SELECT ?1+1 UNION ALL SELECT value+1 FROM sequence WHERE value<?2) ";
            const args = .{ previous, count, &history.binding.session, history.binding.turn_id, history.content };
            try store_testing.withoutForeignKeys(storage, "INSERT INTO admission(admission_id,session_ref,command_key,turn_id,content_id,admission_position,admitted_at,source_kind) " ++ sequence ++
                "SELECT 10000*?4+value,?3,10000*?4+value,?4,?5,100+value,1,1 FROM sequence", args);
            try store_testing.exec(storage, "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_kind,content_id,recorded_at) " ++ sequence ++
                "SELECT ?3,100+value,100+value,1,?4,10000*?4+value,1,?5,1 FROM sequence", args);
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const fixed = try start(&storage, &tmp, "fixed-config", "fixed");
            const growing = try start(&storage, &tmp, "growing-config", "growing");
            try append(&storage, fixed, 0, 1);
            var previous: usize = 0;
            var first: [2]u64 = undefined;
            for ([_]usize{ 1, 32, 512 }) |count| {
                try append(&storage, growing, previous, count);
                previous = count;
                for ([_]History{ fixed, growing }, 0..) |history, i| {
                    const after = 99 + @as(u64, if (i == 0) 1 else count);
                    var view: TestingPage = undefined;
                    view.open(&storage, history.binding);
                    defer view.close();
                    while (!try view.validateOutputsStep()) {}
                    var work: store_testing.ReadWork = .{};
                    try work.begin(case, &storage);
                    defer work.cancel();
                    const tail = (try view.nextEntry(after)).?;
                    const seek = try work.finish();
                    try std.testing.expectEqual(after + 1, tail.position);
                    var bytes: [128]u8 = undefined;
                    try std.testing.expectEqualStrings(if (i == 0) "fixed" else "growing", try renderTestingEntry(&view, tail, &bytes));
                    try std.testing.expect(try view.nextEntry(tail.position) == null);
                    if (count == 1) first[i] = seek;
                    const bound: store_testing.WorkBound = switch (case.engine) {
                        .sqlite => .{ .ceiling = 5000, .allowance = 128 },
                        .mysql => .{ .ceiling = 128, .allowance = 24 },
                    };
                    try bound.check(case, .stale, "history seek", first[i], seek);
                }
            }
        }
    }.run);
}

fn answerOnce(storage: *Store, tmp: *std.testing.TmpDir, comptime name: []const u8) !protocol.Bounded(protocol.max_session_bytes) {
    const session = try configureTestSession(storage, name);
    try submitTestMessage(storage, tmp, name ++ "-one", name ++ "-one", session.slice(), "question");
    const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try std.testing.expectEqualStrings(session.slice(), &first.session);
    try settleItemsForTesting(storage, tmp, first, &.{"{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}"}, "answer");
    return session;
}

fn followUp(storage: *Store, tmp: *std.testing.TmpDir, comptime name: []const u8, session: []const u8) !void {
    try submitTestMessage(storage, tmp, name ++ "-two", name ++ "-two", session, "follow-up");
}

test "a stored value a request's statement refuses answers SessionDamaged without fencing, and another Session still works" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            inline for (.{ "[[", &@as([101]u8, @splat('[')) ++ &@as([101]u8, @splat(']')) }) |parts| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try answerOnce(&storage, &tmp, "refused-parts");
                try followUp(&storage, &tmp, "refused-parts", session.slice());
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try store_testing.handDelete(&storage, "UPDATE conversation_entry SET item_parts='" ++ parts ++ "' WHERE session_ref=?1 AND item_parts IS NOT NULL", .{session.slice()});
                var rendered: [1024]u8 = undefined;
                try std.testing.expectError(error.SessionDamaged, shared_fixtures.renderTestingRequest(&storage, next, &rendered));
                try std.testing.expect(!storage.isFenced());
                const other = try answerOnce(&storage, &tmp, "refused-peer");
                try followUp(&storage, &tmp, "refused-peer", other.slice());
                const peer = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                _ = try shared_fixtures.renderTestingRequest(&storage, peer, &rendered);
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "a Session whose entry ordinal leaves no next one does not fence the admission of another" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try answerOnce(&storage, &tmp, "refused-full");
            const peer = try answerOnce(&storage, &tmp, "refused-next");
            try followUp(&storage, &tmp, "refused-full", session.slice());
            try followUp(&storage, &tmp, "refused-next", peer.slice());
            try store_testing.handDelete(&storage, "UPDATE conversation_entry SET entry_ordinal=9223372036854775807 WHERE session_ref=?1 AND entry_ordinal=2", .{session.slice()});
            var admitted: usize = 0;
            for (0..3) |_| {
                const next = storage.admitNextModelAttempt(.{}) catch |err| {
                    try std.testing.expectEqual(error.SessionDamaged, err);
                    continue;
                } orelse continue;
                try std.testing.expectEqualStrings(peer.slice(), &next.permit.binding.session);
                admitted += 1;
            }
            try std.testing.expectEqual(1, admitted);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "version 1 creation mail keeps the original directory, settings and captures byte for byte" {
    const frozen = @import("../domain/frozen_creation.zig");
    const zeros: [13]u8 = @splat(0);
    const pad = zeros[0..7];
    const input_digest: [32]u8 = @splat('a');
    const workspace_digest: [32]u8 = @splat('b');
    const bytes = "\x01abc123\x01" ++ pad ++ "def456\x02" ++ pad ++ "\x03" ++ pad ++
        "\x01\x03\x00\x00\x00key" ++ input_digest ++ workspace_digest ++
        "\x04\x00\x00\x00/old\x04" ++ pad ++ "\x05\x00\x00\x00codex\x01\x03\x00\x00\x00gpt" ++
        "\x01\x05" ++ pad ++ "\x06" ++ pad ++ zeros ++
        "\x01abc123" ++ zeros[0..4] ++ "\x01\x07" ++ pad ++ "\x00\x02\x00\x00\x00" ++
        "\x01\x04\x00\x00\x00/old\x08" ++ pad ++ "\x0a" ++ pad ++
        "\x00\x04\x00\x00\x00demo\x09" ++ pad ++ "\x0b" ++ pad;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const saved = try frozen.decode(alloc, bytes, frozen.FrozenCreation);
    try std.testing.expectEqualStrings("/old", saved.origin.?.workspace.slice());
    try std.testing.expectEqual(4, saved.origin.?.workspace_key);
    try std.testing.expectEqualStrings(&workspace_digest, &saved.origin.?.workspace_digest);
    try std.testing.expectEqualStrings("gpt", saved.settings.model.slice());
    try std.testing.expectEqual(@as(usize, 2), saved.captures.len);
    try std.testing.expect(saved.captures[0].kind == .agents_md);
    try std.testing.expectEqualStrings("/old", saved.captures[0].name_or_directory);
    try std.testing.expect(saved.captures[1].kind == .skill);
    try std.testing.expectEqualStrings("demo", saved.captures[1].name_or_directory);
    try std.testing.expectEqualSlices(u8, bytes, try frozen.encode(alloc, &saved));
    try std.testing.expectError(error.CorruptStore, frozen.decode(alloc, bytes[0 .. bytes.len - 1], frozen.FrozenCreation));
    try std.testing.expectError(error.CorruptStore, frozen.decode(alloc, bytes ++ "\x00", frozen.FrozenCreation));
}

test "stored output positions and omission flags survive reopen" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "flags-config");
            try submitTestMessage(&storage, &tmp, "flags-one", "flags-one", session.slice(), "question");
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const items = [_][]const u8{
                \\{"type":"reasoning","id":"r0","content":[{"type":"reasoning_text","text":"private"}],"encrypted_content":"sealed"}
                ,
                \\{"type":"reasoning","id":"r1","summary":[],"encrypted_content":"opaque"}
                ,
                \\{"type":"message","id":"m0","role":"assistant","content":[{"type":"output_text","text":"answer"}]}
                ,
            };
            try settleItemsForTesting(&storage, &tmp, first, &items, "answer");
            const position = try store_testing.queryU64(&storage, "SELECT min(session_position) FROM model_output_item WHERE operation_id=?1", .{first.operation_id});
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try submitTestMessage(&storage, &tmp, "flags-two", "flags-two", session.slice(), "next");
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var view: TestingPage = undefined;
            view.open(&storage, next);
            defer view.close();
            var cursor: TestingHistoryCursor = .{};
            try std.testing.expect((try cursor.next(&view)).?.kind == .user);
            for ([_]bool{ true, false, false }, 0..) |omitted, i| {
                const entry = (try cursor.next(&view)).?;
                try std.testing.expectEqual(position + i, entry.position);
                try std.testing.expectEqual(omitted, (try view.openOutput(entry.position)).omit_reasoning_text);
                while (try view.nextOutputPart()) |_| {}
            }
        }
    }.run);
}
